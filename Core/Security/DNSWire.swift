//
//  DNSWire.swift
//  Core
//
//  Created by Jari Lammi on 30.10.2026.
//
//  Minimal DNS wire codec for local DNSSEC verification (RFC 1035 / RFC 8484).
//
//  This file parses and builds DNS messages. It does not decide trust. Signature
//  checks, the root trust anchor, and the ordered TXT host walk live in
//  ``DNSSECWalk`` and ``SecurityModelValidator``. No port-53 socket is opened
//  here. Callers feed bytes that arrived over pinned HTTPS, from the iterative
//  fetcher, or from a test fixture.
//
//  ``DNSMessage/parse(_:)`` keeps the authority and additional sections. Referrals,
//  NS sets, and glue live there. ``DNSSECWalk`` still reads the answer section
//  only. A referral with an empty answer section is not a final answer.
//
//  Name compression is accepted on read and never emitted. A pointer loop is a
//  parse failure. The AD bit is not read. Message size, name length, pointer
//  hops, rdata length, and per-section record counts stay capped.
//
//  - SeeAlso: ``DNSSECWalk``, ``DNSMessage``, ``<doc:Security-Invariants>`` Invariant 1
//

import Foundation

enum DNSType {
    static let a: UInt16 = 1
    static let ns: UInt16 = 2
    static let cname: UInt16 = 5
    static let txt: UInt16 = 16
    static let aaaa: UInt16 = 28
    static let dname: UInt16 = 39
    static let opt: UInt16 = 41
    static let ds: UInt16 = 43
    static let rrsig: UInt16 = 46
    static let dnskey: UInt16 = 48
    static let internet: UInt16 = 1
}

/// Caps applied while parsing one DNS message.
///
/// These bounds keep a hostile or truncated datagram from driving unbounded
/// work. ``additionalRecords`` is large enough for a root priming answer: 13
/// NS names plus A and AAAA glue, and the OPT record, which already exceeds
/// the previous additional cap of 16. A count above a cap is a parse failure.
///
/// - SeeAlso: ``DNSMessage/parse(_:)``, ``<doc:Security-Invariants>`` Invariant 1
enum DNSMessageParseLimit {
    static let messageBytes = 65_535
    static let questions = 8
    static let answers = 64
    static let authorityRecords = 64
    static let additionalRecords = 64
    static let rdataBytes = 4096
}

/// Uncompressed DNS name. Labels are stored lowercase so comparison is canonical.
struct DNSName: Equatable, Hashable, Sendable {
    var labels: [Data]

    static let root = DNSName(labels: [])

    var isRoot: Bool { labels.isEmpty }

    var labelCount: Int { labels.count }

    /// Parent zone name. The root has no parent.
    func parent() -> DNSName? {
        guard !labels.isEmpty else { return nil }
        return DNSName(labels: Array(labels.dropFirst()))
    }

    /// `true` when this name is the zone apex or a name below it.
    func isInZone(_ zone: DNSName) -> Bool {
        if zone.isRoot { return true }
        guard labels.count >= zone.labels.count else { return false }
        return Array(labels.suffix(zone.labels.count)) == zone.labels
    }

    /// `true` when `zone` is this name or an ancestor of it.
    func isEqualOrBelow(_ zone: DNSName) -> Bool {
        isInZone(zone)
    }

    /// One label closer to `qname` than this zone, or `qname` when it is the
    /// next name. Used for QNAME minimisation on referral steps.
    ///
    /// Returns `nil` when `qname` is not in this zone.
    func minimisedName(toward qname: DNSName) -> DNSName? {
        guard qname.isInZone(self) else { return nil }
        if qname == self { return qname }
        let extra = qname.labels.count - labels.count
        guard extra >= 1 else { return nil }
        return DNSName(labels: Array(qname.labels.suffix(labels.count + 1)))
    }

    /// Presentation form without a trailing dot. The root is `"."`.
    var presentation: String {
        if labels.isEmpty { return "." }
        return labels.compactMap { String(bytes: $0, encoding: .utf8) }.joined(separator: ".")
    }

    /// Canonical uncompressed wire form (RFC 4034 §6.2).
    var canonicalWire: Data {
        var data = Data()
        for label in labels {
            data.append(UInt8(label.count))
            data.append(label)
        }
        data.append(0)
        return data
    }

    init(labels: [Data]) {
        self.labels = labels.map { Data($0.map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 }) }
    }

    /// Parses a presentation name such as `siikkari.net`. Rejects empty labels.
    init?(presentation: String) {
        let trimmed = presentation.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if trimmed.isEmpty {
            self = .root
            return
        }
        var labels: [Data] = []
        for part in trimmed.split(separator: ".") {
            let bytes = Data(part.lowercased().utf8)
            guard !bytes.isEmpty, bytes.count <= 63 else { return nil }
            labels.append(bytes)
        }
        guard !labels.isEmpty, labels.count <= 128 else { return nil }
        self.labels = labels
    }

    /// Reads a possibly compressed name. Advances `offset` over the on-wire name
    /// (two bytes when the name is a pointer), not over the compression target.
    static func parse(message: Data, offset: inout Int) -> DNSName? {
        let start = offset
        var labels: [Data] = []
        var cursor = offset
        var jumped = false
        var hops = 0
        while cursor < message.count {
            if hops > 128 { return nil }
            let length = Int(message[cursor])
            if length & 0xC0 == 0xC0 {
                guard cursor + 1 < message.count else { return nil }
                let pointer = ((length & 0x3F) << 8) | Int(message[cursor + 1])
                guard pointer < message.count, pointer != cursor else { return nil }
                if !jumped {
                    offset = cursor + 2
                    jumped = true
                }
                cursor = pointer
                hops += 1
                continue
            }
            if length & 0xC0 != 0 { return nil }
            if length == 0 {
                if !jumped { offset = cursor + 1 }
                guard offset > start || message[start] == 0 else { return nil }
                return DNSName(labels: labels)
            }
            let valueStart = cursor + 1
            let valueEnd = valueStart + length
            guard valueEnd <= message.count else { return nil }
            labels.append(message.subdata(in: valueStart..<valueEnd))
            cursor = valueEnd
            if !jumped { offset = cursor }
            if labels.count > 128 { return nil }
        }
        return nil
    }
}

struct DNSQuestion: Equatable, Sendable {
    var name: DNSName
    var type: UInt16
    var klass: UInt16
}

struct DNSRR: Equatable, Sendable {
    var name: DNSName
    var type: UInt16
    var klass: UInt16
    var ttl: UInt32
    var rdata: Data
    /// Offset of `rdata` inside ``DNSMessage/raw``. Zero when the record was not parsed from a message.
    var rdataOffset: Int = 0

    /// Uncompressed name in NS, CNAME, or DNAME rdata.
    ///
    /// Compression pointers are followed inside ``DNSMessage/raw``. Fixture
    /// records that were never parsed fall back to the uncompressed rdata bytes.
    func targetName(in message: DNSMessage) -> DNSName? {
        if !message.raw.isEmpty {
            var offset = rdataOffset
            return DNSName.parse(message: message.raw, offset: &offset)
        }
        var offset = 0
        return DNSName.parse(message: rdata, offset: &offset)
    }
}

/// Parsed DNS message.
///
/// ``answers`` is the section ``DNSSECWalk`` consumes. ``authority`` and
/// ``additional`` are kept so ``AuthoritativeDNSFetcher`` can follow referrals,
/// NS sets, and glue. Keeping those records does not make a referral a final
/// answer, and it does not change DoH acceptance.
///
/// A response is the answer to a query only when ``matchesQuestion(of:)`` is
/// true: both messages carry exactly one question, and the name, type, and
/// class agree. DNS names compare without regard to case.
///
/// - SeeAlso: ``DNSMessage/parse(_:)``, ``DNSMessage/matchesQuestion(of:)``,
///   ``DNSSECWalk``, ``<doc:Security-Invariants>`` Invariant 1
struct DNSMessage: Equatable, Sendable {
    var id: UInt16
    var isResponse: Bool
    var truncated: Bool
    /// Authoritative Answer bit. A referral is not authoritative for the QNAME.
    var authoritative: Bool = false
    var rcode: Int
    var questions: [DNSQuestion]
    var answers: [DNSRR]
    /// Authority section. Referrals and NS sets live here.
    var authority: [DNSRR] = []
    /// Additional section. Glue addresses and OPT live here.
    var additional: [DNSRR] = []
    /// Original bytes. RRSIG signer names may use compression pointers into this buffer.
    var raw: Data = Data()

    /// Whether this message echoes exactly the query's single question.
    ///
    /// Both messages must carry one question. The name, type, and class must
    /// match. A missing question, an extra question, or a different name, type,
    /// or class is not a match. ``DNSName`` equality is case-insensitive.
    ///
    /// - Parameter query: The query this message claims to answer.
    /// - Returns: `true` when the questions match.
    /// - SeeAlso: ``DNSSECWalk``, ``PinnedDoHFetcher``,
    ///   ``<doc:Security-Invariants>`` Invariant 1
    func matchesQuestion(of query: DNSMessage) -> Bool {
        guard query.questions.count == 1, questions.count == 1 else { return false }
        return questions[0] == query.questions[0]
    }

    /// Builds a recursive, checking-disabled query with EDNS DO set.
    ///
    /// CD is set so a resolver returns the RRset and its RRSIG even when that
    /// resolver did not validate. The AD bit on the response is ignored.
    static func query(id: UInt16, name: DNSName, type: UInt16) -> Data {
        var data = Data()
        data.appendU16(id)
        // RD + CD. QR is clear. AD is not set.
        data.appendU16(0x0110)
        data.appendU16(1)
        data.appendU16(0)
        data.appendU16(0)
        data.appendU16(1)
        data.append(name.canonicalWire)
        data.appendU16(type)
        data.appendU16(DNSType.internet)
        // OPT: payload 1232, DO bit in the extended flags.
        data.append(0)
        data.appendU16(DNSType.opt)
        data.appendU16(1232)
        data.appendU32(0x0000_8000)
        data.appendU16(0)
        return data
    }

    /// Builds an iterative query: RD clear, CD set, EDNS0 payload 1232, DO set.
    ///
    /// Authoritative servers are asked without recursion. The DO bit requests
    /// DNSSEC records. Trust still comes only from local verification of those
    /// records, not from the transport.
    ///
    /// - SeeAlso: ``DNSMessage/query(id:name:type:)``, ``AuthoritativeDNSFetcher``,
    ///   ``<doc:Security-Invariants>`` Invariant 1
    static func iterativeQuery(id: UInt16, name: DNSName, type: UInt16) -> Data {
        var data = Data()
        data.appendU16(id)
        // CD only. RD stays clear so this is not a recursive query.
        data.appendU16(0x0010)
        data.appendU16(1)
        data.appendU16(0)
        data.appendU16(0)
        data.appendU16(1)
        data.append(name.canonicalWire)
        data.appendU16(type)
        data.appendU16(DNSType.internet)
        data.append(0)
        data.appendU16(DNSType.opt)
        data.appendU16(1232)
        data.appendU32(0x0000_8000)
        data.appendU16(0)
        return data
    }

    /// Uncompressed response used by fixtures. Production bytes come from DoH
    /// or from an authoritative server.
    ///
    /// Authority and additional default to empty so existing answer-only
    /// fixtures stay unchanged. `authoritative` defaults to false so existing
    /// fixture flags stay `0x8180`.
    static func response(
        id: UInt16,
        rcode: Int,
        question: DNSQuestion,
        answers: [DNSRR],
        authority: [DNSRR] = [],
        additional: [DNSRR] = [],
        authoritative: Bool = false,
        truncated: Bool = false
    ) -> Data {
        var data = Data()
        data.appendU16(id)
        var flags: UInt16 = 0x8180 // QR, RD, RA
        if authoritative { flags |= 0x0400 }
        if truncated { flags |= 0x0200 }
        flags |= UInt16(rcode & 0xF)
        data.appendU16(flags)
        data.appendU16(1)
        data.appendU16(UInt16(answers.count))
        data.appendU16(UInt16(authority.count))
        data.appendU16(UInt16(additional.count))
        data.append(question.name.canonicalWire)
        data.appendU16(question.type)
        data.appendU16(question.klass)
        for rr in answers {
            appendRecord(rr, to: &data)
        }
        for rr in authority {
            appendRecord(rr, to: &data)
        }
        for rr in additional {
            appendRecord(rr, to: &data)
        }
        return data
    }

    /// Parses one DNS message, including authority and additional records.
    ///
    /// - Parameter data: Wire bytes. Callers feed pinned HTTPS, an iterative
    ///   authoritative answer, or a fixture.
    /// - Returns: The parsed message, or `nil` when a cap or a name fails.
    /// - Note: Caps are ``DNSMessageParseLimit``. A root priming answer can
    ///   carry 13 NS names plus A and AAAA glue, which exceeds the previous
    ///   additional cap of 16. ``DNSSECWalk`` still reads ``answers`` only.
    /// - SeeAlso: ``DNSMessageParseLimit``, ``DNSSECWalk``,
    ///   ``<doc:Security-Invariants>`` Invariant 1
    static func parse(_ data: Data) -> DNSMessage? {
        guard data.count >= 12, data.count <= DNSMessageParseLimit.messageBytes else { return nil }
        let id = data.readU16(0)
        let flags = data.readU16(2)
        let questionCount = Int(data.readU16(4))
        let answerCount = Int(data.readU16(6))
        let authorityCount = Int(data.readU16(8))
        let additionalCount = Int(data.readU16(10))
        guard questionCount <= DNSMessageParseLimit.questions,
              answerCount <= DNSMessageParseLimit.answers,
              authorityCount <= DNSMessageParseLimit.authorityRecords,
              additionalCount <= DNSMessageParseLimit.additionalRecords else { return nil }
        var offset = 12
        var questions: [DNSQuestion] = []
        for _ in 0..<questionCount {
            guard let name = DNSName.parse(message: data, offset: &offset),
                  let type = data.readU16(&offset),
                  let klass = data.readU16(&offset) else { return nil }
            questions.append(DNSQuestion(name: name, type: type, klass: klass))
        }
        func readRRs(_ count: Int) -> [DNSRR]? {
            var records: [DNSRR] = []
            for _ in 0..<count {
                guard let name = DNSName.parse(message: data, offset: &offset),
                      let type = data.readU16(&offset),
                      let klass = data.readU16(&offset),
                      let ttl = data.readU32(&offset),
                      let rdlen = data.readU16(&offset) else { return nil }
                let length = Int(rdlen)
                guard length <= DNSMessageParseLimit.rdataBytes, offset + length <= data.count else { return nil }
                let rdataOffset = offset
                let rdata = data.subdata(in: offset..<(offset + length))
                offset += length
                records.append(DNSRR(
                    name: name,
                    type: type,
                    klass: klass,
                    ttl: ttl,
                    rdata: rdata,
                    rdataOffset: rdataOffset
                ))
            }
            return records
        }
        guard let answers = readRRs(answerCount),
              let authority = readRRs(authorityCount),
              let additional = readRRs(additionalCount) else { return nil }
        return DNSMessage(
            id: id,
            isResponse: (flags & 0x8000) != 0,
            truncated: (flags & 0x0200) != 0,
            authoritative: (flags & 0x0400) != 0,
            rcode: Int(flags & 0x000F),
            questions: questions,
            answers: answers,
            authority: authority,
            additional: additional,
            raw: data
        )
    }

    private static func appendRecord(_ rr: DNSRR, to data: inout Data) {
        data.append(rr.name.canonicalWire)
        data.appendU16(rr.type)
        data.appendU16(rr.klass)
        data.appendU32(rr.ttl)
        data.appendU16(UInt16(rr.rdata.count))
        data.append(rr.rdata)
    }
}

extension Data {
    mutating func appendU16(_ value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(value & 0xFF))
    }

    mutating func appendU32(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    fileprivate func readU16(_ offset: Int) -> UInt16 {
        UInt16(self[offset]) << 8 | UInt16(self[offset + 1])
    }

    fileprivate func readU16(_ offset: inout Int) -> UInt16? {
        guard offset + 2 <= count else { return nil }
        let value = readU16(offset)
        offset += 2
        return value
    }

    fileprivate func readU32(_ offset: inout Int) -> UInt32? {
        guard offset + 4 <= count else { return nil }
        let value = UInt32(self[offset]) << 24
            | UInt32(self[offset + 1]) << 16
            | UInt32(self[offset + 2]) << 8
            | UInt32(self[offset + 3])
        offset += 4
        return value
    }
}
