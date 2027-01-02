//
//  AuthoritativeDNSFetcherTests.swift
//  CoreTests
//
//  Created by Jari Lammi on 2.1.2027.
//
//  Stand-in authoritative servers only. No sockets, no live DNS, no DoH.
//  The fetcher walks from compiled-style hints, minimises referral QNAMEs,
//  and returns the authoritative wire bytes. Trust is not decided here.
//  A referral loop, a depth or query cap, a mismatched ID, question, or
//  source, and a CNAME or DNAME fail the walk. Truncation retries once
//  over TCP. `-UITestMode` does not open port 53.
//
//  - SeeAlso: ``AuthoritativeDNSFetcher``, ``DNSMessage/iterativeQuery(id:name:type:)``,
//    ``DNSMessageParseLimit``, ``<doc:Security-Invariants>`` Invariant 1
//

import Foundation
import Synchronization
import Testing
@testable import Core

@Suite("Authoritative DNS fetcher walks stand-in servers")
struct AuthoritativeDNSFetcherTests {

    /// Lasting property: referral queries carry only the labels that server
    /// needs. The full allow-list name is sent only to the child zone.
    @Test("Referral queries minimise the QNAME")
    func referralQueriesMinimiseTheQName() async throws {
        let standIn = try StandInHierarchy.netShaped()
        let fetcher = AuthoritativeDNSFetcher(
            transport: standIn,
            hints: standIn.hints,
            limits: .production
        )
        let name = try #require(DNSName(presentation: "securitymodels.example.test"))
        let query = DNSMessage.query(id: 42, name: name, type: DNSType.txt)
        let delivery = try #require(await fetcher.response(toQuery: query))
        let parsed = try #require(DNSMessage.parse(delivery.message))
        #expect(parsed.id == 42)
        #expect(parsed.answers.contains { $0.type == DNSType.txt })

        let recorded = standIn.queries.withLock { $0 }
        #expect(recorded.contains { $0.server == "192.0.2.1" && $0.name == "." && $0.type == DNSType.ns })
        #expect(recorded.contains { $0.server == "192.0.2.1" && $0.name == "test" && $0.type == DNSType.ns })
        #expect(recorded.contains { $0.server == "192.0.2.2" && $0.name == "example.test" && $0.type == DNSType.ns })
        #expect(recorded.contains {
            $0.server == "192.0.2.3" && $0.name == "securitymodels.example.test" && $0.type == DNSType.txt
        })
        #expect(!recorded.contains { $0.server == "192.0.2.1" && $0.name.contains("securitymodels") })
        #expect(!recorded.contains { $0.server == "192.0.2.2" && $0.name.contains("securitymodels") })
        #expect(recorded.allSatisfy { $0.recursionDesired == false })
    }

    /// Lasting property: iterative queries clear RD and keep the DO bit.
    @Test("An iterative query clears RD and keeps DO")
    func iterativeQueryClearsRDAndKeepsDO() throws {
        let name = try #require(DNSName(presentation: "example.test"))
        let wire = DNSMessage.iterativeQuery(id: 7, name: name, type: DNSType.txt)
        #expect(wire.count > 12)
        let flags = UInt16(wire[2]) << 8 | UInt16(wire[3])
        #expect(flags & 0x0100 == 0)
        #expect(flags & 0x0010 != 0)
        let parsed = try #require(DNSMessage.parse(wire))
        #expect(parsed.additional.contains { $0.type == DNSType.opt })
        let opt = try #require(parsed.additional.first { $0.type == DNSType.opt })
        #expect(opt.ttl & 0x0000_8000 != 0)
    }

    /// Lasting property: a referral loop is a failed walk.
    @Test("A referral loop fails the walk")
    func referralLoopFailsTheWalk() async throws {
        let standIn = try StandInHierarchy.referralLoop()
        let fetcher = AuthoritativeDNSFetcher(
            transport: standIn,
            hints: standIn.hints,
            limits: .production
        )
        let name = try #require(DNSName(presentation: "securitymodels.example.test"))
        let query = DNSMessage.query(id: 1, name: name, type: DNSType.txt)
        let delivery = await fetcher.response(toQuery: query)
        #expect(delivery == nil)
    }

    /// Lasting property: walking past the referral-depth cap fails closed.
    @Test("A walk past the referral depth fails")
    func walkPastReferralDepthFails() async throws {
        var limits = AuthoritativeDNSWalkLimits.production
        limits.referralDepth = 1
        let standIn = try StandInHierarchy.netShaped()
        let fetcher = AuthoritativeDNSFetcher(
            transport: standIn,
            hints: standIn.hints,
            limits: limits
        )
        let name = try #require(DNSName(presentation: "securitymodels.example.test"))
        let query = DNSMessage.query(id: 2, name: name, type: DNSType.txt)
        #expect(await fetcher.response(toQuery: query) == nil)
    }

    /// Lasting property: exhausting the query cap fails closed.
    @Test("A walk past the query cap fails")
    func walkPastQueryCapFails() async throws {
        var limits = AuthoritativeDNSWalkLimits.production
        limits.queryCap = 1
        let standIn = try StandInHierarchy.netShaped()
        let fetcher = AuthoritativeDNSFetcher(
            transport: standIn,
            hints: standIn.hints,
            limits: limits
        )
        let name = try #require(DNSName(presentation: "securitymodels.example.test"))
        let query = DNSMessage.query(id: 3, name: name, type: DNSType.txt)
        #expect(await fetcher.response(toQuery: query) == nil)
    }

    /// Lasting property: exhausting the host time budget fails closed.
    @Test("A walk past the time budget fails")
    func walkPastTimeBudgetFails() async throws {
        var limits = AuthoritativeDNSWalkLimits.production
        limits.walkBudget = 0
        let standIn = try StandInHierarchy.netShaped()
        let fetcher = AuthoritativeDNSFetcher(
            transport: standIn,
            hints: standIn.hints,
            limits: limits
        )
        let name = try #require(DNSName(presentation: "securitymodels.example.test"))
        let query = DNSMessage.query(id: 4, name: name, type: DNSType.txt)
        #expect(await fetcher.response(toQuery: query) == nil)
    }

    /// Lasting property: a truncated UDP answer is retried once over TCP,
    /// and the complete message is what the caller receives.
    @Test("A truncated answer is completed over TCP")
    func truncatedAnswerIsCompletedOverTCP() async throws {
        let standIn = try StandInHierarchy.netShaped(truncateChildTXT: true)
        let fetcher = AuthoritativeDNSFetcher(
            transport: standIn,
            hints: standIn.hints,
            limits: .production
        )
        let name = try #require(DNSName(presentation: "securitymodels.example.test"))
        let query = DNSMessage.query(id: 5, name: name, type: DNSType.txt)
        let delivery = try #require(await fetcher.response(toQuery: query))
        let parsed = try #require(DNSMessage.parse(delivery.message))
        #expect(!parsed.truncated)
        #expect(parsed.answers.contains { $0.type == DNSType.txt })
        let recorded = standIn.queries.withLock { $0 }
        #expect(recorded.contains { $0.usedTCP && $0.name == "securitymodels.example.test" })
    }

    /// Lasting property: a response whose ID does not match is not an answer.
    @Test("A mismatched ID is rejected")
    func mismatchedIDIsRejected() async throws {
        let standIn = try StandInHierarchy.netShaped(rewriteID: true)
        let fetcher = AuthoritativeDNSFetcher(
            transport: standIn,
            hints: standIn.hints,
            limits: .production
        )
        let name = try #require(DNSName(presentation: "securitymodels.example.test"))
        let query = DNSMessage.query(id: 6, name: name, type: DNSType.txt)
        #expect(await fetcher.response(toQuery: query) == nil)
    }

    /// Lasting property: a response whose question does not match is not an answer.
    @Test("A mismatched question is rejected")
    func mismatchedQuestionIsRejected() async throws {
        let standIn = try StandInHierarchy.netShaped(rewriteQuestion: true)
        let fetcher = AuthoritativeDNSFetcher(
            transport: standIn,
            hints: standIn.hints,
            limits: .production
        )
        let name = try #require(DNSName(presentation: "securitymodels.example.test"))
        let query = DNSMessage.query(id: 8, name: name, type: DNSType.txt)
        #expect(await fetcher.response(toQuery: query) == nil)
    }

    /// Lasting property: a datagram whose source is not the queried server is rejected.
    @Test("A mismatched source address is rejected")
    func mismatchedSourceIsRejected() async throws {
        let standIn = try StandInHierarchy.netShaped(rewriteSource: true)
        let fetcher = AuthoritativeDNSFetcher(
            transport: standIn,
            hints: standIn.hints,
            limits: .production
        )
        let name = try #require(DNSName(presentation: "securitymodels.example.test"))
        let query = DNSMessage.query(id: 9, name: name, type: DNSType.txt)
        #expect(await fetcher.response(toQuery: query) == nil)
    }

    /// Lasting property: a CNAME in the answer fails the walk. Aliases are not followed.
    @Test("A CNAME answer fails the walk")
    func cnameAnswerFailsTheWalk() async throws {
        let standIn = try StandInHierarchy.netShaped(answerCNAME: true)
        let fetcher = AuthoritativeDNSFetcher(
            transport: standIn,
            hints: standIn.hints,
            limits: .production
        )
        let name = try #require(DNSName(presentation: "securitymodels.example.test"))
        let query = DNSMessage.query(id: 10, name: name, type: DNSType.txt)
        #expect(await fetcher.response(toQuery: query) == nil)
    }

    /// Lasting property: a DNAME in the answer fails the walk.
    @Test("A DNAME answer fails the walk")
    func dnameAnswerFailsTheWalk() async throws {
        let standIn = try StandInHierarchy.netShaped(answerDNAME: true)
        let fetcher = AuthoritativeDNSFetcher(
            transport: standIn,
            hints: standIn.hints,
            limits: .production
        )
        let name = try #require(DNSName(presentation: "securitymodels.example.test"))
        let query = DNSMessage.query(id: 11, name: name, type: DNSType.txt)
        #expect(await fetcher.response(toQuery: query) == nil)
    }

    /// Lasting property: out-of-zone NS names are resolved by subquery and
    /// stay inside the query cap.
    @Test("Out-of-zone name servers resolve inside the query cap")
    func outOfZoneNameServersResolveInsideTheQueryCap() async throws {
        let standIn = try StandInHierarchy.outOfZoneNameServers()
        let fetcher = AuthoritativeDNSFetcher(
            transport: standIn,
            hints: standIn.hints,
            limits: .production
        )
        let name = try #require(DNSName(presentation: "securitymodels.example.test"))
        let query = DNSMessage.query(id: 12, name: name, type: DNSType.txt)
        let delivery = try #require(await fetcher.response(toQuery: query))
        let parsed = try #require(DNSMessage.parse(delivery.message))
        #expect(parsed.answers.contains { $0.type == DNSType.txt })
        let count = await fetcher._test_queryCount()
        #expect(count <= SecurityConfiguration.current.iterativeQueryCap)
        let recorded = standIn.queries.withLock { $0 }
        #expect(recorded.contains { $0.name == "com" })
        #expect(recorded.contains { $0.name == "a.gtld.test" || $0.name.hasSuffix("gtld.test") })
        #expect(recorded.contains { $0.name == "cdn.example.com" || $0.name.hasSuffix("cdn.example.com") })
    }

    /// Lasting property: the production port-53 transport does not open a
    /// socket under `-UITestMode`. The suite itself does not pass that
    /// argument, so this case calls `exchange` only when the argument is
    /// present. A stand-in walk never constructs the port-53 transport.
    @Test("UITestMode does not open port 53")
    func uiTestModeDoesNotOpenPort53() async throws {
        guard ProcessInfo.processInfo.arguments.contains("-UITestMode") else {
            return
        }
        let transport = Port53AuthoritativeDNSTransport()
        let server = try #require(ipv4ForTest("192.0.2.1"))
        let outcome = await transport.exchange(
            query: Data([0, 1]),
            server: server,
            timeout: 0.1,
            usingTCP: false
        )
        guard case .unreachable = outcome else {
            Issue.record("UITestMode must refuse port 53 without opening a socket")
            return
        }
        let fetcher = AuthoritativeDNSFetcher.production()
        let name = try #require(DNSName(presentation: "securitymodels.example.test"))
        let query = DNSMessage.query(id: 13, name: name, type: DNSType.txt)
        #expect(await fetcher.response(toQuery: query) == nil)
    }
}

/// Records one stand-in query.
struct RecordedAuthoritativeQuery: Sendable {
    var server: String
    var name: String
    var type: UInt16
    var recursionDesired: Bool
    var usedTCP: Bool
}

/// Stand-in hierarchy. Documentation addresses only. No sockets.
final class StandInHierarchy: AuthoritativeDNSTransport, @unchecked Sendable {
    let hints: [IANARootHint]
    let queries = Mutex<[RecordedAuthoritativeQuery]>([])
    private let zones: [String: StandInZone]
    private let truncateChildTXT: Bool
    private let rewriteID: Bool
    private let rewriteQuestion: Bool
    private let rewriteSource: Bool
    private let answerCNAME: Bool
    private let answerDNAME: Bool

    init(
        hints: [IANARootHint],
        zones: [String: StandInZone],
        truncateChildTXT: Bool = false,
        rewriteID: Bool = false,
        rewriteQuestion: Bool = false,
        rewriteSource: Bool = false,
        answerCNAME: Bool = false,
        answerDNAME: Bool = false
    ) {
        self.hints = hints
        self.zones = zones
        self.truncateChildTXT = truncateChildTXT
        self.rewriteID = rewriteID
        self.rewriteQuestion = rewriteQuestion
        self.rewriteSource = rewriteSource
        self.answerCNAME = answerCNAME
        self.answerDNAME = answerDNAME
    }

    static func netShaped(
        truncateChildTXT: Bool = false,
        rewriteID: Bool = false,
        rewriteQuestion: Bool = false,
        rewriteSource: Bool = false,
        answerCNAME: Bool = false,
        answerDNAME: Bool = false
    ) throws -> StandInHierarchy {
        let rootNS = try #require(DNSName(presentation: "a.root.test"))
        let tldNS = try #require(DNSName(presentation: "a.tld.test"))
        let childNS = try #require(DNSName(presentation: "ns.example.test"))
        let child = try #require(DNSName(presentation: "securitymodels.example.test"))
        let zones: [String: StandInZone] = [
            "192.0.2.1": StandInZone(
                zone: .root,
                nameServers: [rootNS],
                glue: [rootNS: "192.0.2.1"],
                referrals: [
                    try #require(DNSName(presentation: "test")): (
                        [tldNS],
                        [tldNS: "192.0.2.2"]
                    )
                ],
                answers: [:]
            ),
            "192.0.2.2": StandInZone(
                zone: try #require(DNSName(presentation: "test")),
                nameServers: [tldNS],
                glue: [tldNS: "192.0.2.2"],
                referrals: [
                    try #require(DNSName(presentation: "example.test")): (
                        [childNS],
                        [childNS: "192.0.2.3"]
                    )
                ],
                answers: [:]
            ),
            "192.0.2.3": StandInZone(
                zone: try #require(DNSName(presentation: "example.test")),
                nameServers: [childNS],
                glue: [childNS: "192.0.2.3"],
                referrals: [:],
                answers: [
                    "\(child.presentation)|\(DNSType.txt)": [
                        DNSRR(
                            name: child,
                            type: DNSType.txt,
                            klass: DNSType.internet,
                            ttl: 300,
                            rdata: Data([4]) + Data("hope".utf8)
                        )
                    ]
                ]
            ),
        ]
        return StandInHierarchy(
            hints: [IANARootHint(name: "a.root.test", ipv4: "192.0.2.1", ipv6: "2001:db8::1")],
            zones: zones,
            truncateChildTXT: truncateChildTXT,
            rewriteID: rewriteID,
            rewriteQuestion: rewriteQuestion,
            rewriteSource: rewriteSource,
            answerCNAME: answerCNAME,
            answerDNAME: answerDNAME
        )
    }

    static func referralLoop() throws -> StandInHierarchy {
        let rootNS = try #require(DNSName(presentation: "a.root.test"))
        let tldNS = try #require(DNSName(presentation: "a.tld.test"))
        let zones: [String: StandInZone] = [
            "192.0.2.1": StandInZone(
                zone: .root,
                nameServers: [rootNS],
                glue: [rootNS: "192.0.2.1"],
                referrals: [
                    try #require(DNSName(presentation: "test")): (
                        [tldNS],
                        [tldNS: "192.0.2.2"]
                    )
                ],
                answers: [:]
            ),
            "192.0.2.2": StandInZone(
                zone: try #require(DNSName(presentation: "test")),
                nameServers: [tldNS],
                glue: [tldNS: "192.0.2.2"],
                referrals: [
                    try #require(DNSName(presentation: "example.test")): (
                        [rootNS],
                        [rootNS: "192.0.2.1"]
                    )
                ],
                answers: [:]
            ),
        ]
        return StandInHierarchy(
            hints: [IANARootHint(name: "a.root.test", ipv4: "192.0.2.1", ipv6: "2001:db8::1")],
            zones: zones
        )
    }

    static func outOfZoneNameServers() throws -> StandInHierarchy {
        let rootNS = try #require(DNSName(presentation: "a.root.test"))
        let tldNS = try #require(DNSName(presentation: "a.tld.test"))
        let comNS = try #require(DNSName(presentation: "a.gtld.test"))
        let cdnNS = try #require(DNSName(presentation: "ns.cdn.example.com"))
        let childNS = try #require(DNSName(presentation: "ns.cdn.example.com"))
        let child = try #require(DNSName(presentation: "securitymodels.example.test"))
        let cdnZone = try #require(DNSName(presentation: "cdn.example.com"))
        let zones: [String: StandInZone] = [
            "192.0.2.1": StandInZone(
                zone: .root,
                nameServers: [rootNS],
                glue: [rootNS: "192.0.2.1"],
                referrals: [
                    try #require(DNSName(presentation: "test")): ([tldNS], [tldNS: "192.0.2.2"]),
                    try #require(DNSName(presentation: "com")): ([comNS], [:]),
                ],
                answers: [:]
            ),
            "192.0.2.2": StandInZone(
                zone: try #require(DNSName(presentation: "test")),
                nameServers: [tldNS],
                glue: [tldNS: "192.0.2.2"],
                referrals: [
                    try #require(DNSName(presentation: "example.test")): ([childNS], [:])
                ],
                answers: [
                    "\(comNS.presentation)|\(DNSType.a)": [
                        DNSRR(
                            name: comNS,
                            type: DNSType.a,
                            klass: DNSType.internet,
                            ttl: 300,
                            rdata: Data([192, 0, 2, 4])
                        )
                    ]
                ]
            ),
            "192.0.2.4": StandInZone(
                zone: try #require(DNSName(presentation: "com")),
                nameServers: [comNS],
                glue: [:],
                referrals: [
                    cdnZone: ([cdnNS], [cdnNS: "192.0.2.5"])
                ],
                answers: [:]
            ),
            "192.0.2.5": StandInZone(
                zone: cdnZone,
                nameServers: [cdnNS],
                glue: [cdnNS: "192.0.2.5"],
                referrals: [:],
                answers: [
                    "\(cdnNS.presentation)|\(DNSType.a)": [
                        DNSRR(
                            name: cdnNS,
                            type: DNSType.a,
                            klass: DNSType.internet,
                            ttl: 300,
                            rdata: Data([192, 0, 2, 3])
                        )
                    ]
                ]
            ),
            "192.0.2.3": StandInZone(
                zone: try #require(DNSName(presentation: "example.test")),
                nameServers: [childNS],
                glue: [:],
                referrals: [:],
                answers: [
                    "\(child.presentation)|\(DNSType.txt)": [
                        DNSRR(
                            name: child,
                            type: DNSType.txt,
                            klass: DNSType.internet,
                            ttl: 300,
                            rdata: Data([4]) + Data("hope".utf8)
                        )
                    ]
                ]
            ),
        ]
        return StandInHierarchy(
            hints: [IANARootHint(name: "a.root.test", ipv4: "192.0.2.1", ipv6: "2001:db8::1")],
            zones: zones
        )
    }

    func exchange(
        query: Data,
        server: AuthoritativeDNSServerAddress,
        timeout: TimeInterval,
        usingTCP: Bool
    ) async -> AuthoritativeDNSTransportOutcome {
        _ = timeout
        guard let asked = DNSMessage.parse(query),
              let question = asked.questions.first else {
            return .failed
        }
        let flags = query.count >= 4 ? (UInt16(query[2]) << 8 | UInt16(query[3])) : 0
        queries.withLock {
            $0.append(
                RecordedAuthoritativeQuery(
                    server: server.presentation,
                    name: question.name.presentation,
                    type: question.type,
                    recursionDesired: flags & 0x0100 != 0,
                    usedTCP: usingTCP
                )
            )
        }
        guard let zone = zones[server.presentation] else { return .unreachable }
        var responseQuestion = question
        if rewriteQuestion {
            responseQuestion = DNSQuestion(
                name: DNSName.root,
                type: question.type,
                klass: question.klass
            )
        }
        let built = zone.response(
            id: rewriteID ? asked.id &+ 1 : asked.id,
            question: responseQuestion,
            truncateTXT: truncateChildTXT && !usingTCP && question.type == DNSType.txt,
            answerCNAME: answerCNAME,
            answerDNAME: answerDNAME
        )
        let source: AuthoritativeDNSServerAddress
        if rewriteSource, let other = ipv4ForTest("192.0.2.99") {
            source = other
        } else {
            source = server
        }
        return .datagram(built, source: source)
    }
}

struct StandInZone: Sendable {
    var zone: DNSName
    var nameServers: [DNSName]
    var glue: [DNSName: String]
    var referrals: [DNSName: (ns: [DNSName], glue: [DNSName: String])]
    var answers: [String: [DNSRR]]

    func response(
        id: UInt16,
        question: DNSQuestion,
        truncateTXT: Bool,
        answerCNAME: Bool,
        answerDNAME: Bool
    ) -> Data {
        if question.name == .root, question.type == DNSType.ns {
            return authoritativeNS(id: id, question: question, owner: .root, names: nameServers, glue: glue)
        }
        if let referral = matchingReferral(for: question.name) {
            return referralResponse(id: id, question: question, owner: referral.owner, ns: referral.ns, glue: referral.glue)
        }
        if question.name == zone, question.type == DNSType.ns {
            return authoritativeNS(id: id, question: question, owner: zone, names: nameServers, glue: glue)
        }
        let key = "\(question.name.presentation)|\(question.type)"
        var answerRecords = answers[key] ?? []
        if answerCNAME, question.type == DNSType.txt {
            answerRecords = [
                DNSRR(
                    name: question.name,
                    type: DNSType.cname,
                    klass: DNSType.internet,
                    ttl: 300,
                    rdata: DNSName.root.canonicalWire
                )
            ]
        }
        if answerDNAME, question.type == DNSType.txt {
            answerRecords = [
                DNSRR(
                    name: question.name,
                    type: DNSType.dname,
                    klass: DNSType.internet,
                    ttl: 300,
                    rdata: DNSName.root.canonicalWire
                )
            ]
        }
        return DNSMessage.response(
            id: id,
            rcode: answerRecords.isEmpty ? 0 : 0,
            question: question,
            answers: answerRecords,
            authoritative: true,
            truncated: truncateTXT
        )
    }

    private func matchingReferral(for name: DNSName) -> (owner: DNSName, ns: [DNSName], glue: [DNSName: String])? {
        for (owner, value) in referrals where name.isInZone(owner) && owner != zone {
            return (owner, value.ns, value.glue)
        }
        return nil
    }

    private func authoritativeNS(
        id: UInt16,
        question: DNSQuestion,
        owner: DNSName,
        names: [DNSName],
        glue: [DNSName: String]
    ) -> Data {
        let answers = names.map {
            DNSRR(name: owner, type: DNSType.ns, klass: DNSType.internet, ttl: 300, rdata: $0.canonicalWire)
        }
        return DNSMessage.response(
            id: id,
            rcode: 0,
            question: question,
            answers: answers,
            additional: glueRecords(glue),
            authoritative: true
        )
    }

    private func referralResponse(
        id: UInt16,
        question: DNSQuestion,
        owner: DNSName,
        ns: [DNSName],
        glue: [DNSName: String]
    ) -> Data {
        let authority = ns.map {
            DNSRR(name: owner, type: DNSType.ns, klass: DNSType.internet, ttl: 300, rdata: $0.canonicalWire)
        }
        return DNSMessage.response(
            id: id,
            rcode: 0,
            question: question,
            answers: [],
            authority: authority,
            additional: glueRecords(glue),
            authoritative: false
        )
    }

    private func glueRecords(_ glue: [DNSName: String]) -> [DNSRR] {
        glue.compactMap { name, presentation in
            let parts = presentation.split(separator: ".").compactMap { UInt8($0) }
            guard parts.count == 4 else { return nil }
            return DNSRR(
                name: name,
                type: DNSType.a,
                klass: DNSType.internet,
                ttl: 300,
                rdata: Data(parts)
            )
        }
    }
}

private func ipv4ForTest(_ presentation: String) -> AuthoritativeDNSServerAddress? {
    let parts = presentation.split(separator: ".").compactMap { UInt8($0) }
    guard parts.count == 4 else { return nil }
    return AuthoritativeDNSServerAddress(
        family: .v4,
        presentation: presentation,
        raw: Data(parts)
    )
}
