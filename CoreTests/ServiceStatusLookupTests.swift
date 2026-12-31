//
//  ServiceStatusLookupTests.swift
//  CoreTests
//
//  Created by Jari Lammi on 26.12.2026.
//
//  Informational lookup with injected system outcomes and DNSSEC fixtures.
//  Unsigned, bogus, NXDOMAIN, and timeout return nil. The 10-minute limit holds.
//  Recovery keeps the last finished result so a later failure inside that window
//  can reuse it without a second query, including when recovery arrives while
//  the first lookup is still in flight. A stored nil stays reusable for that
//  same window. A DNS-SD removal drops the matching buffered record before
//  Secure status can publish it. No live DNS.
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

    /// Protects: recovery during an in-flight lookup still stores the finished
    /// result. The next lookup inside ten minutes reuses it without a second
    /// query. The 10-minute window already started, so dropping the in-flight
    /// paint must not leave the cache empty.
    @Test func recoveryDuringInFlightLookupKeepsFinishedResultForReuse() async {
        let lookup = ServiceStatusLookup()
        await lookup._test_setCurrentDate { self.fixtureNow }
        let gate = ProbeGate()
        await lookup._test_setSystemTXT { _ in
            await gate.markStarted()
            return await gate.waitForRelease()
        }

        async let first = lookup.lookupIfNeeded()
        await gate.waitUntilStarted()
        await lookup.dropCachedResult()
        await gate.release(.secure(records: [[self.validClosed]]))

        #expect(await first == .closed)
        #expect(await lookup.cachedResult() == .closed)
        #expect(await lookup.testLookupStartCount == 1)
        #expect(await lookup.lookupIfNeeded() == .closed)
        #expect(await lookup.testLookupStartCount == 1)
    }

    /// Protects: a failed or unexpected in-flight lookup that finishes after
    /// recovery still stores nil. That nil stays reusable for the same
    /// 10-minute window. There is no retry loop.
    @Test func recoveryDuringInFlightFailedLookupKeepsNilForReuseWithoutRetry() async {
        let lookup = ServiceStatusLookup()
        await lookup._test_setCurrentDate { self.fixtureNow }
        let gate = ProbeGate()
        await lookup._test_setSystemTXT { _ in
            await gate.markStarted()
            return await gate.waitForRelease()
        }

        async let first = lookup.lookupIfNeeded()
        await gate.waitUntilStarted()
        await lookup.dropCachedResult()
        await gate.release(.failed)

        #expect(await first == nil)
        #expect(await lookup.cachedResult() == nil)
        #expect(await lookup.testLookupStartCount == 1)
        #expect(await lookup.lookupIfNeeded() == nil)
        #expect(await lookup.testLookupStartCount == 1)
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

// MARK: - DNS-SD removal (prepared callbacks, no live DNS)

@Suite("Service status DNS-SD removal")
struct ServiceStatusDNSRemovalTests {
    private let fixtureNow = DNSSECFixtureBuilder.now
    private let validClosed = ["v=1 state=closed"]
    /// Seven UTC days after ``DNSSECFixtureBuilder/now`` (2025-06-15), inside the 31-day window.
    private let validOutage = ["v=1 state=outage until=2025-06-22"]

    /// Protects: a removal drops the matching buffered record. A later Secure
    /// status with no replacement publishes an empty set, and the parser
    /// returns nil so a withdrawn record cannot show a line.
    @Test func removalThenSecureStatusHoldsNoRecords() {
        let trace = ServiceStatusLookup._test_driveDNSSECCallbacks([
            .record(validClosed, moreComing: false),
            .removal(validClosed),
            .secureStatus(moreComing: false)
        ])
        #expect(trace.steps == [
            .waiting,
            .waiting,
            .secure(records: [])
        ])
        #expect(trace.completionCount == 1)
        guard case .secure(let records) = trace.steps.last else {
            Issue.record("Secure status must finish with a record set")
            return
        }
        #expect(ServiceStatusRecordParser.parse(records: records, now: fixtureNow) == nil)
    }

    /// Protects: a removal followed by a new record ends with only the new
    /// record. The withdrawn closed record must not remain in the Secure set.
    @Test func removalThenReplacementKeepsOnlyTheNewRecord() {
        let trace = ServiceStatusLookup._test_driveDNSSECCallbacks([
            .record(validClosed, moreComing: false),
            .removal(validClosed),
            .record(validOutage, moreComing: false),
            .secureStatus(moreComing: false)
        ])
        #expect(trace.steps == [
            .waiting,
            .waiting,
            .waiting,
            .secure(records: [validOutage])
        ])
        #expect(trace.completionCount == 1)
        guard case .secure(let records) = trace.steps.last else {
            Issue.record("Secure status must finish with a record set")
            return
        }
        #expect(ServiceStatusRecordParser.parse(records: records, now: fixtureNow) == .outage)
    }

    /// Protects: with no removal, Secure status still returns the added record.
    @Test func addThenSecureStatusReturnsTheRecord() {
        let trace = ServiceStatusLookup._test_driveDNSSECCallbacks([
            .record(validClosed, moreComing: false),
            .secureStatus(moreComing: false)
        ])
        #expect(trace.steps == [
            .waiting,
            .secure(records: [validClosed])
        ])
        #expect(trace.completionCount == 1)
        guard case .secure(let records) = trace.steps.last else {
            Issue.record("Secure status must finish with a record set")
            return
        }
        #expect(ServiceStatusRecordParser.parse(records: records, now: fixtureNow) == .closed)
    }
}

/// Test clock. Lookup date reads stay on the actor; this box is only the source.
private final class MutexClock: @unchecked Sendable {
    var now: Date
    init(now: Date) { self.now = now }
}

/// Holds the injected system query until the test drops the in-flight lookup.
private actor ProbeGate {
    private var started = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<ServiceStatusSystemTXT, Never>?
    private var released: ServiceStatusSystemTXT?

    func markStarted() {
        started = true
        let waiters = startedWaiters
        startedWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { continuation in
            startedWaiters.append(continuation)
        }
    }

    func waitForRelease() async -> ServiceStatusSystemTXT {
        if let released { return released }
        return await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func release(_ value: ServiceStatusSystemTXT) {
        released = value
        releaseContinuation?.resume(returning: value)
        releaseContinuation = nil
    }
}
