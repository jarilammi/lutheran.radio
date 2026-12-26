//
//  ServiceStatusRecordTests.swift
//  CoreTests
//
//  Created by Jari Lammi on 26.12.2026.
//
//  Parser table for the informational service-status TXT. Unexpected input is
//  nil. Fixtures only. No live DNS.
//
//  - SeeAlso: ``ServiceStatusRecordParser``, ``ServiceStatusLookup``
//

import Foundation
import Testing
@testable import Core

@Suite("Service status record parser")
struct ServiceStatusRecordTests {
    /// 2026-12-26 12:00:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_798_286_400)

    @Test func validSecurityOutageAndClosed() {
        #expect(ServiceStatusRecordParser.parse("v=1 state=security until=2026-12-26", now: now) == .security)
        #expect(ServiceStatusRecordParser.parse("v=1 state=outage until=2027-01-26", now: now) == .outage)
        #expect(ServiceStatusRecordParser.parse("v=1 state=closed", now: now) == .closed)
        #expect(
            ServiceStatusRecordParser.parse(records: [["v=1 state=closed"]], now: now) == .closed
        )
    }

    @Test func rejectsWhitespaceCaseDuplicatesAndUnknownKeys() {
        #expect(ServiceStatusRecordParser.parse(" v=1 state=closed", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("v=1 state=closed ", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("v=1  state=closed", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("v=1\tstate=closed", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("V=1 state=closed", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("v=1 state=Closed", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("v=1 state=closed state=outage", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("v=1 v=1 state=closed", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("v=1 state=closed extra=1", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("v=2 state=closed", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("v=1 state=maintenance", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("state=closed v=1", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("v=1 until=2026-12-26 state=security", now: now) == nil)
    }

    @Test func untilRules() {
        #expect(ServiceStatusRecordParser.parse("v=1 state=security", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("v=1 state=outage", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("v=1 state=closed until=2026-12-26", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("v=1 state=security until=2026-12-25", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("v=1 state=outage until=2027-01-27", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("v=1 state=security until=2026-12-26", now: now) == .security)
        #expect(ServiceStatusRecordParser.parse("v=1 state=outage until=2027-01-26", now: now) == .outage)
        #expect(ServiceStatusRecordParser.parse("v=1 state=security until=2026-13-01", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("v=1 state=security until=26-12-2026", now: now) == nil)
    }

    @Test func rejectsOversizedNonASCIIAndMultipleStrings() {
        let oversized = "v=1 state=closed " + String(repeating: "x", count: 300)
        #expect(oversized.utf8.count >= 300)
        #expect(ServiceStatusRecordParser.parse(oversized, now: now) == nil)
        #expect(ServiceStatusRecordParser.parse("v=1 state=closed café", now: now) == nil)
        #expect(ServiceStatusRecordParser.parse(records: [["v=1 state=closed", "v=1 state=outage"]], now: now) == nil)
        #expect(ServiceStatusRecordParser.parse(records: [["v=1 state=closed"], ["v=1 state=closed"]], now: now) == nil)
        #expect(ServiceStatusRecordParser.parse(records: [], now: now) == nil)
    }

    @Test func characterStringsRejectMalformedRdata() {
        #expect(ServiceStatusRecordParser.characterStrings(fromTXTRdata: Data()) == [])
        // Length 4 with only two payload bytes is truncated rdata.
        let truncated = Data([4, 0x76, 0x3d])
        #expect(ServiceStatusRecordParser.characterStrings(fromTXTRdata: truncated) == nil)
    }
}
