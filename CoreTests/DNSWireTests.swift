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
//  A response matches a query only when both carry one question and the
//  name, type, and class agree. Name comparison ignores case.
//
//  - SeeAlso: ``DNSMessage/parse(_:)``, ``DNSMessage/matchesQuestion(of:)``,
//    ``DNSMessageParseLimit``, ``DNSSECWalk``, ``<doc:Security-Invariants>`` Invariant 1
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

@Suite("DNS answer matches its question")
struct DNSQuestionMatchTests {

    /// Lasting property: a response answers a query only when the single
    /// question name, type, and class match. Case in the name does not matter.
    @Test("A response matches the query question, including name case")
    func matchingQuestionIsAccepted() throws {
        let asked = try #require(DNSName(presentation: "SecurityModels.Example.TEST"))
        let echoed = try #require(DNSName(presentation: "securitymodels.example.test"))
        let query = try #require(DNSMessage.parse(DNSMessage.query(id: 11, name: asked, type: DNSType.txt)))
        let response = try #require(DNSMessage.parse(DNSMessage.response(
            id: 11,
            rcode: 0,
            question: DNSQuestion(name: echoed, type: DNSType.txt, klass: DNSType.internet),
            answers: []
        )))
        #expect(response.matchesQuestion(of: query))
    }

    /// Lasting property: a different QNAME is not an answer to the query.
    @Test("A response whose question name differs does not match")
    func differentQuestionNameDoesNotMatch() throws {
        let asked = try #require(DNSName(presentation: "securitymodels.example.test"))
        let other = try #require(DNSName(presentation: "other.example.test"))
        let query = try #require(DNSMessage.parse(DNSMessage.query(id: 4, name: asked, type: DNSType.txt)))
        let response = try #require(DNSMessage.parse(DNSMessage.response(
            id: 4,
            rcode: 0,
            question: DNSQuestion(name: other, type: DNSType.txt, klass: DNSType.internet),
            answers: []
        )))
        #expect(!response.matchesQuestion(of: query))
    }

    /// Lasting property: a different QTYPE is not an answer to the query.
    @Test("A response whose question type differs does not match")
    func differentQuestionTypeDoesNotMatch() throws {
        let asked = try #require(DNSName(presentation: "securitymodels.example.test"))
        let query = try #require(DNSMessage.parse(DNSMessage.query(id: 5, name: asked, type: DNSType.txt)))
        let response = try #require(DNSMessage.parse(DNSMessage.response(
            id: 5,
            rcode: 0,
            question: DNSQuestion(name: asked, type: DNSType.a, klass: DNSType.internet),
            answers: []
        )))
        #expect(!response.matchesQuestion(of: query))
    }

    /// Lasting property: a different QCLASS is not an answer to the query.
    @Test("A response whose question class differs does not match")
    func differentQuestionClassDoesNotMatch() throws {
        let asked = try #require(DNSName(presentation: "securitymodels.example.test"))
        let query = try #require(DNSMessage.parse(DNSMessage.query(id: 6, name: asked, type: DNSType.txt)))
        let response = try #require(DNSMessage.parse(DNSMessage.response(
            id: 6,
            rcode: 0,
            question: DNSQuestion(name: asked, type: DNSType.txt, klass: 3),
            answers: []
        )))
        #expect(!response.matchesQuestion(of: query))
    }

    /// Lasting property: a response with no question is not an answer.
    @Test("A response with no question does not match")
    func missingQuestionDoesNotMatch() throws {
        let asked = try #require(DNSName(presentation: "securitymodels.example.test"))
        let query = try #require(DNSMessage.parse(DNSMessage.query(id: 8, name: asked, type: DNSType.txt)))
        let response = try #require(DNSMessage.parse(questionlessResponse(id: 8)))
        #expect(response.questions.isEmpty)
        #expect(!response.matchesQuestion(of: query))
    }

    /// Lasting property: a response with two questions is not an answer to a
    /// one-question query.
    @Test("A response with two questions does not match")
    func extraQuestionDoesNotMatch() throws {
        let asked = try #require(DNSName(presentation: "securitymodels.example.test"))
        let other = try #require(DNSName(presentation: "other.example.test"))
        let query = try #require(DNSMessage.parse(DNSMessage.query(id: 2, name: asked, type: DNSType.txt)))
        let response = try #require(DNSMessage.parse(twoQuestionResponse(
            id: 2,
            first: DNSQuestion(name: asked, type: DNSType.txt, klass: DNSType.internet),
            second: DNSQuestion(name: other, type: DNSType.txt, klass: DNSType.internet)
        )))
        #expect(response.questions.count == 2)
        #expect(!response.matchesQuestion(of: query))
    }

    /// Header-only response: QR, RD, RA, QDCOUNT 0.
    private func questionlessResponse(id: UInt16) -> Data {
        var data = Data()
        data.appendU16(id)
        data.appendU16(0x8180)
        data.appendU16(0)
        data.appendU16(0)
        data.appendU16(0)
        data.appendU16(0)
        return data
    }

    /// Two-question response used only to prove an extra question is rejected.
    private func twoQuestionResponse(id: UInt16, first: DNSQuestion, second: DNSQuestion) -> Data {
        var data = Data()
        data.appendU16(id)
        data.appendU16(0x8180)
        data.appendU16(2)
        data.appendU16(0)
        data.appendU16(0)
        data.appendU16(0)
        for question in [first, second] {
            data.append(question.name.canonicalWire)
            data.appendU16(question.type)
            data.appendU16(question.klass)
        }
        return data
    }
}
