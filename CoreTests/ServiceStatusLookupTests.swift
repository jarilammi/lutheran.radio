//
//  ServiceStatusLookupTests.swift
//  CoreTests
//
//  Created by Jari Lammi on 26.12.2026.
//
//  Informational lookup with injected system outcomes and DNSSEC fixtures.
//  Unsigned, bogus, NXDOMAIN, and timeout return nil. The 10-minute limit holds.
//  Recovery keeps the last finished result so a later failure inside that window
//  can reuse it without a second query. No live DNS.
//
//  - SeeAlso: ``ServiceStatusLookup``, ``DNSSECFixtureBuilder/serviceStatusTXT(txt:corruptTXT:omitTXTRecords:omitSignature:nxdomain:)``
//

import Foundation
import Testing
@testable import Core

@Suite("Service status lookup")
struct ServiceStatusLookupTests {
    private let fixtureNow = DNSSECFixtureBuilder.now
    private let validClosed = "v=1 state=closed"

    @Test func secureSystemAnswerParsesWithoutDoH() async {
        let lookup = ServiceStatusLookup()
        await lookup._test_setCurrentDate { self.fixtureNow }
        await lookup._test_setSystemTXT { _ in
            .secure(records: [[self.validClosed]])
        }
        let status = await lookup.lookupIfNeeded()
        #expect(status == .closed)
        #expect(await lookup.cachedResult() == .closed)
    }

    @Test func unsignedBogusNXDOMAINAndTimeoutReturnNil() async throws {
        let lookup = ServiceStatusLookup()
        await lookup._test_setCurrentDate { self.fixtureNow }

        await lookup._test_reset()
        await lookup._test_setCurrentDate { self.fixtureNow }
        await lookup._test_setSystemTXT { _ in .failed }
        #expect(await lookup.lookupIfNeeded() == nil)

        let unsigned = try DNSSECFixtureBuilder.serviceStatusTXT(txt: validClosed, omitSignature: true)
        await lookup._test_reset()
        await lookup._test_setCurrentDate { self.fixtureNow }
        await lookup._test_setSystemTXT { _ in .noCallback }
        await lookup._test_setWireFetchers([unsigned.fetcher], anchors: unsigned.anchors)
        #expect(await lookup._test_lookupWithSystem(.noCallback, now: fixtureNow) == nil)

        let bogus = try DNSSECFixtureBuilder.serviceStatusTXT(txt: validClosed, corruptTXT: true)
        await lookup._test_reset()
        await lookup._test_setWireFetchers([bogus.fetcher], anchors: bogus.anchors)
        #expect(await lookup._test_lookupWithSystem(.noCallback, now: fixtureNow) == nil)

        let nxdomain = try DNSSECFixtureBuilder.serviceStatusTXT(txt: validClosed, nxdomain: true)
        await lookup._test_reset()
        await lookup._test_setWireFetchers([nxdomain.fetcher], anchors: nxdomain.anchors)
        #expect(await lookup._test_lookupWithSystem(.noCallback, now: fixtureNow) == nil)

        await lookup._test_reset()
        await lookup._test_setCurrentDate { self.fixtureNow }
        await lookup._test_setSystemTXT { _ in .failed }
        #expect(await lookup._test_lookupWithSystem(.failed, now: fixtureNow) == nil)
    }

    @Test func verifiedFixtureRecordParsesAfterZeroCallback() async throws {
        let built = try DNSSECFixtureBuilder.serviceStatusTXT(txt: validClosed)
        let lookup = ServiceStatusLookup()
        await lookup._test_setWireFetchers([built.fetcher], anchors: built.anchors)
        let status = await lookup._test_lookupWithSystem(.noCallback, now: fixtureNow)
        #expect(status == .closed)
    }

    @Test func rateLimitHoldsAndDropKeepsResultForReuseWithoutASecondQuery() async {
        let lookup = ServiceStatusLookup()
        let clock = MutexClock(now: fixtureNow)
        await lookup._test_setCurrentDate { clock.now }
        await lookup._test_setSystemTXT { _ in
            .secure(records: [["v=1 state=closed"]])
        }
        #expect(await lookup.lookupIfNeeded() == .closed)
        #expect(await lookup.testLookupStartCount == 1)

        clock.now = fixtureNow.addingTimeInterval(9 * 60)
        #expect(await lookup.lookupIfNeeded() == .closed)
        #expect(await lookup.testLookupStartCount == 1)

        await lookup.dropCachedResult()
        #expect(await lookup.cachedResult() == .closed)
        #expect(await lookup.lookupIfNeeded() == .closed)
        #expect(await lookup.testLookupStartCount == 1)

        clock.now = fixtureNow.addingTimeInterval(10 * 60 + 1)
        #expect(await lookup.lookupIfNeeded() == .closed)
        #expect(await lookup.testLookupStartCount == 2)
    }

    @Test func invalidRecordStoresNil() async {
        let lookup = ServiceStatusLookup()
        let status = await lookup._test_lookupWithSystem(
            .secure(records: [["v=1 state=closed extra=1"]]),
            now: fixtureNow
        )
        #expect(status == nil)
    }
}

/// Test clock. Lookup date reads stay on the actor; this box is only the source.
private final class MutexClock: @unchecked Sendable {
    var now: Date
    init(now: Date) { self.now = now }
}
