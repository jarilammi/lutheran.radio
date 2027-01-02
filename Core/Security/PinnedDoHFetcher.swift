//
//  PinnedDoHFetcher.swift
//  Core
//
//  Created by Jari Lammi on 30.10.2026.
//
//  RFC 8484 DNS wire transport over HTTPS. Each resolver is authenticated by
//  its own SPKI pin plus the system trust store. This session does not set
//  `requiresDNSSECValidation`: that flag is what stalls when the system
//  validator never calls back. The AD bit on the DNS message is not read.
//  Each resolver session requires TLS 1.3 and does not set a maximum version.
//
//  One ``PinnedDoHFetcher`` keeps one ephemeral `URLSession` per resolver host
//  and reuses it for every query that fetcher posts. Resolver hosts do not
//  share a session. ``resolverWalkFetchers()`` gives the next fetcher its own
//  sessions. The first host is ``security.cloudflare-dns.com``, and
//  ``dns.quad9.net`` is the last of those walks.
//  ``DNSSECResolverWalk`` finishes them when that walk attempt returns, before
//  the next fetcher runs. A later walk does not inherit the connection or cookies.
//
//  Pin failure, a redirect, a truncated message, a question that does not
//  match the query, or any rcode other than NOERROR / NXDOMAIN skips that
//  resolver inside this one query. The first well-formed message is what the
//  current ``DNSSECWalk`` verifies. That message keeps the response `Date`
//  header. A missing header stays nil.
//  This fetcher does not ask another resolver for a second opinion on that message.
//  A signature or chain failure is a new walk in ``DNSSECResolverWalk``, bound
//  to the next resolver alone. The AD bit is not read.
//
//  - SeeAlso: ``DNSSECWalk``, ``DNSSECResolverWalk``, ``SecurityConfiguration/pinnedDoHResolvers``,
//    ``<doc:Security-Invariants>`` Invariant 1
//

import Foundation
// ``PinnedDoHSessionOwner`` holds the host-to-session map in a `Mutex`.
// Copies of one ``PinnedDoHFetcher`` share that owner. ``session(for:)`` and
// ``invalidate()`` stay synchronous, and `deinit` calls
// `finishTasksAndInvalidate()` before the owner is released. That call runs
// after `withLock` returns: this mutex is not recursive.
import Synchronization
@unsafe @preconcurrency import Security

/// One pinned DNS-over-HTTPS resolver. The host and SPKI live only in ``SecurityConfiguration``.
public struct PinnedDoHResolver: Sendable, Equatable {
    public var host: String
    public var spkiSHA256Base64: String

    public init(host: String, spkiSHA256Base64: String) {
        self.host = host
        self.spkiSHA256Base64 = spkiSHA256Base64
    }
}

/// Posts DNS queries to pinned resolvers in order.
///
/// One value keeps one ephemeral `URLSession` per resolver host and reuses it
/// across the queries that value makes. Resolver hosts do not share a session.
/// ``resolverWalkFetchers()`` gives the next fetcher a new session owner, so a
/// later walk does not inherit the connection or cookies.
/// ``DNSSECResolverWalk`` calls ``invalidateSessions()`` when that walk attempt
/// returns, before the next fetcher runs.
///
/// `resolvers` nil reads ``SecurityConfiguration/pinnedDoHResolvers`` when the
/// query runs. A non-nil list is the only set this fetcher may post to.
/// ``resolverWalkFetchers()`` is the production order: the full list, then one
/// fetcher per later resolver.
///
/// - SeeAlso: ``DNSSECResolverWalk``, ``<doc:Security-Invariants>`` Invariant 1
struct PinnedDoHFetcher: DNSWireFetching {
    /// Resolvers this fetcher may post to. Nil reads ``SecurityConfiguration/pinnedDoHResolvers`` at query time.
    let resolvers: [PinnedDoHResolver]?
    /// Sessions for this fetcher only. Copies of this value share the owner. A new value does not.
    private let sessions = PinnedDoHSessionOwner()

    init(resolvers: [PinnedDoHResolver]? = nil) {
        self.resolvers = resolvers
    }

    /// Ephemeral configuration for one resolver's reused DoH session.
    ///
    /// Cache and credential storage are nil. The request cache policy ignores
    /// local and remote caches. Request and resource timeouts are 4 seconds.
    /// `waitsForConnectivity` stays false so a missing name, an unreachable
    /// network, or a refused answer leaves that resolver immediately. A timeout
    /// still uses the 4 s bound. The minimum TLS version is 1.3. No maximum
    /// version is set. `requiresDNSSECValidation` is left unset (the property
    /// defaults to false). This fetch exists because that flag produced no callback.
    ///
    /// - Returns: A new configuration. Each `URLSession` copies it.
    /// - SeeAlso: ``DNSSECResolverWalk``, ``<doc:Security-Invariants>`` Invariant 1
    static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 4
        // Fail fast. Do not wait for a path that is already down.
        configuration.waitsForConnectivity = false
        // Floor only. No maximum version is set.
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv13
        // SECURITY: Do not set requiresDNSSECValidation. The default is false.
        // Setting it is the stall this fetch exists to avoid. Authenticate the resolver by SPKI.
        return configuration
    }

    /// Finishes every session this fetcher opened.
    ///
    /// ``DNSSECResolverWalk`` calls this when the walk attempt returns, before
    /// the next fetcher runs. A second call does nothing. ``DNSWireFetching``
    /// has no close method, so fixture fetchers are unchanged.
    func invalidateSessions() {
        sessions.invalidate()
    }

    /// First fetcher posts to every pinned resolver. Each later fetcher posts to one remaining resolver.
    ///
    /// - Parameter requestTimeout: Wait for each HTTPS request. Production passes
    ///   the lesser of 4 s and the remaining allow-list ceiling.
    static func resolverWalkFetchers(requestTimeout: TimeInterval = 4) -> [PinnedDoHFetcher] {
        let resolvers = SecurityConfiguration.current.pinnedDoHResolvers
        guard !resolvers.isEmpty else { return [] }
        var first = PinnedDoHFetcher(resolvers: resolvers)
        first.requestTimeout = requestTimeout
        var fetchers = [first]
        for resolver in resolvers.dropFirst() {
            var next = PinnedDoHFetcher(resolvers: [resolver])
            next.requestTimeout = requestTimeout
            fetchers.append(next)
        }
        return fetchers
    }

    /// Remaining wait for this check. Nil uses the 4 s session bound.
    var requestTimeout: TimeInterval = 4

    func response(toQuery wire: Data) async -> DNSWireDelivery? {
        if ProcessInfo.processInfo.arguments.contains("-UITestMode") {
            return nil
        }
        let list = resolvers ?? SecurityConfiguration.current.pinnedDoHResolvers
        for resolver in list {
            guard let posted = await post(wire, resolver: resolver) else { continue }
            if isWellFormed(posted.message, query: wire) {
                return posted
            }
            #if DEBUG
            DoHWalkDebug.record("\(resolver.host) rejected message: \(wellFormedFailure(posted.message, query: wire))")
            #endif
        }
        return nil
    }

    /// IMF-fixdate (`EEE, dd MMM yyyy HH:mm:ss zzz`). Nil when `field` is missing or not that form.
    ///
    /// A nil date does not become the device clock. ``DNSSECWalk`` treats a missing
    /// header as no evidence that the phone is fast.
    private static func httpDate(from field: String?) -> Date? {
        guard let field else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: field)
    }

    private func post(_ wire: Data, resolver: PinnedDoHResolver) async -> DNSWireDelivery? {
        guard let url = URL(string: "https://\(resolver.host)/dns-query") else {
            #if DEBUG
            DoHWalkDebug.record("\(resolver.host) URL rejected")
            #endif
            return nil
        }
        guard let session = sessions.session(for: resolver) else {
            #if DEBUG
            DoHWalkDebug.record("\(resolver.host) session not created (pin is not 32 bytes)")
            #endif
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/dns-message", forHTTPHeaderField: "Content-Type")
        request.setValue("application/dns-message", forHTTPHeaderField: "Accept")
        request.httpBody = wire
        request.timeoutInterval = requestTimeout
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, data.count <= 65_536 else {
                #if DEBUG
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                DoHWalkDebug.record("\(resolver.host) HTTP status=\(status) bytes=\(data.count)")
                #endif
                return nil
            }
            if let type = http.value(forHTTPHeaderField: "Content-Type"),
               !type.lowercased().contains("dns-message") {
                #if DEBUG
                DoHWalkDebug.record("\(resolver.host) content-type=\(type)")
                #endif
                return nil
            }
            return DNSWireDelivery(
                message: data,
                responseDate: Self.httpDate(from: http.value(forHTTPHeaderField: "Date"))
            )
        } catch {
            #if DEBUG
            let nsError = error as NSError
            let streamDomain = nsError.userInfo["_kCFStreamErrorDomainKey"] ?? "nil"
            let streamCode = nsError.userInfo["_kCFStreamErrorCodeKey"] ?? "nil"
            DoHWalkDebug.record("\(resolver.host) URLSession error domain=\(nsError.domain) code=\(nsError.code) streamDomain=\(streamDomain) streamCode=\(streamCode)")
            #endif
            // A missing name, an unreachable network, or a refused answer already
            // returned. Do not wait out the rest of the 4 s bound.
            _ = Self.leavesResolverImmediately(for: error)
            return nil
        }
    }

    /// `true` when this error means the resolver cannot be used now.
    ///
    /// A timeout is not this case. The 4 s bound still applies to a slow reply.
    static func leavesResolverImmediately(for error: Error) -> Bool {
        let code = URLError.Code(rawValue: (error as NSError).code)
        switch code {
        case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
             .notConnectedToInternet, .networkConnectionLost, .internationalRoamingOff,
             .dataNotAllowed, .secureConnectionFailed:
            return (error as NSError).domain == NSURLErrorDomain
        default:
            return false
        }
    }

    #if DEBUG
    /// Names the ``isWellFormed(_:query:)`` predicate that rejected `response`. Diagnostic only.
    private func wellFormedFailure(_ response: Data, query: Data) -> String {
        guard let queryMessage = DNSMessage.parse(query) else { return "query-unparsed" }
        guard let message = DNSMessage.parse(response) else { return "unparsed" }
        if !message.isResponse { return "not-response" }
        if message.id != queryMessage.id { return "id" }
        if !message.matchesQuestion(of: queryMessage) { return "question" }
        if message.truncated { return "truncated" }
        if message.rcode != 0 && message.rcode != 3 { return "rcode=\(message.rcode)" }
        return "none"
    }
    #endif

    private func isWellFormed(_ response: Data, query: Data) -> Bool {
        guard let queryMessage = DNSMessage.parse(query),
              let message = DNSMessage.parse(response),
              message.isResponse,
              message.id == queryMessage.id,
              message.matchesQuestion(of: queryMessage),
              !message.truncated,
              message.rcode == 0 || message.rcode == 3 else {
            return false
        }
        return true
    }

    /// Builds the pinned session for `resolver`. Nil when the SPKI pin is not 32 bytes.
    /// The caller stores one session per host and does not build another for that host.
    fileprivate static func makeSession(for resolver: PinnedDoHResolver) -> URLSession? {
        guard let pin = pinFingerprint(resolver.spkiSHA256Base64) else { return nil }
        let delegate = DoHPinDelegate(pin: pin)
        return URLSession(configuration: sessionConfiguration(), delegate: delegate, delegateQueue: nil)
    }

    private static func pinFingerprint(_ base64: String) -> CertificateFingerprint? {
        guard let bytes = Data(base64Encoded: base64), bytes.count == CertificateFingerprint.byteCount else {
            return nil
        }
        return CertificateFingerprint(bytes: [UInt8](bytes))
    }

    #if DEBUG
    /// Opens the reused session for `resolver` without posting a query.
    /// The same host on this fetcher returns the same object. A bad pin returns nil.
    func _test_sessionIdentifier(for resolver: PinnedDoHResolver) -> ObjectIdentifier? {
        sessions.identifier(for: resolver)
    }

    /// Sessions this fetcher still holds. Zero after ``invalidateSessions()``.
    var _test_openSessionCount: Int { sessions.openCount }
    #endif
}

/// One ephemeral `URLSession` per resolver host for a single ``PinnedDoHFetcher``.
///
/// Copies of the fetcher share this owner. The host map is the only mutable
/// state. A `Mutex` (`import Synchronization`) makes this class `Sendable`
/// and keeps ``session(for:)`` and ``invalidate()`` synchronous, including the
/// `deinit` backstop. `finishTasksAndInvalidate()` runs after `withLock`
/// returns: the mutex is not recursive, and invalidation can call the delegate.
/// ``DNSSECWalk`` awaits each query before the next. An overlapping
/// ``session(for:)`` still returns the session already stored for that host.
/// `URLSession` is `Sendable`. The network await stays outside the lock.
///
/// ``DNSSECResolverWalk`` calls ``invalidate()`` when the walk attempt returns,
/// before the next fetcher runs. `deinit` calls it again when the fetcher is
/// released without that call. A later walk does not inherit the connection
/// or cookies. There is no process-lifetime session.
///
/// - SeeAlso: ``PinnedDoHFetcher``, ``DNSSECResolverWalk``, ``<doc:Security-Invariants>`` Invariant 1
private final class PinnedDoHSessionOwner: Sendable {
    private let sessions = Mutex<[String: URLSession]>([:])

    /// The session already stored for `resolver.host`, or a new one.
    /// A pin that is not 32 bytes stores nothing.
    func session(for resolver: PinnedDoHResolver) -> URLSession? {
        sessions.withLock { map in
            if let existing = map[resolver.host] {
                return existing
            }
            guard let created = PinnedDoHFetcher.makeSession(for: resolver) else {
                return nil
            }
            map[resolver.host] = created
            return created
        }
    }

    /// Finishes every stored session and drops the references.
    /// A second call finds an empty map.
    func invalidate() {
        let open = sessions.withLock { map -> [URLSession] in
            let values = Array(map.values)
            map.removeAll()
            return values
        }
        for session in open {
            session.finishTasksAndInvalidate()
        }
    }

    deinit {
        invalidate()
    }

    #if DEBUG
    var openCount: Int {
        sessions.withLock { $0.count }
    }

    func identifier(for resolver: PinnedDoHResolver) -> ObjectIdentifier? {
        guard let session = session(for: resolver) else { return nil }
        return ObjectIdentifier(session)
    }
    #endif
}

#if DEBUG
/// DEBUG notes for one pinned-DoH walk. ``SecurityModelValidator`` copies them into the
/// `dnssec` / `-2` description so the existing transient log names the branch.
/// Acceptance is unchanged. Release builds omit this type.
enum DoHWalkDebug {
    private static let lines = Mutex<[String]>([])

    static func reset() {
        lines.withLock { $0.removeAll(keepingCapacity: true) }
    }

    static func record(_ message: String) {
        print("[DoHWalk] \(message)")
        lines.withLock { $0.append(message) }
    }

    static func failureDescription() -> String {
        let joined = lines.withLock { $0.joined(separator: "; ") }
        if joined.isEmpty {
            return "DNSSEC local verification failed"
        }
        return "DNSSEC local verification failed: \(joined)"
    }
}
#endif

/// Accepts a DoH handshake only when system trust succeeds and the leaf SPKI matches.
///
/// Redirects are refused. A pin mismatch cancels the challenge so the caller tries
/// the other resolver. This delegate does not call ``CertificateValidator``: that
/// actor's leaf pin is the media certificate, not the resolver.
// SAFETY: `pin` is an immutable value. The delegate methods do not mutate instance
// state. `NSObject` is not `Sendable`, so the conformance is unchecked.
private final class DoHPinDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let pin: CertificateFingerprint

    init(pin: CertificateFingerprint) {
        self.pin = pin
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return (.cancelAuthenticationChallenge, nil)
        }
        var error: CFError?
        // SAFETY: SecTrustEvaluateWithError writes `error` only on failure. The trust
        // object is the one URLSession presented for this resolver handshake.
        let trusted = unsafe SecTrustEvaluateWithError(trust, &error)
        #if DEBUG
        let host = task.originalRequest?.url?.host ?? "unknown"
        #endif
        guard trusted else {
            #if DEBUG
            DoHWalkDebug.record("\(host) trust evaluation failed")
            #endif
            return (.cancelAuthenticationChallenge, nil)
        }
        guard let leaf = SubjectPublicKeyInfo.leafFingerprint(trust: trust) else {
            #if DEBUG
            DoHWalkDebug.record("\(host) leaf SPKI unreadable")
            #endif
            return (.cancelAuthenticationChallenge, nil)
        }
        guard leaf.constantTimeMatches(pin) else {
            #if DEBUG
            DoHWalkDebug.record("\(host) pin mismatch presented=\(leaf.colonHexUppercase) compiled=\(pin.colonHexUppercase)")
            #endif
            return (.cancelAuthenticationChallenge, nil)
        }
        return (.useCredential, URLCredential(trust: trust))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}
