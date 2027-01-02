//
//  DNSWireTests.swift
//  CoreTests
//
//  Created by Jari Lammi on 2.1.2027.
//
//  Fixture DNS messages only. No sockets, no DoH, no live DNS.
//  A parsed response keeps authority and additional records so a later
//  iterative reader can see referrals, NS sets, and glue. The previous
//  additional-record cap of 16 dropped a root priming answer that carries
//  13 NS names plus A and AAAA glue. A referral with an empty answer
//  section is not a final answer: ``DNSSECWalk`` still reads ``answers``.
//
//  - SeeAlso: ``DNSMessage/parse(_:)``, ``DNSMessageParseLimit``,
//    ``DNSSECWalk``, ``<doc:Security-Invariants>`` Invariant 1
//

import Foundation
import Testing
@testable import Core

@Suite("DNS wire parser keeps referral records")
struct DNSWireTests {

    /// Lasting property: parse retains the authority and additional sections.
    /// Dropping those records would hide referrals, NS sets, and glue from a
    /// later iterative reader. The answer section stays separate.
    @Test("A parsed response retains authority and additional records")
    func parsedResponseRetainsAuthorityAndAdditionalRecords() throws {
        let owner = try #require(DNSName(presentation: "example.test"))
        let nsName = try #require(DNSName(presentation: "ns.example.test"))
        let question = DNSQuestion(name: owner, type: DNSType.a, klass: DNSType.internet)
        let answer = DNSRR(
            name: owner,
            type: DNSType.a,
            klass: DNSType.internet,
            ttl: 300,
            rdata: Data([192, 0, 2, 1])
        )
        let authority = DNSRR(
            name: owner,
            type: DNSType.ns,
            klass: DNSType.internet,
            ttl: 300,
            rdata: nsName.canonicalWire
        )
        let glue = DNSRR(
            name: nsName,
            type: DNSType.a,
            klass: DNSType.internet,
            ttl: 300,
            rdata: Data([192, 0, 2, 53])
        )
        let wire = DNSMessage.response(
            id: 7,
            rcode: 0,
            question: question,
            answers: [answer],
            authority: [authority],
            additional: [glue]
        )
        let parsed = try #require(DNSMessage.parse(wire))
        let parsedAnswer = try #require(parsed.answers.first)
        let parsedAuthority = try #require(parsed.authority.first)
        let parsedAdditional = try #require(parsed.additional.first)
        #expect(parsed.answers.count == 1)
        #expect(parsedAnswer.type == DNSType.a)
        #expect(parsedAnswer.rdata == Data([192, 0, 2, 1]))
        #expect(parsed.authority.count == 1)
        #expect(parsedAuthority.type == DNSType.ns)
        #expect(parsedAuthority.rdata == nsName.canonicalWire)
        #expect(parsed.additional.count == 1)
        #expect(parsedAdditional.name == nsName)
        #expect(parsedAdditional.rdata == Data([192, 0, 2, 53]))
    }

    /// Lasting property: a referral is not a final answer. Empty answers with
    /// NS and glue in the later sections still parse, and ``answers`` stays empty
    /// so ``DNSSECWalk`` does not treat the referral as an RRset.
    @Test("A referral keeps NS and glue and leaves the answer section empty")
    func referralKeepsNameServersAndGlueWithoutBecomingAnAnswer() throws {
        let qname = try #require(DNSName(presentation: "securitymodels.example.test"))
        let zone = try #require(DNSName(presentation: "example.test"))
        let nsName = try #require(DNSName(presentation: "ns.example.test"))
        let question = DNSQuestion(name: qname, type: DNSType.txt, klass: DNSType.internet)
        let authority = DNSRR(
            name: zone,
            type: DNSType.ns,
            klass: DNSType.internet,
            ttl: 300,
            rdata: nsName.canonicalWire
        )
        let glue = DNSRR(
            name: nsName,
            type: DNSType.aaaa,
            klass: DNSType.internet,
            ttl: 300,
            rdata: Data(repeating: 0x20, count: 16)
        )
        let wire = DNSMessage.response(
            id: 9,
            rcode: 0,
            question: question,
            answers: [],
            authority: [authority],
            additional: [glue]
        )
        let parsed = try #require(DNSMessage.parse(wire))
        let parsedAuthority = try #require(parsed.authority.first)
        let parsedAdditional = try #require(parsed.additional.first)
        #expect(parsed.answers.isEmpty)
        #expect(parsed.authority.count == 1)
        #expect(parsedAuthority.type == DNSType.ns)
        #expect(parsed.additional.count == 1)
        #expect(parsedAdditional.type == DNSType.aaaa)
    }

    /// Lasting property: the old additional cap of 16 no longer drops a
    /// priming-sized answer. Thirteen NS names plus A and AAAA glue, plus OPT,
    /// is 27 additional records.
    @Test("A priming-sized additional section is accepted")
    func primingSizedAdditionalSectionIsAccepted() throws {
        let wire = try primingResponse()
        let parsed = try #require(DNSMessage.parse(wire))
        #expect(parsed.answers.isEmpty)
        #expect(parsed.authority.count == 13)
        #expect(parsed.authority.allSatisfy { $0.type == DNSType.ns })
        #expect(parsed.additional.count == 27)
        #expect(parsed.additional.filter { $0.type == DNSType.a }.count == 13)
        #expect(parsed.additional.filter { $0.type == DNSType.aaaa }.count == 13)
        #expect(parsed.additional.contains { $0.type == DNSType.opt })
        #expect(parsed.additional.count > 16)
    }

    /// Lasting property: the additional-record cap still rejects a section
    /// above ``DNSMessageParseLimit/additionalRecords``.
    @Test("An additional section above the cap is a parse failure")
    func additionalSectionAboveCapIsRejected() throws {
        let owner = DNSName.root
        let question = DNSQuestion(name: owner, type: DNSType.ns, klass: DNSType.internet)
        var additional: [DNSRR] = []
        for index in 0...DNSMessageParseLimit.additionalRecords {
            additional.append(DNSRR(
                name: owner,
                type: DNSType.a,
                klass: DNSType.internet,
                ttl: 300,
                rdata: Data([192, 0, 2, UInt8(index % 256)])
            ))
        }
        #expect(additional.count == DNSMessageParseLimit.additionalRecords + 1)
        let wire = DNSMessage.response(
            id: 3,
            rcode: 0,
            question: question,
            answers: [],
            additional: additional
        )
        #expect(DNSMessage.parse(wire) == nil)
    }

    /// Builds a root priming fixture: `.` NS, 13 NS names, A and AAAA glue, OPT.
    /// Addresses are documentation prefixes, not compiled root hints.
    private func primingResponse() throws -> Data {
        let question = DNSQuestion(name: .root, type: DNSType.ns, klass: DNSType.internet)
        var authority: [DNSRR] = []
        var additional: [DNSRR] = []
        let letters = Array("abcdefghijklm")
        for (index, letter) in letters.enumerated() {
            let nsName = try #require(DNSName(presentation: "\(letter).example.test"))
            authority.append(DNSRR(
                name: .root,
                type: DNSType.ns,
                klass: DNSType.internet,
                ttl: 300,
                rdata: nsName.canonicalWire
            ))
            additional.append(DNSRR(
                name: nsName,
                type: DNSType.a,
                klass: DNSType.internet,
                ttl: 300,
                rdata: Data([192, 0, 2, UInt8(index + 1)])
            ))
            var aaaa = Data(repeating: 0x20, count: 15)
            aaaa.append(UInt8(index + 1))
            additional.append(DNSRR(
                name: nsName,
                type: DNSType.aaaa,
                klass: DNSType.internet,
                ttl: 300,
                rdata: aaaa
            ))
        }
        additional.append(DNSRR(
            name: .root,
            type: DNSType.opt,
            klass: 1232,
            ttl: 0x0000_8000,
            rdata: Data()
        ))
        return DNSMessage.response(
            id: 1,
            rcode: 0,
            question: question,
            answers: [],
            authority: authority,
            additional: additional
        )
    }
}
