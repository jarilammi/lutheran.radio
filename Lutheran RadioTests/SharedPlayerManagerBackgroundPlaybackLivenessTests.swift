//
//  SharedPlayerManagerBackgroundPlaybackLivenessTests.swift
//  Lutheran RadioTests
//
//  Created by Jari Lammi on 1.1.2027.
//
//  Lasting contracts for the background-playback widget liveness refresh.
//  Stand-ins pin the heartbeat clock, the playing flag, and foreground /
//  background scene state. No ActivityKit, WidgetCenter, or network.
//
//  Isolation: ``prepareSharedPlayerManagerEventTestIsolation`` /
//  ``tearDownSharedPlayerManagerEventTestIsolation``.
//
//  - SeeAlso: ``SharedPlayerManager/reconcileBackgroundPlaybackWidgetLivenessRefresh()``,
//    ``SharedPlayerManager/performBackgroundPlaybackWidgetLivenessRefreshTick()``,
//    ``SharedPlayerManager/bumpWidgetLivenessTimestamp(policy:minInterval:)``,
//    ``SharedPlayerManager/isMainAppProcessRecentlyActive()``,
//    docs/Widget-Presentation-Dataflow.md,
//    CODING_AGENT.md (Test Execution Patience and Fast, Reliable Test Patterns).
//

import XCTest
@testable import Lutheran_Radio

/// Protects the home-widget interactive window during steady background playback.
///
/// The 60 s ``SharedPlayerManager/isMainAppProcessRecentlyActive()`` check stays.
/// The refresh writes only through ``SharedPlayerManager/bumpWidgetLivenessTimestamp(policy:minInterval:)``.
final class SharedPlayerManagerBackgroundPlaybackLivenessTests: XCTestCase {

    private let manager = SharedPlayerManager.shared
    private let suiteName = "group.radio.lutheran.shared"
    private let lastUpdateKey = "lastUpdateTime"
    private let t0: TimeInterval = 1_800_000_000

    override func setUp() async throws {
        try await super.setUp()
        await prepareSharedPlayerManagerEventTestIsolation(manager: manager)
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        // `t0` is instance state; keep the pin outside the MainActor closure so
        // the XCTestCase is not sent across isolation.
        SharedPlayerManager._test_setWidgetLivenessNow(t0)
    }

    override func tearDown() async throws {
        await tearDownSharedPlayerManagerEventTestIsolation(manager: manager)
        try await super.tearDown()
    }

    /// Background + playing: after the clock moves past 60 s with no other event,
    /// the refresh has stamped again and the process is still recently active.
    func testBackgroundPlaybackRefreshKeepsHeartbeatFreshPastSixtySeconds() async {
        await pinBackgroundPlaying()
        stampHeartbeatNow()
        XCTAssertEqual(lastUpdateTime(), t0)
        XCTAssertTrue(SharedPlayerManager.isMainAppProcessRecentlyActive())

        await manager.reconcileBackgroundPlaybackWidgetLivenessRefresh()
        let refreshRunning = await refreshIsActive()
        XCTAssertTrue(refreshRunning, "Background playing with a widget must start the refresh")

        await advanceClockAndTick(to: t0 + 30)
        XCTAssertEqual(lastUpdateTime(), t0 + 30, "Refresh must stamp through the privacy-gated bump")

        await advanceClockAndTick(to: t0 + 61)
        XCTAssertEqual(lastUpdateTime(), t0 + 61, "Refresh must stamp again after the clock passes 60 s")
        XCTAssertTrue(
            SharedPlayerManager.isMainAppProcessRecentlyActive(),
            "Steady background playback must keep the 60 s interactive window open"
        )
    }

    /// Foreground + playing: advancing past 60 s must not let the refresh write.
    func testForegroundPlaybackRefreshWritesNothing() async {
        await MainActor.run {
            SharedPlayerManager._test_setBackgroundPlaybackAudioIsPlaying(true)
            SharedPlayerManager._test_setAnySceneIsInForeground(true)
        }
        stampHeartbeatNow()
        await manager.reconcileBackgroundPlaybackWidgetLivenessRefresh()
        let refreshRunning = await refreshIsActive()
        XCTAssertFalse(refreshRunning, "Foreground playback must not start the refresh")

        await advanceClockAndTick(to: t0 + 61)
        XCTAssertEqual(lastUpdateTime(), t0, "Foreground refresh must write nothing")
        XCTAssertFalse(
            SharedPlayerManager.isMainAppProcessRecentlyActive(),
            "Without a refresh write the heartbeat ages out of the 60 s window"
        )
    }

    /// Background + paused or stopped: the refresh writes nothing, so the heartbeat ages out.
    func testBackgroundPausedOrStoppedRefreshWritesNothing() async {
        await MainActor.run {
            SharedPlayerManager._test_setAnySceneIsInForeground(false)
            SharedPlayerManager._test_setBackgroundPlaybackAudioIsPlaying(false)
        }
        stampHeartbeatNow()
        await manager.reconcileBackgroundPlaybackWidgetLivenessRefresh()
        let refreshRunning = await refreshIsActive()
        XCTAssertFalse(refreshRunning, "Paused or stopped background must not start the refresh")

        await advanceClockAndTick(to: t0 + 61)
        XCTAssertEqual(lastUpdateTime(), t0, "Paused or stopped refresh must write nothing")
        XCTAssertFalse(
            SharedPlayerManager.isMainAppProcessRecentlyActive(),
            "Without a refresh write the heartbeat ages out while paused or stopped"
        )
    }

    /// Returning to the foreground while the refresh is running stops it.
    func testReturningToForegroundStopsRefresh() async {
        await pinBackgroundPlaying()
        stampHeartbeatNow()
        await manager.reconcileBackgroundPlaybackWidgetLivenessRefresh()
        let started = await refreshIsActive()
        XCTAssertTrue(started)

        await MainActor.run {
            SharedPlayerManager._test_setAnySceneIsInForeground(true)
        }
        await manager.reconcileBackgroundPlaybackWidgetLivenessRefresh()
        let stopped = await refreshIsActive()
        XCTAssertFalse(stopped, "Foreground return must stop the refresh")

        await advanceClockAndTick(to: t0 + 30)
        XCTAssertEqual(lastUpdateTime(), t0, "A stopped refresh must write nothing")
    }

    /// No active widgets: the refresh writes nothing.
    func testNoActiveWidgetsRefreshWritesNothing() async {
        await pinBackgroundPlaying()
        stampHeartbeatNow()
        XCTAssertEqual(lastUpdateTime(), t0)

        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(false)
        }
        // Gate close removes residual lastUpdateTime. Re-stamp is suppressed, so
        // record the absent key and prove the refresh does not plant a positive value.
        XCTAssertNil(lastUpdateTime(), "Closing the privacy gate must drop residual lastUpdateTime")

        await manager.reconcileBackgroundPlaybackWidgetLivenessRefresh()
        let refreshRunning = await refreshIsActive()
        XCTAssertFalse(refreshRunning, "No installed widget must not start the refresh")

        await advanceClockAndTick(to: t0 + 30)
        XCTAssertNil(lastUpdateTime(), "Refresh must write nothing when no widget is installed")
        XCTAssertFalse(SharedPlayerManager.isMainAppProcessRecentlyActive())
    }

    /// Termination sentinel or process-exit latch: the refresh writes no positive timestamp.
    func testTerminationSentinelOrProcessExitLatchRefreshWritesNoPositiveTimestamp() async {
        await pinBackgroundPlaying()
        stampHeartbeatNow()
        await manager.reconcileBackgroundPlaybackWidgetLivenessRefresh()

        SharedPlayerManager.forceStaleLivenessTimestampForTermination()
        XCTAssertEqual(lastUpdateTime(), 0)
        await advanceClockAndTick(to: t0 + 30)
        XCTAssertEqual(lastUpdateTime(), 0, "Refresh must not clear the termination sentinel")
        XCTAssertFalse(SharedPlayerManager.isMainAppProcessRecentlyActive())

        await MainActor.run {
            SharedPlayerManager._test_resetProcessExitSessionTeardownOnceFlag()
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        SharedPlayerManager._test_setWidgetLivenessNow(t0)
        stampHeartbeatNow()
        XCTAssertEqual(lastUpdateTime(), t0)
        await manager.reconcileBackgroundPlaybackWidgetLivenessRefresh()

        SharedPlayerManager._test_claimProcessExitSessionTeardownLatch()
        await advanceClockAndTick(to: t0 + 30)
        XCTAssertEqual(
            lastUpdateTime(),
            t0,
            "Process-exit latch must keep the refresh from writing a new positive timestamp"
        )
        let refreshRunning = await refreshIsActive()
        XCTAssertFalse(refreshRunning, "Process-exit latch must stop the refresh")
    }

    // MARK: - Helpers

    private func pinBackgroundPlaying() async {
        await MainActor.run {
            SharedPlayerManager._test_setBackgroundPlaybackAudioIsPlaying(true)
            SharedPlayerManager._test_setAnySceneIsInForeground(false)
        }
    }

    private func stampHeartbeatNow() {
        SharedPlayerManager.bumpWidgetLivenessTimestamp(policy: .immediate)
    }

    private func advanceClockAndTick(to now: TimeInterval) async {
        SharedPlayerManager._test_setWidgetLivenessNow(now)
        await manager.performBackgroundPlaybackWidgetLivenessRefreshTick()
    }

    private func lastUpdateTime() -> Double? {
        UserDefaults(suiteName: suiteName)?.object(forKey: lastUpdateKey) as? Double
    }

    private func refreshIsActive() async -> Bool {
        await MainActor.run {
            BackgroundPlaybackWidgetLivenessRefresh.isActive
        }
    }
}
