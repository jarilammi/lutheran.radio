//
//  SharedPlayerManager+DebugTestSeams.swift
//  Lutheran Radio
//
//  Created by Jari Lammi on 23.7.2026.
//
//  SHARED: Cross-target membership-exception source (main app + extension +
//  LutheranRadioWidgetTests). Mechanical split of SharedPlayerManager — same actor,
//  no API renames, no behavior change.
//
//  Purpose: DEBUG-only test seams for widget-process simulation and isolation (compiled out of Release).
//
//  - SeeAlso: SharedPlayerManager.swift, CODING_AGENT.md (cross-target membership exceptions).
//

import Foundation
import Core
import WidgetSurface
#if LUTHERAN_MAIN_APP
import os
import WidgetKit
#endif

// MARK: - DEBUG test seams (compiled out of Release)

#if DEBUG
extension SharedPlayerManager {

    // SAFETY: DEBUG-only process-context flag written from XCTest entry points; reads occur
    // from actor-isolated and nonisolated ``isRunningInWidget()`` during unit tests. Matches
    // the established nonisolated(unsafe) pattern for gate-observation seams in WidgetRefreshManager.
    nonisolated(unsafe) internal static var _test_simulateWidgetProcessContext = false

    // SAFETY: DEBUG-only Darwin-notify accounting for in-process vs extension switch
    // tests. Production ``notifyMainApp`` still posts CFNotification; these counters
    // are compiled out of Release and never change notify delivery.
    nonisolated(unsafe) internal static var _test_darwinNotifyAttemptCount = 0
    nonisolated(unsafe) internal static var _test_lastDarwinNotifyAction: String?

    // SAFETY: DEBUG-only host-capability override for Designed-for-iPhone Mac tests.
    // Production ``isRunningAsIOSAppOnMac`` reads ``ProcessInfo/isiOSAppOnMac`` only.
    // Not a privacy, security, or PlayerEvent bypass — tests inject the same Bool
    // production call sites already consult.
    nonisolated(unsafe) internal static var _test_isRunningAsIOSAppOnMacOverride: Bool?

    // SAFETY: DEBUG-only play() early-gate override. Does not change DNS, pinning,
    // ``isRunningInUITestMode``, or engine ``isTesting``. A fall-through
    // ``attachAndPlay`` still no-ops under the XCTest host. Exists so one main-app
    // test can reach ``.beforeAttach`` without passing `-UITestMode` (that argument,
    // and the DEBUG XCTest fallback, take ``.enterUITestIsolation`` and skip security).
    nonisolated(unsafe) internal static var _test_bypassUITestModeForPlaySecurityValidation = false

    /// Lets ``play()`` take the production security early-gate while the XCTest host
    /// still reports ``isRunningInUITestMode``.
    ///
    /// `-UITestMode` and the DEBUG XCTest fallback both skip ``.beforeAttach``.
    /// This seam flips only that early-gate input. Engine attach, audio session,
    /// and Live Activity IPC stay on the UITest no-op path.
    ///
    /// - Parameter bypass: Pass `true` before ``play()`` in the security-phase test;
    ///   `false` in tear-down so later tests keep UITest isolation.
    /// - SeeAlso: ``runPlaySecurityValidationPhase()``, ``isRunningInUITestMode``,
    ///   CODING_AGENT.md (UI test isolation).
    nonisolated static func _test_setBypassUITestModeForPlaySecurityValidation(_ bypass: Bool) {
        unsafe _test_bypassUITestModeForPlaySecurityValidation = bypass
    }

    /// Overrides ``isRunningAsIOSAppOnMac`` for unit tests of unavailable-surface gates.
    ///
    /// - Parameter override: `true` / `false` to pin the host query; `nil` restores
    ///   ``ProcessInfo/isiOSAppOnMac``.
    /// - SeeAlso: ``isRunningAsIOSAppOnMac``,
    ///   ``RadioLiveActivityManager/areActivitiesEnabledOnThisHost``,
    ///   CODING_AGENT.md (fast test patterns).
    nonisolated static func _test_setIsRunningAsIOSAppOnMac(_ override: Bool?) {
        unsafe _test_isRunningAsIOSAppOnMacOverride = override
    }

    /// Simulates widget-extension process context for unit tests of cross-process guards.
    ///
    /// When `true` in the main-app test host, ``isRunningInWidget()`` and
    /// ``isWidgetProcess()`` report widget context so ``emit(_:)`` suppresses stream delivery
    /// and ``WidgetRefreshManager`` does not start the Tier 2 live observer.
    /// ``notifyMainApp(action:parameter:)`` also skips Darwin post so the live host
    /// ``ViewController`` observer cannot UITestMode-clear the pending mailbox the
    /// simulated extension just wrote (same-process leak; production extension notify
    /// still posts).
    ///
    /// - Parameter simulate: Pass `true` to exercise widget-process suppression; `false`
    ///   restores normal main-app behavior.
    /// - SeeAlso: ``isRunningInWidget()``, ``isWidgetProcess()``, ``emit(_:)``,
    ///   ``notifyMainApp(action:parameter:)``,
    ///   ``SharedPlayerManagerEventTests``, ``WidgetRefreshManagerEventTests``,
    ///   ``WidgetIntentContractTests``,
    ///   CODING_AGENT.md (fast test patterns),
    ///   docs/Event-Driven-Refactor-Roadmap.md.
    nonisolated static func _test_setSimulateWidgetProcessContext(_ simulate: Bool) {
        unsafe _test_simulateWidgetProcessContext = simulate
    }

    /// Clears Darwin ``radio.lutheran.widget.action`` attempt accounting.
    ///
    /// Call from widget-intent suite ``setUp`` so in-process chip tests can assert
    /// ``notifyMainApp(action:parameter:)`` was never entered, while extension-shaped
    /// tests can assert it was entered even when widget-process simulation skips the
    /// actual CF post.
    ///
    /// - SeeAlso: ``notifyMainApp(action:parameter:)``,
    ///   ``WidgetIntentContractTests``.
    nonisolated static func _test_resetDarwinNotifyAccounting() {
        unsafe _test_darwinNotifyAttemptCount = 0
        unsafe _test_lastDarwinNotifyAction = nil
    }

    /// Holds explicit ``userRequestedPlay()`` until ``_test_endStreamSwitchOrchestration(_:)``.
    ///
    /// - Returns: Token for the matching end seam.
    /// - SeeAlso: ``beginStreamSwitchOrchestration()``,
    ///   ``waitUntilStreamSwitchOrchestrationIdle()``
    func _test_beginStreamSwitchOrchestration() -> UInt64 {
        beginStreamSwitchOrchestration()
    }

    /// Ends a token from ``_test_beginStreamSwitchOrchestration()``.
    ///
    /// - Parameter token: In-flight orchestrator token.
    /// - SeeAlso: ``endStreamSwitchOrchestration(_:)``
    func _test_endStreamSwitchOrchestration(_ token: UInt64) {
        endStreamSwitchOrchestration(token)
    }

    /// Drops leaked stream-switch tokens so a later Play cannot wait forever.
    ///
    /// - SeeAlso: ``resetStreamSwitchOrchestration()``
    func _test_resetStreamSwitchOrchestration() {
        resetStreamSwitchOrchestration()
    }

    /// Unit-test seam: force or clear the play start pipeline for Connecting-cancel / idempotent-play gates.
    ///
    /// - Parameter active: When `true`, ``isConnectingPlayback`` is true until visual is `.playing`
    ///   or ``stop()`` / ``setPlaying()`` / ``resetToPrePlayForNewStream`` clears the pipeline.
    /// - SeeAlso: ``isConnectingPlayback``, ``clearPlaybackStartPipeline()``,
    ///   ``WidgetIntentCoordinators/planLiveActivityToggle(resolution:distrustDurableMirrorPlay:isConnectingPlayback:)``
    func _test_setPlaybackStartPipelineActive(_ active: Bool) {
        isPlaybackStartPipelineActive = active
    }

    /// Recreates the authoritative ``events`` ``AsyncStream`` for XCTest isolation.
    ///
    /// ``AsyncStream`` admits one iterator at a time on the primary stream. A cancelled
    /// Tier 2 observer can leave that stream in a state where new collectors receive no
    /// yields even though ``emit(_:)`` continues to post the DEBUG notification seam.
    /// Emitter live-stream contract tests call this after suspending ``WidgetRefreshManager``
    /// observation and before attaching a fresh collector. Also tears down multi-cast
    /// replay subscriptions via ``cancelReplayForwarding()``.
    ///
    /// - Important: DEBUG and XCTest only. Production observers must never call this.
    /// - SeeAlso: ``events``, ``cancelReplayForwarding()``,
    ///   ``WidgetRefreshManager/_test_suspendPlayerEventObservation()``,
    ///   ``testLiveEventsStreamDeliversStreamDidStartFromSetPlaying``,
    ///   CODING_AGENT.md (fast test patterns).
    func _test_resetEventsStreamForIsolation() {
        cancelReplayForwarding()
        eventContinuation?.finish()
        eventContinuation = nil
        _events = nil
    }

    // SAFETY: DEBUG-only liveness clock override. Production ``widgetLivenessNow()``
    // reads `Date()`. Tests pin this so the 30 s refresh and 60 s window can advance
    // without waiting. Not a privacy, security, or PlayerEvent bypass.
    nonisolated(unsafe) internal static var _test_widgetLivenessNowOverride: TimeInterval?

    // SAFETY: DEBUG-only playing stand-in for the background-playback liveness refresh.
    // Production consults ``PlayerVisualState/isActivelyPlaying``. Tests inject the
    // same Bool the refresh already requires.
    nonisolated(unsafe) internal static var _test_backgroundPlaybackAudioIsPlayingOverride: Bool?

    // SAFETY: DEBUG-only foreground stand-in for the background-playback liveness refresh.
    // Production consults connected-scene activation. The XCTest host scene must not
    // decide whether the refresh runs.
    nonisolated(unsafe) internal static var _test_anySceneIsInForegroundOverride: Bool?

    /// Pins the liveness heartbeat clock, or restores `Date()` when `now` is `nil`.
    ///
    /// - Parameter now: Seconds since 1970, or `nil` to use the production clock.
    /// - SeeAlso: ``widgetLivenessNow()``,
    ///   ``bumpWidgetLivenessTimestamp(policy:minInterval:)``,
    ///   ``isMainAppProcessRecentlyActive()``.
    nonisolated static func _test_setWidgetLivenessNow(_ now: TimeInterval?) {
        unsafe _test_widgetLivenessNowOverride = now
    }

    /// Pins whether the background-playback refresh treats audio as playing.
    ///
    /// - Parameter playing: `true` / `false` to pin; `nil` restores visual-state playing.
    /// - SeeAlso: ``reconcileBackgroundPlaybackWidgetLivenessRefresh()``,
    ///   ``PlayerVisualState/isActivelyPlaying``.
    nonisolated static func _test_setBackgroundPlaybackAudioIsPlaying(_ playing: Bool?) {
        unsafe _test_backgroundPlaybackAudioIsPlayingOverride = playing
    }

    /// Pins whether any scene is in the foreground for the background-playback refresh.
    ///
    /// - Parameter foreground: `true` / `false` to pin; `nil` restores the scene check.
    /// - SeeAlso: ``reconcileBackgroundPlaybackWidgetLivenessRefresh()``.
    nonisolated static func _test_setAnySceneIsInForeground(_ foreground: Bool?) {
        unsafe _test_anySceneIsInForegroundOverride = foreground
    }

    /// Clears liveness clock / playing / foreground stand-ins.
    ///
    /// Isolation helpers call this so later suites keep the production clock and
    /// scene checks.
    ///
    /// - SeeAlso: ``prepareSharedPlayerManagerEventTestIsolation(manager:)``,
    ///   ``_test_setWidgetLivenessNow(_:)``.
    nonisolated static func _test_resetBackgroundPlaybackWidgetLivenessStandIns() {
        unsafe _test_widgetLivenessNowOverride = nil
        unsafe _test_backgroundPlaybackAudioIsPlayingOverride = nil
        unsafe _test_anySceneIsInForegroundOverride = nil
    }
}
#endif
