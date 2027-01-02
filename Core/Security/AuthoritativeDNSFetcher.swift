//
//  AuthoritativeDNSFetcher.swift
//  Core
//
//  Created by Jari Lammi on 2.1.2027.
//
//  Iterative DNS fetch from authoritative servers. Used as a last-resort wire
//  source after pinned DoH. This file does not decide trust. ``DNSSECWalk``
//  still verifies every returned RRset under ``SecurityConfiguration/ianaRootTrustAnchors``.
//
//  Queries clear RD and keep the DO bit. EDNS0 payload stays 1232. A truncated
//  UDP answer is retried once over TCP. The query ID and the local port are
//  fresh on every attempt. A response counts only when the ID, the question,
//  and the source address match the server that was queried.
//
//  The walk starts from compiled ``SecurityConfiguration/ianaRootHints`` and a
//  priming query for `.` NS. Hints are routing data. Referral steps use QNAME
//  minimisation. The full QNAME and the original type go only to the servers
//  that should be authoritative for that name. A minimised query that cannot
//  be followed falls back to the full QNAME for that step.
//
//  Glue is used only when the address owner is in-bailiwick for the referred
//  zone. Out-of-zone name-server names are resolved in a subquery under the
//  same caps. CNAME and DNAME fail the walk. Every iterative negative stays a
//  failed fetch. There is no NSEC or NSEC3 proof of absence.
//
//  Port 53 may carry the DNS bytes. An unsigned, bogus, or unverified answer
//  is never an allow-list and never a stream address. This fetcher does not
//  set RD and does not query a recursive resolver on port 53. `-UITestMode`
//  does not open port 53.
//
//  Cache of NS sets, addresses, and messages lives only for this fetcher
//  instance. A later subquery starts from the deepest cached zone and may
//  reuse a message already accepted from the same server. A referral back to
//  a zone already visited on this resolve fails that path. An authoritative
//  empty answer is not a final fetch. ``SecurityModelValidator`` starts this
//  walk only after all three allow-list hosts have failed DNS-SD and pinned
//  DoH. ``DNSSECLocalVerification/verifiedAddresses(forHost:)`` starts this
//  walk only after pinned DoH returns no acceptable message for that host.
//  A verified DoH address set, including an empty one, does not start it.
//
//  - SeeAlso: ``DNSWireFetching``, ``DNSSECWalk``, ``DNSMessage/iterativeQuery(id:name:type:)``,
//    ``SecurityConfiguration/ianaRootHints``, ``<doc:Security-Invariants>`` Invariant 1
//

import Foundation
import Network
import Synchronization

/// One address of an authoritative server.
struct AuthoritativeDNSServerAddress: Hashable, Sendable {
    enum Family: Sendable, Hashable {
        case v4
        case v6
    }

    var family: Family
    var presentation: String
    var raw: Data
}

/// Result of one UDP or TCP exchange with one server.
enum AuthoritativeDNSTransportOutcome: Sendable {
    case datagram(Data, source: AuthoritativeDNSServerAddress)
    case refused
    case unreachable
    case timedOut
    case failed
}

/// Byte transport for one iterative query. Tests supply stand-in servers.
protocol AuthoritativeDNSTransport: Sendable {
    /// Sends `query` to `server` and waits at most `timeout`.
    ///
    /// - Parameters:
    ///   - query: Iterative DNS message. RD is clear.
    ///   - server: Address that must also be the response source.
    ///   - timeout: Remaining wait for this attempt.
    ///   - usingTCP: `true` after a truncated UDP answer.
    /// - Returns: The datagram or a fail-fast / timeout outcome.
    func exchange(
        query: Data,
        server: AuthoritativeDNSServerAddress,
        timeout: TimeInterval,
        usingTCP: Bool
    ) async -> AuthoritativeDNSTransportOutcome
}

/// Caps for one iterative walk. Production reads ``SecurityConfiguration``.
struct AuthoritativeDNSWalkLimits: Sendable, Equatable {
    var udpTimeout: TimeInterval
    var walkBudget: TimeInterval
    var nameServersPerZone: Int
    var queryCap: Int
    var referralDepth: Int
    var nameServerChaseDepth: Int

    static var production: AuthoritativeDNSWalkLimits {
        let configuration = SecurityConfiguration.current
        return AuthoritativeDNSWalkLimits(
            udpTimeout: configuration.iterativeUDPTimeout,
            walkBudget: configuration.iterativeWalkBudget,
            nameServersPerZone: configuration.iterativeNameServersPerZone,
            queryCap: configuration.iterativeQueryCap,
            referralDepth: configuration.iterativeReferralDepth,
            nameServerChaseDepth: configuration.iterativeNameServerChaseDepth
        )
    }
}

/// Iterative fetcher that answers one ``DNSWireFetching`` query by walking
/// from the root to the authoritative servers.
///
/// One instance is one walk. NS sets, addresses, and messages stay in that
/// instance and are dropped with it. The 8 s budget and the 64-query cap are
/// shared across every question that walk asks.
///
/// Incoming queries from ``DNSSECWalk`` still carry RD. This fetcher ignores
/// that bit and sends iterative queries.
///
/// - SeeAlso: ``DNSSECWalk``, ``Port53AuthoritativeDNSTransport``,
///   ``<doc:Security-Invariants>`` Invariant 1
actor AuthoritativeDNSFetcher: DNSWireFetching {
    private let transport: any AuthoritativeDNSTransport
    private let hints: [IANARootHint]
    private let limits: AuthoritativeDNSWalkLimits
    private let clock: any AuthoritativeDNSClock
    private var startedAt: TimeInterval?
    private var queries = 0
    private var nsCache: [DNSName: [DNSName]] = [:]
    private var addressCache: [DNSName: [AuthoritativeDNSServerAddress]] = [:]
    private var messageCache: [String: Data] = [:]
    private var queryCache: [String: DNSMessage] = [:]
    private var failedAttempts: Set<String> = []
    private var resolvingNames: Set<DNSName> = []

    /// Creates a walk over one transport and one hint list.
    ///
    /// - Parameters:
    ///   - transport: UDP/TCP exchange. Production uses port 53. Tests use stand-ins.
    ///   - hints: Root routing addresses. Production passes ``SecurityConfiguration/ianaRootHints``.
    ///   - limits: Walk caps. Production reads ``SecurityConfiguration``.
    ///   - clock: Monotonic clock for the host budget.
    init(
        transport: any AuthoritativeDNSTransport,
        hints: [IANARootHint] = SecurityConfiguration.current.ianaRootHints,
        limits: AuthoritativeDNSWalkLimits = .production,
        clock: any AuthoritativeDNSClock = SystemAuthoritativeDNSClock()
    ) {
        self.transport = transport
        self.hints = hints
        self.limits = limits
        self.clock = clock
    }

    /// Production walk over port 53. `-UITestMode` still returns nil from ``response(toQuery:)``.
    ///
    /// - Parameter walkBudget: Remaining seconds for this host. Nil uses
    ///   ``SecurityConfiguration/iterativeWalkBudget``. The 8 s host budget is
    ///   never lengthened.
    static func production(walkBudget: TimeInterval? = nil) -> AuthoritativeDNSFetcher {
        var limits = AuthoritativeDNSWalkLimits.production
        if let walkBudget {
            limits.walkBudget = min(limits.walkBudget, max(0, walkBudget))
        }
        return AuthoritativeDNSFetcher(
            transport: Port53AuthoritativeDNSTransport(),
            limits: limits
        )
    }

    func response(toQuery wire: Data) async -> DNSWireDelivery? {
        if ProcessInfo.processInfo.arguments.contains("-UITestMode"),
           transport is Port53AuthoritativeDNSTransport {
            return nil
        }
        guard let asked = DNSMessage.parse(wire),
              asked.questions.count == 1,
              let question = asked.questions.first else {
            return nil
        }
        if startedAt == nil {
            startedAt = clock.now()
        }
        let cacheKey = "\(question.name.presentation)|\(question.type)"
        if let cached = messageCache[cacheKey] {
            return rewrittenDelivery(cached, id: asked.id, question: question)
        }
        guard await primeRoot() else { return nil }
        guard let answer = await resolve(
            name: question.name,
            type: question.type,
            chaseDepth: 0,
            fullQNameFallback: false
        ) else {
            return nil
        }
        messageCache[cacheKey] = answer
        return rewrittenDelivery(answer, id: asked.id, question: question)
    }

    /// Queries recorded for tests. Production callers do not use this.
    #if DEBUG
    func _test_queryCount() -> Int { queries }
    #endif

    private func rewrittenDelivery(
        _ message: Data,
        id: UInt16,
        question: DNSQuestion
    ) -> DNSWireDelivery? {
        guard var parsed = DNSMessage.parse(message),
              parsed.isResponse,
              parsed.questions.count == 1,
              parsed.questions[0] == question,
              !parsed.truncated else {
            return nil
        }
        var bytes = parsed.raw
        guard bytes.count >= 2 else { return nil }
        bytes[0] = UInt8(id >> 8)
        bytes[1] = UInt8(id & 0xFF)
        parsed.id = id
        parsed.raw = bytes
        return DNSWireDelivery(message: bytes, responseDate: nil)
    }

    private func primeRoot() async -> Bool {
        if nsCache[.root] != nil { return true }
        var servers = hintAddresses()
        servers.shuffle()
        let tried = Array(servers.prefix(limits.nameServersPerZone))
        for server in tried {
            guard let message = await query(
                name: .root,
                type: DNSType.ns,
                server: server
            ) else {
                continue
            }
            let names = nameServerNames(in: message, owner: .root)
            guard !names.isEmpty else { continue }
            nsCache[.root] = names
            storeGlue(from: message, zone: .root, nameServers: names)
            return true
        }
        return false
    }

    private func resolve(
        name: DNSName,
        type: UInt16,
        chaseDepth: Int,
        fullQNameFallback: Bool
    ) async -> Data? {
        guard chaseDepth <= limits.nameServerChaseDepth else { return nil }
        if resolvingNames.contains(name) { return nil }
        resolvingNames.insert(name)
        defer { resolvingNames.remove(name) }

        var zone = closestCachedZone(for: name)
        var nameServers = nsCache[zone] ?? []
        var depth = 0
        var useFullQName = fullQNameFallback
        var visitedZones: Set<DNSName> = [zone]

        while depth <= limits.referralDepth {
            guard budgetRemains() else { return nil }
            guard !nameServers.isEmpty else { return nil }
            let servers = await addresses(
                for: nameServers,
                zone: zone,
                chaseDepth: chaseDepth
            )
            guard !servers.isEmpty else { return nil }

            let minimised = zone.minimisedName(toward: name) ?? name
            let atAuthoritativeStep = useFullQName || minimised == name
            let queryName = atAuthoritativeStep ? name : minimised
            let queryType = atAuthoritativeStep ? type : DNSType.ns

            var followed = false
            for server in servers.prefix(limits.nameServersPerZone) {
                guard let message = await query(
                    name: queryName,
                    type: queryType,
                    server: server
                ) else {
                    continue
                }
                if containsAlias(message, name: queryName) {
                    return nil
                }
                if atAuthoritativeStep, isFinalAnswer(message, name: name, type: type) {
                    return message.raw
                }
                if let referral = referral(in: message, qname: name, currentZone: zone) {
                    guard !visitedZones.contains(referral.zone) else { continue }
                    zone = referral.zone
                    nameServers = referral.nameServers
                    nsCache[zone] = referral.nameServers
                    storeGlue(from: message, zone: zone, nameServers: referral.nameServers)
                    visitedZones.insert(zone)
                    depth += 1
                    followed = true
                    break
                }
                if !atAuthoritativeStep,
                   isFinalAnswer(message, name: queryName, type: DNSType.ns) {
                    let names = nameServerNames(in: message, owner: queryName)
                    if !names.isEmpty, queryName.isInZone(zone), queryName != zone {
                        guard !visitedZones.contains(queryName) else { continue }
                        zone = queryName
                        nameServers = names
                        nsCache[zone] = names
                        storeGlue(from: message, zone: zone, nameServers: names)
                        visitedZones.insert(zone)
                        depth += 1
                        followed = true
                        break
                    }
                }
            }
            if followed { continue }
            if !useFullQName {
                useFullQName = true
                continue
            }
            return nil
        }
        return nil
    }

    /// Deepest cached zone that still contains `name`. A later subquery reuses
    /// NS sets already learned in this walk instead of asking the root again.
    private func closestCachedZone(for name: DNSName) -> DNSName {
        var candidate = name
        while true {
            if let cached = nsCache[candidate], !cached.isEmpty {
                return candidate
            }
            guard let parent = candidate.parent() else { return .root }
            candidate = parent
        }
    }

    private func addresses(
        for nameServers: [DNSName],
        zone: DNSName,
        chaseDepth: Int
    ) async -> [AuthoritativeDNSServerAddress] {
        var names = nameServers
        names.shuffle()
        var found: [AuthoritativeDNSServerAddress] = []
        for name in names.prefix(limits.nameServersPerZone) {
            if let cached = addressCache[name], !cached.isEmpty {
                found.append(contentsOf: cached)
                continue
            }
            if name.isInZone(zone), let glued = addressCache[name], !glued.isEmpty {
                found.append(contentsOf: glued)
                continue
            }
            if chaseDepth >= limits.nameServerChaseDepth { continue }
            var resolved: [AuthoritativeDNSServerAddress] = []
            if let aaaa = await resolve(
                name: name,
                type: DNSType.aaaa,
                chaseDepth: chaseDepth + 1,
                fullQNameFallback: false
            ), let message = DNSMessage.parse(aaaa) {
                resolved.append(contentsOf: addresses(in: message, name: name, type: DNSType.aaaa))
            }
            if let a = await resolve(
                name: name,
                type: DNSType.a,
                chaseDepth: chaseDepth + 1,
                fullQNameFallback: false
            ), let message = DNSMessage.parse(a) {
                resolved.append(contentsOf: addresses(in: message, name: name, type: DNSType.a))
            }
            if !resolved.isEmpty {
                addressCache[name] = resolved
                found.append(contentsOf: resolved)
            }
        }
        found.shuffle()
        return found
    }

    private func query(
        name: DNSName,
        type: UInt16,
        server: AuthoritativeDNSServerAddress
    ) async -> DNSMessage? {
        let attemptKey = "\(name.presentation)|\(type)|\(server.presentation)"
        if let cached = queryCache[attemptKey] { return cached }
        if failedAttempts.contains(attemptKey) { return nil }
        guard budgetRemains(), queries < limits.queryCap else { return nil }

        let id = UInt16.random(in: UInt16.min...UInt16.max)
        let wire = DNSMessage.iterativeQuery(id: id, name: name, type: type)
        guard let asked = DNSMessage.parse(wire) else { return nil }

        queries += 1
        let timeout = min(limits.udpTimeout, remainingBudget())
        guard timeout > 0 else { return nil }
        let udp = await transport.exchange(
            query: wire,
            server: server,
            timeout: timeout,
            usingTCP: false
        )
        guard let udpMessage = acceptedMessage(udp, asked: asked, id: id, server: server) else {
            failedAttempts.insert(attemptKey)
            return nil
        }
        if udpMessage.truncated {
            guard queries < limits.queryCap, budgetRemains() else {
                failedAttempts.insert(attemptKey)
                return nil
            }
            queries += 1
            let tcpTimeout = min(limits.udpTimeout, remainingBudget())
            guard tcpTimeout > 0 else {
                failedAttempts.insert(attemptKey)
                return nil
            }
            let tcp = await transport.exchange(
                query: wire,
                server: server,
                timeout: tcpTimeout,
                usingTCP: true
            )
            guard let tcpMessage = acceptedMessage(tcp, asked: asked, id: id, server: server),
                  !tcpMessage.truncated else {
                failedAttempts.insert(attemptKey)
                return nil
            }
            queryCache[attemptKey] = tcpMessage
            return tcpMessage
        }
        queryCache[attemptKey] = udpMessage
        return udpMessage
    }

    private func acceptedMessage(
        _ outcome: AuthoritativeDNSTransportOutcome,
        asked: DNSMessage,
        id: UInt16,
        server: AuthoritativeDNSServerAddress
    ) -> DNSMessage? {
        guard case .datagram(let data, let source) = outcome else { return nil }
        guard source == server else { return nil }
        guard let message = DNSMessage.parse(data),
              message.isResponse,
              message.id == id,
              message.matchesQuestion(of: asked) else {
            return nil
        }
        if message.rcode != 0 && message.rcode != 3 { return nil }
        return message
    }

    /// A fetch is final only when the answer section carries the asked type.
    /// An authoritative empty answer, NXDOMAIN, or NODATA stays a failed fetch.
    /// Every iterative negative stays temporary. There is no NSEC or NSEC3 proof.
    private func isFinalAnswer(_ message: DNSMessage, name: DNSName, type: UInt16) -> Bool {
        if containsAlias(message, name: name) { return false }
        return message.answers.contains {
            $0.name == name && $0.type == type && $0.klass == DNSType.internet
        }
    }

    private func containsAlias(_ message: DNSMessage, name: DNSName) -> Bool {
        let records = message.answers + message.authority
        return records.contains {
            $0.name == name && ($0.type == DNSType.cname || $0.type == DNSType.dname)
        } || message.answers.contains {
            $0.type == DNSType.cname || $0.type == DNSType.dname
        }
    }

    private func referral(
        in message: DNSMessage,
        qname: DNSName,
        currentZone: DNSName
    ) -> (zone: DNSName, nameServers: [DNSName])? {
        let nsRecords = message.authority.filter {
            $0.type == DNSType.ns && $0.klass == DNSType.internet
        }
        guard let owner = nsRecords.first?.name else { return nil }
        guard nsRecords.allSatisfy({ $0.name == owner }) else { return nil }
        guard qname.isInZone(owner) else { return nil }
        guard owner.isInZone(currentZone), owner != currentZone else { return nil }
        let names = nsRecords.compactMap { $0.targetName(in: message) }
        guard !names.isEmpty else { return nil }
        return (owner, names)
    }

    private func nameServerNames(in message: DNSMessage, owner: DNSName) -> [DNSName] {
        let records = (message.answers + message.authority).filter {
            $0.name == owner && $0.type == DNSType.ns && $0.klass == DNSType.internet
        }
        return records.compactMap { $0.targetName(in: message) }
    }

    private func storeGlue(from message: DNSMessage, zone: DNSName, nameServers: [DNSName]) {
        for name in nameServers where name.isInZone(zone) {
            var addresses = addressCache[name] ?? []
            addresses.append(contentsOf: self.addresses(in: message, name: name, type: DNSType.aaaa))
            addresses.append(contentsOf: self.addresses(in: message, name: name, type: DNSType.a))
            if !addresses.isEmpty {
                addressCache[name] = unique(addresses)
            }
        }
    }

    private func addresses(
        in message: DNSMessage,
        name: DNSName,
        type: UInt16
    ) -> [AuthoritativeDNSServerAddress] {
        let records = (message.answers + message.additional).filter {
            $0.name == name && $0.type == type && $0.klass == DNSType.internet
        }
        return records.compactMap { record in
            if type == DNSType.a {
                return ipv4Address(record.rdata)
            }
            if type == DNSType.aaaa {
                return ipv6Address(record.rdata)
            }
            return nil
        }
    }

    private func hintAddresses() -> [AuthoritativeDNSServerAddress] {
        var servers: [AuthoritativeDNSServerAddress] = []
        for hint in hints {
            if let v6 = ipv6Address(presentation: hint.ipv6) {
                servers.append(v6)
            }
            if let v4 = ipv4Address(presentation: hint.ipv4) {
                servers.append(v4)
            }
        }
        return servers
    }

    private func budgetRemains() -> Bool {
        remainingBudget() > 0 && queries < limits.queryCap
    }

    private func remainingBudget() -> TimeInterval {
        guard let startedAt else { return limits.walkBudget }
        return limits.walkBudget - (clock.now() - startedAt)
    }

    private func unique(_ addresses: [AuthoritativeDNSServerAddress]) -> [AuthoritativeDNSServerAddress] {
        var seen: Set<AuthoritativeDNSServerAddress> = []
        var result: [AuthoritativeDNSServerAddress] = []
        for address in addresses where seen.insert(address).inserted {
            result.append(address)
        }
        return result
    }
}

/// Monotonic clock for the iterative walk budget.
protocol AuthoritativeDNSClock: Sendable {
    func now() -> TimeInterval
}

struct SystemAuthoritativeDNSClock: AuthoritativeDNSClock {
    func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }
}

/// UDP and TCP port 53 transport. `-UITestMode` returns unreachable and opens no socket.
///
/// Each attempt opens a new `NWConnection`, so the system assigns a fresh local
/// port. The connection is cancelled when the attempt ends.
///
/// - SeeAlso: ``AuthoritativeDNSFetcher``, ``<doc:Security-Invariants>`` Invariant 1
struct Port53AuthoritativeDNSTransport: AuthoritativeDNSTransport {
    func exchange(
        query: Data,
        server: AuthoritativeDNSServerAddress,
        timeout: TimeInterval,
        usingTCP: Bool
    ) async -> AuthoritativeDNSTransportOutcome {
        if ProcessInfo.processInfo.arguments.contains("-UITestMode") {
            return .unreachable
        }
        guard timeout > 0 else { return .timedOut }
        guard let endpoint = endpoint(for: server) else { return .failed }
        let parameters: NWParameters = usingTCP ? .tcp : .udp
        let connection = NWConnection(to: endpoint, using: parameters)
        let box = Port53ExchangeBox()
        return await withCheckedContinuation { continuation in
            box.attach(continuation: continuation, connection: connection)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if usingTCP {
                        Self.sendTCP(query, on: connection, box: box, server: server)
                    } else {
                        Self.sendUDP(query, on: connection, box: box, server: server)
                    }
                case .failed(let error):
                    box.resume(Self.outcome(for: error))
                case .cancelled:
                    box.resume(.failed)
                default:
                    break
                }
            }
            connection.start(queue: box.queue)
            box.queue.asyncAfter(deadline: .now() + timeout) {
                box.resume(.timedOut)
            }
        }
    }

    private func endpoint(for server: AuthoritativeDNSServerAddress) -> NWEndpoint? {
        guard let port = NWEndpoint.Port(rawValue: SecurityConfiguration.current.iterativeDNSPort) else {
            return nil
        }
        switch server.family {
        case .v4:
            guard let address = IPv4Address(server.presentation) else { return nil }
            return .hostPort(host: .ipv4(address), port: port)
        case .v6:
            guard let address = IPv6Address(server.presentation) else { return nil }
            return .hostPort(host: .ipv6(address), port: port)
        }
    }

    private static func sendUDP(
        _ query: Data,
        on connection: NWConnection,
        box: Port53ExchangeBox,
        server: AuthoritativeDNSServerAddress
    ) {
        connection.send(content: query, completion: .contentProcessed { error in
            if let error {
                box.resume(outcome(for: error))
                return
            }
            connection.receiveMessage { content, _, _, error in
                if let error {
                    box.resume(outcome(for: error))
                    return
                }
                guard let content, !content.isEmpty,
                      content.count <= DNSMessageParseLimit.messageBytes else {
                    box.resume(.failed)
                    return
                }
                box.resume(.datagram(content, source: sourceAddress(of: connection, fallback: server)))
            }
        })
    }

    private static func sendTCP(
        _ query: Data,
        on connection: NWConnection,
        box: Port53ExchangeBox,
        server: AuthoritativeDNSServerAddress
    ) {
        var framed = Data()
        framed.appendU16(UInt16(query.count))
        framed.append(query)
        connection.send(content: framed, completion: .contentProcessed { error in
            if let error {
                box.resume(outcome(for: error))
                return
            }
            receiveTCPLength(on: connection, box: box, server: server)
        })
    }

    private static func receiveTCPLength(
        on connection: NWConnection,
        box: Port53ExchangeBox,
        server: AuthoritativeDNSServerAddress
    ) {
        connection.receive(minimumIncompleteLength: 2, maximumLength: 2) { content, _, _, error in
            if let error {
                box.resume(outcome(for: error))
                return
            }
            guard let content, content.count == 2 else {
                box.resume(.failed)
                return
            }
            let length = Int(UInt16(content[0]) << 8 | UInt16(content[1]))
            guard length > 0, length <= DNSMessageParseLimit.messageBytes else {
                box.resume(.failed)
                return
            }
            receiveTCPBody(length: length, on: connection, box: box, server: server)
        }
    }

    private static func receiveTCPBody(
        length: Int,
        on connection: NWConnection,
        box: Port53ExchangeBox,
        server: AuthoritativeDNSServerAddress
    ) {
        connection.receive(minimumIncompleteLength: length, maximumLength: length) { content, _, _, error in
            if let error {
                box.resume(outcome(for: error))
                return
            }
            guard let content, content.count == length else {
                box.resume(.failed)
                return
            }
            box.resume(.datagram(content, source: sourceAddress(of: connection, fallback: server)))
        }
    }

    private static func sourceAddress(
        of connection: NWConnection,
        fallback: AuthoritativeDNSServerAddress
    ) -> AuthoritativeDNSServerAddress {
        guard let remote = connection.currentPath?.remoteEndpoint else { return fallback }
        switch remote {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let address):
                return ipv4Address(presentation: "\(address)") ?? fallback
            case .ipv6(let address):
                return ipv6Address(presentation: "\(address)") ?? fallback
            default:
                return fallback
            }
        default:
            return fallback
        }
    }

    private static func outcome(for error: NWError) -> AuthoritativeDNSTransportOutcome {
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED, .ECONNRESET:
                return .refused
            case .ENETUNREACH, .EHOSTUNREACH, .ENETDOWN, .EADDRNOTAVAIL:
                return .unreachable
            case .ETIMEDOUT:
                return .timedOut
            default:
                return .failed
            }
        case .dns:
            return .failed
        default:
            return .failed
        }
    }
}

/// Resumes one port-53 continuation and cancels its connection.
///
/// SAFETY: Network.framework callbacks arrive on ``queue``. The mutex makes
/// ``resume(_:)`` claim-once so a timeout and a late datagram cannot both
/// resume the continuation. `NWConnection` is not `Sendable`; it is stored
/// only for `cancel()`.
private final class Port53ExchangeBox: @unchecked Sendable {
    let queue = DispatchQueue(label: "radio.lutheran.authoritative-dns")
    private let state = Mutex<Port53ExchangeState>(Port53ExchangeState())

    func attach(
        continuation: CheckedContinuation<AuthoritativeDNSTransportOutcome, Never>,
        connection: NWConnection
    ) {
        state.withLock { current in
            current.continuation = continuation
            current.connection = connection
        }
    }

    func resume(_ outcome: AuthoritativeDNSTransportOutcome) {
        let pair = state.withLock { current -> (
            CheckedContinuation<AuthoritativeDNSTransportOutcome, Never>?,
            NWConnection?
        ) in
            guard !current.resumed else { return (nil, nil) }
            current.resumed = true
            let continuation = current.continuation
            let connection = current.connection
            current.continuation = nil
            current.connection = nil
            return (continuation, connection)
        }
        pair.1?.cancel()
        pair.0?.resume(returning: outcome)
    }
}

private struct Port53ExchangeState {
    var resumed = false
    var continuation: CheckedContinuation<AuthoritativeDNSTransportOutcome, Never>?
    var connection: NWConnection?
}

private func ipv4Address(_ rdata: Data) -> AuthoritativeDNSServerAddress? {
    guard rdata.count == 4 else { return nil }
    let presentation = rdata.map(String.init).joined(separator: ".")
    return ipv4Address(presentation: presentation)
}

private func ipv4Address(presentation: String) -> AuthoritativeDNSServerAddress? {
    guard let address = IPv4Address(presentation) else { return nil }
    return AuthoritativeDNSServerAddress(
        family: .v4,
        presentation: "\(address)",
        raw: Data(address.rawValue)
    )
}

private func ipv6Address(_ rdata: Data) -> AuthoritativeDNSServerAddress? {
    guard rdata.count == 16 else { return nil }
    var parts: [String] = []
    parts.reserveCapacity(8)
    var index = 0
    while index < 16 {
        let value = UInt16(rdata[index]) << 8 | UInt16(rdata[index + 1])
        parts.append(String(value, radix: 16))
        index += 2
    }
    return ipv6Address(presentation: parts.joined(separator: ":"))
}

private func ipv6Address(presentation: String) -> AuthoritativeDNSServerAddress? {
    guard let address = IPv6Address(presentation) else { return nil }
    // IPv6Address presentation can compress. Keep a stable comparison form.
    let canonical = "\(address)"
    return AuthoritativeDNSServerAddress(
        family: .v6,
        presentation: canonical,
        raw: Data(address.rawValue)
    )
}
