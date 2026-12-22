//
//  SharedPlayerManagerMediaSurfaceTests.swift
//  Lutheran RadioTests
//
//  Created by Jari Lammi on 24.7.2026.
//
//  Media-surface coordination: session teardown gates, soft silence, Now Playing, media-transport mailbox.
//
//  Shared collectors: `Lutheran RadioTests/Support/PlayerEventTestSupport.swift`.
//  Isolation: ``prepareSharedPlayerManagerEventTestIsolation`` /
//  ``tearDownSharedPlayerManagerEventTestIsolation``.
//
//  - SeeAlso: ``SharedPlayerManager``, ``PlayerEvent``,
//    docs/Event-Driven-Refactor-Roadmap.md,
//    CODING_AGENT.md (Test Execution Patience and Fast, Reliable Test Patterns).
//

import MediaPlayer
import XCTest
import WidgetSurface
@testable import Lutheran_Radio

/// Unit tests for media-surface coordination on `SharedPlayerManager`.
///
/// Covers session-teardown refresh gates, resign-active teardown decisions,
/// post-stop widget hygiene, connecting-chrome honesty, soft-silence barriers,
/// Now Playing info/controls, and media-transport mailbox interleaving.
/// Emission-order / replay contracts live in ``SharedPlayerManagerEventTests``.
///
/// - SeeAlso: ``SharedPlayerManager/refreshAllMediaSurfaces(refreshWidgets:)``,
///   ``SharedPlayerManager/submitMediaTransportCommandAndWait(_:)``,
///   ``SharedPlayerManager/performSessionAndWidgetTeardown(includeFactoryReset:liveActivityTeardown:refreshWidgets:widgetVisualState:staleLiveness:)``,
///   ``SharedPlayerManager/resignActiveSessionTeardownDecision()``,
///   ``WidgetRefreshManager/isSessionTeardownInProgress``,
///   docs/Live-Activity-Stacking-and-Media-Surfaces.md,
///   docs/Event-Driven-Refactor-Roadmap.md.
final class SharedPlayerManagerMediaSurfaceTests: XCTestCase {

    private let manager = SharedPlayerManager.shared

    // MARK: - Setup

    override func setUp() async throws {
        try await super.setUp()
        await prepareSharedPlayerManagerEventTestIsolation(manager: manager)
    }

    override func tearDown() async throws {
        await tearDownSharedPlayerManagerEventTestIsolation(manager: manager)
        try await super.tearDown()
    }

    // MARK: - Session teardown orchestration

    /// Verifies that ``WidgetRefreshManager/refreshIfNeeded(visualState:currentLanguage:hasError:immediate:)``
    /// suppresses timeline work while ``WidgetRefreshManager/isSessionTeardownInProgress`` is held and
    /// accepts the call once the gate releases.
    ///
    /// Uses DEBUG gate-observation seams to bypass UITestMode and WidgetCenter IPC while preserving
    /// the production teardown-guard order exercised during ``SharedPlayerManager/teardownNowPlayingSession()``.
    ///
    /// - SeeAlso: ``WidgetRefreshManager/setSessionTeardownInProgress(_:)``,
    ///   ``WidgetRefreshManager/_test_setBypassUITestModeForRefreshGateObservation(_:)``,
    ///   ``SharedPlayerManager/teardownNowPlayingSession()``, docs/Event-Driven-Refactor-Roadmap.md.
    func testRefreshIfNeededSuppressesWhileSessionTeardownGateIsHeld() async {
        await MainActor.run {
            WidgetRefreshManager._test_setBypassUITestModeForRefreshGateObservation(true)
            WidgetRefreshManager._test_setRecordRefreshIfNeededGateOutcomes(true)
            WidgetRefreshManager._test_clearRefreshIfNeededGateOutcomeLog()

            WidgetRefreshManager.setSessionTeardownInProgress(true)
            WidgetRefreshManager.shared.refreshIfNeeded(
                visualState: .prePlay,
                currentLanguage: "en",
                hasError: false,
                immediate: true
            )
            XCTAssertEqual(
                WidgetRefreshManager._test_refreshIfNeededGateOutcomeLog(),
                [.suppressedBySessionTeardown],
                "Refresh must not run while the cross-process teardown gate is held"
            )

            WidgetRefreshManager._test_clearRefreshIfNeededGateOutcomeLog()
            WidgetRefreshManager.setSessionTeardownInProgress(false)
            WidgetRefreshManager.shared.refreshIfNeeded(
                visualState: .prePlay,
                currentLanguage: "en",
                hasError: false,
                immediate: true
            )
            XCTAssertEqual(
                WidgetRefreshManager._test_refreshIfNeededGateOutcomeLog(),
                [.passedGuards],
                "Refresh must proceed after the teardown gate releases"
            )
        }
    }

    /// Verifies that ``SharedPlayerManager/performPostStopWidgetHygiene()`` triggers an
    /// immediate ``WidgetRefreshManager/refreshIfNeeded(visualState:currentLanguage:hasError:immediate:)``
    /// call that passes production guards when the session-teardown gate is not held.
    ///
    /// Post-stop hygiene runs at the end of ``stop()`` (main-app only) to keep home-screen
    /// widgets and Control Center aligned with the sticky `.userPaused` lock without ending
    /// the Live Activity. The refresh uses `immediate: true` so coalesce deferral for
    /// `.prePlay`/`.cleared` cannot delay the sticky-pause presentation.
    ///
    /// Uses the same DEBUG gate-observation seams as
    /// ``testRefreshIfNeededSuppressesWhileSessionTeardownGateIsHeld`` and
    /// ``testPerformSessionAndWidgetTeardownOrchestratesMetadataClearFactoryResetAndPostTeardownRefresh``
    /// to bypass UITestMode and WidgetCenter IPC while preserving the guard order.
    ///
    /// - SeeAlso: ``SharedPlayerManager/stop()``, ``performPostStopWidgetHygiene()``,
    ///   ``WidgetRefreshManager/_test_setBypassUITestModeForRefreshGateObservation(_:)``,
    ///   ``WidgetRefreshManager/_test_setRecordRefreshIfNeededGateOutcomes(_:)``,
    ///   docs/Event-Driven-Refactor-Roadmap.md (session + widget teardown follow-up),
    ///   CODING_AGENT.md (Test Execution Patience and Fast, Reliable Test Patterns).
    func testPerformPostStopWidgetHygieneTriggersImmediateRefresh() async {
        await manager.setUserPaused()
        let visual = await manager.currentVisualState
        XCTAssertEqual(
            visual,
            .userPaused,
            "Precondition: post-stop hygiene targets the sticky .userPaused presentation"
        )

        await MainActor.run {
            WidgetRefreshManager._test_setBypassUITestModeForRefreshGateObservation(true)
            WidgetRefreshManager._test_setRecordRefreshIfNeededGateOutcomes(true)
            WidgetRefreshManager._test_clearRefreshIfNeededGateOutcomeLog()
            XCTAssertFalse(
                WidgetRefreshManager.isSessionTeardownInProgress,
                "Precondition: post-stop hygiene must not run while the teardown gate is held"
            )
        }

        await manager.performPostStopWidgetHygiene()

        await MainActor.run {
            let gateLog = WidgetRefreshManager._test_refreshIfNeededGateOutcomeLog()
            XCTAssertEqual(
                gateLog,
                [.passedGuards],
                "Post-stop hygiene must trigger exactly one refresh that passes guards; log: \(gateLog)"
            )
            XCTAssertFalse(
                WidgetRefreshManager.isSessionTeardownInProgress,
                "Post-stop hygiene must not acquire the session-teardown gate"
            )
        }
    }

    /// Protects connecting-chrome honesty: explicit play intent must not claim `.playing`
    /// (rate 1 / pause glyph) until the engine publishes after soft-resume or readyToPlay kick.
    ///
    /// Without a soft-paused secured item (typical under UITestMode after ``stop()`` with no
    /// attach), ``setUserIntentToPlay()`` moves sticky pause → `.prePlay` + `.shouldBePlaying`.
    /// When same-stream soft-pause resume is available, Connecting is skipped and sticky visual
    /// is retained until ``setPlaying()`` (home soft-resume honesty). Authoritative
    /// ``setPlaying()`` is the only production transition to `.playing` chrome.
    ///
    /// - SeeAlso: ``SharedPlayerManager/setUserIntentToPlay()``, ``SharedPlayerManager/setPlaying()``,
    ///   ``SharedPlayerManager/play()``, docs/Live-Activity-Stacking-and-Media-Surfaces.md
    ///   (connecting chrome vs audible start), docs/Widget-Presentation-Dataflow.md
    ///   (home soft-resume refresh authority).
    func testSetUserIntentToPlayLeavesConnectingChromeUntilSetPlaying() async {
        await manager.stop()
        var visual = await manager.currentVisualState
        XCTAssertEqual(visual, .userPaused, "stop must sticky-lock userPaused visual")

        await manager.setUserIntentToPlay()
        visual = await manager.currentVisualState
        let intent = await manager.currentPlaybackIntent
        XCTAssertEqual(
            visual,
            .prePlay,
            "Without soft-resume eligibility, explicit play must show Connecting (.prePlay), not optimistic .playing"
        )
        XCTAssertEqual(intent, .shouldBePlaying)
        XCTAssertFalse(
            visual.isActivelyPlaying,
            "isActivelyPlaying must stay false until engine-complete setPlaying"
        )

        await manager.setPlaying()
        visual = await manager.currentVisualState
        XCTAssertEqual(visual, .playing, "setPlaying is the authoritative audible-start chrome flip")
        XCTAssertTrue(visual.isActivelyPlaying)
    }

    /// Protects media-toggle semantics: in-flight start pipeline means Connecting cancel,
    /// not a second play, on remote / Live Activity transport toggle.
    ///
    /// - SeeAlso: ``SharedPlayerManager/isConnectingPlayback``,
    ///   ``SharedPlayerManager/performMediaTransportCommand(_:generation:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md
    func testMediaTransportToggleWhileConnectingCancelsToUserPaused() async {
        await manager.stop()
        await manager.setUserIntentToPlay()
        await manager._test_setPlaybackStartPipelineActive(true)

        let connecting = await manager.isConnectingPlayback
        XCTAssertTrue(connecting, "Precondition: start pipeline active without audible playing")

        await manager.submitMediaTransportCommandAndWait(.togglePlayPause)

        let visual = await manager.currentVisualState
        let intent = await manager.currentPlaybackIntent
        let stillConnecting = await manager.isConnectingPlayback
        XCTAssertEqual(visual, .userPaused, "Toggle during Connecting must sticky-pause (cancel connect)")
        XCTAssertEqual(intent, .userPaused)
        XCTAssertFalse(stillConnecting, "stop must clear the start pipeline")
    }

    /// Second explicit play while the start pipeline is active is a no-op (no intent thrash).
    ///
    /// Fresh Connecting (inside first-byte grace, retry count 0) must still no-op so a 1 s
    /// connect does not stack ``attachAndPlay``.
    ///
    /// - SeeAlso: ``SharedPlayerManager/userRequestedPlay()``, ``SharedPlayerManager/isConnectingPlayback``,
    ///   ``DirectStreamingPlayer/isConnectingAttachStale()``
    func testUserRequestedPlayWhileConnectingIsIdempotent() async {
        await manager.stop()
        await manager.setUserIntentToPlay()
        await manager._test_setPlaybackStartPipelineActive(true)
        await MainActor.run {
            DirectStreamingPlayer.shared.test_resetInitialPlaybackCountersForNewStream()
        }
        await Task.yield()
        await MainActor.run {
            DirectStreamingPlayer.shared.test_markCurrentAttachBegan(at: Date())
            DirectStreamingPlayer.shared.test_resetStaleConnectingPlayNudgeCount()
        }

        await manager.userRequestedPlay()

        let visual = await manager.currentVisualState
        let intent = await manager.currentPlaybackIntent
        let connecting = await manager.isConnectingPlayback
        XCTAssertEqual(visual, .prePlay, "Idempotent play must not leave Connecting chrome")
        XCTAssertEqual(intent, .shouldBePlaying)
        XCTAssertTrue(connecting, "Pipeline must remain active until stop or setPlaying")
        let nudgeCount = await MainActor.run {
            DirectStreamingPlayer.shared.test_staleConnectingPlayNudgeCount
        }
        XCTAssertEqual(
            nudgeCount,
            0,
            "Fresh Connecting Play must not nudge the existing item"
        )
    }

    /// Stale Connecting (past first-byte grace) must not swallow Play forever.
    ///
    /// Protects: after first-byte patience the user tap nudges the existing item and does
    /// **not** stack ``attachAndPlay`` (UITest isolation would otherwise flip `.playing`).
    ///
    /// - SeeAlso: ``SharedPlayerManager/userRequestedPlay()``,
    ///   ``DirectStreamingPlayer/nudgeStaleConnectingPlay()``,
    ///   ``DirectStreamingPlayer/isConnectingAttachStale(remainingFirstByteGraceSeconds:initialPlaybackRetryCount:)``
    func testUserRequestedPlayWhileStaleConnectingNudgesExistingItem() async {
        XCTAssertTrue(
            DirectStreamingPlayer.isConnectingAttachStale(
                remainingFirstByteGraceSeconds: 0,
                initialPlaybackRetryCount: 0
            ),
            "Elapsed first-byte grace is stale Connecting"
        )
        XCTAssertTrue(
            DirectStreamingPlayer.isConnectingAttachStale(
                remainingFirstByteGraceSeconds: 18,
                initialPlaybackRetryCount: 1
            ),
            "Safety-net retry is stale Connecting even inside first-byte grace"
        )
        XCTAssertFalse(
            DirectStreamingPlayer.isConnectingAttachStale(
                remainingFirstByteGraceSeconds: 18,
                initialPlaybackRetryCount: 0
            ),
            "Fresh connect inside first-byte grace must stay a Play no-op"
        )

        await manager.stop()
        await manager.setUserIntentToPlay()
        await manager._test_setPlaybackStartPipelineActive(true)
        await MainActor.run {
            DirectStreamingPlayer.shared.test_resetInitialPlaybackCountersForNewStream()
        }
        await Task.yield()
        await MainActor.run {
            DirectStreamingPlayer.shared.test_markCurrentAttachBegan(at: Date().addingTimeInterval(-30))
            DirectStreamingPlayer.shared.test_resetStaleConnectingPlayNudgeCount()
        }

        await manager.userRequestedPlay()

        let visual = await manager.currentVisualState
        let intent = await manager.currentPlaybackIntent
        let connecting = await manager.isConnectingPlayback
        XCTAssertEqual(visual, .prePlay, "Stale Connecting nudge must not stack attachAndPlay (isolation .playing)")
        XCTAssertEqual(intent, .shouldBePlaying)
        XCTAssertTrue(connecting, "Nudge must not clear the start pipeline")
        let nudgeCount = await MainActor.run {
            DirectStreamingPlayer.shared.test_staleConnectingPlayNudgeCount
        }
        XCTAssertEqual(
            nudgeCount,
            1,
            "Stale Connecting Play must nudge the existing item once"
        )
    }

    /// A new stream choice must drop a superseded Connecting start so the orchestrator’s
    /// follow-on ``play()`` attaches instead of no-oping as a duplicate.
    ///
    /// **Invariant protected:** ``resetToPrePlayForNewStream`` clears
    /// ``isPlaybackStartPipelineActive`` while keeping ``isStreamSwitchPrePlayHoldActive``.
    /// Same-stream Connecting still no-ops ``userRequestedPlay()`` (sibling test). Under
    /// UITestMode, ``play()`` after the clear enters isolation (``.playing``); a leftover
    /// latch would skip and leave ``.prePlay``.
    ///
    /// Why this pattern is required: widget language chips can drain a second switch while
    /// the previous attach is still waiting on `readyToPlay`. Silent `.streamSwitch` stop
    /// already invalidates that attach; the actor latch must not outlive it.
    ///
    /// - SeeAlso: ``SharedPlayerManager/resetToPrePlayForNewStream(preserveActiveSleepTimer:connectingLanguageCode:)``,
    ///   ``SharedPlayerManager/play()``, ``SharedPlayerManager/isConnectingPlayback``,
    ///   ``SharedPlayerManager/isStreamSwitchPrePlayHoldActive``,
    ///   ``SharedPlayerManager/_test_setPlaybackStartPipelineActive(_:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   CODING_AGENT.md (fast test patterns).
    func testResetToPrePlayForNewStreamClearsSupersededStartPipelineSoFollowOnPlayAttaches() async {
        await manager.stop()
        await manager.setUserIntentToPlay()
        await manager._test_setPlaybackStartPipelineActive(true)
        let connectingBefore = await manager.isConnectingPlayback
        XCTAssertTrue(connectingBefore, "Precondition: in-flight start latch is set")

        await manager.resetToPrePlayForNewStream(connectingLanguageCode: "de")

        let hold = await manager.isStreamSwitchPrePlayHoldActive
        let connectingAfterReset = await manager.isConnectingPlayback
        XCTAssertTrue(hold, "Switch hold must still claim Connecting for resign-active")
        XCTAssertFalse(
            connectingAfterReset,
            "New stream choice must clear the start latch so follow-on play() is not a duplicate skip"
        )

        await manager.play()

        let visual = await manager.currentVisualState
        let connectingAfterPlay = await manager.isConnectingPlayback
        XCTAssertEqual(
            visual,
            .playing,
            "UITest play after a superseded switch must attach (isolation), not skip as duplicate"
        )
        XCTAssertFalse(connectingAfterPlay, "Isolation attach clears the start pipeline")
    }

    /// Second ``userRequestedPlay()`` while chrome is already authoritative `.playing` must
    /// no-op: no Connecting thrash, no sticky re-plan, visual stays `.playing`.
    ///
    /// Why: A historical cold-launch wall-clock bypass used to disable the already-playing
    /// skip, so an explicit play while audio was live rebuilt the secured item. Idempotency
    /// is engine-aware in production with no process-age timer; under UITestMode, chrome
    /// `.playing` is the stand-in (no real AVPlayer rate). Soft-paused resume remains a
    /// separate path and is not covered here.
    ///
    /// - SeeAlso: ``SharedPlayerManager/userRequestedPlay()``, ``SharedPlayerManager/setPlaying()``,
    ///   ``SharedPlayerManager/play()``, CODING_AGENT.md (Single Source of Truth Principles).
    func testUserRequestedPlayWhileAlreadyPlayingIsIdempotent() async {
        // Establish authoritative playing chrome (UITestMode: no real engine attach).
        await manager.setPlaying()

        let visualBefore = await manager.currentVisualState
        let intentBefore = await manager.currentPlaybackIntent
        XCTAssertEqual(visualBefore, .playing, "Precondition: already authoritative playing")
        XCTAssertEqual(intentBefore, .shouldBePlaying)

        // Short-timeout seam window: redundant play should not emit stop or Connecting.
        // High minimumCount forces the timeout path so we capture whatever (if anything) arrived.
        let spm = manager
        let events = await collectSeamEvents(minimumCount: 64, timeout: 1.0, whilePerforming: {
            await spm.userRequestedPlay()
        })

        let visualAfter = await manager.currentVisualState
        let intentAfter = await manager.currentPlaybackIntent
        let connecting = await manager.isConnectingPlayback
        XCTAssertEqual(visualAfter, .playing, "Second play must leave chrome authoritative playing")
        XCTAssertEqual(intentAfter, .shouldBePlaying, "Intent must stay shouldBePlaying")
        XCTAssertFalse(connecting, "Must not re-enter Connecting pipeline while already playing")

        let forcedConnecting = events.contains {
            if case .visualStateDidChange(.prePlay) = $0 { return true }
            return false
        }
        XCTAssertFalse(
            forcedConnecting,
            "Already-playing play must not force Connecting chrome via setUserIntentToPlay"
        )
        let toreDown = events.contains {
            if case .streamDidStop = $0 { return true }
            return false
        }
        XCTAssertFalse(toreDown, "Already-playing play must not stop / rebuild the stream")
    }

    /// Direct ``play()`` while already `.playing` must also no-op (internal callers share the
    /// same engine-aware idempotency as ``userRequestedPlay()``).
    ///
    /// - SeeAlso: ``SharedPlayerManager/play()``, ``SharedPlayerManager/setPlaying()``
    func testPlayWhileAlreadyPlayingIsIdempotentEvenOnDirectEntry() async {
        await manager.setPlaying()
        let before = await manager.currentVisualState
        XCTAssertEqual(before, .playing)

        await manager.play()

        let visual = await manager.currentVisualState
        let intent = await manager.currentPlaybackIntent
        let connecting = await manager.isConnectingPlayback
        XCTAssertEqual(visual, .playing)
        XCTAssertEqual(intent, .shouldBePlaying)
        XCTAssertFalse(connecting, "Direct play while already playing must not open start pipeline")
    }

    /// Soft-paused resume must still proceed (already-playing no-op is rate-aware and must
    /// not block ``resumeFromSoftPauseIfAvailable`` after sticky pause).
    ///
    /// - SeeAlso: ``SharedPlayerManager/userRequestedPlay()``, ``SharedPlayerManager/stop()``,
    ///   ``DirectStreamingPlayer/resumeFromSoftPauseIfAvailable()``
    func testUserRequestedPlayAfterSoftPauseStillPlansResume() async {
        await manager.setPlaying()
        await manager.stop()

        let pausedVisual = await manager.currentVisualState
        let pausedIntent = await manager.currentPlaybackIntent
        XCTAssertEqual(pausedVisual, .userPaused)
        XCTAssertEqual(pausedIntent, .userPaused)

        await manager.userRequestedPlay()

        let visual = await manager.currentVisualState
        let intent = await manager.currentPlaybackIntent
        // Under UITestMode play short-circuits to .playing after setUserIntentToPlay → .prePlay.
        // Soft-pause path is not blocked: sticky pause clears and intent becomes shouldBePlaying.
        XCTAssertEqual(intent, .shouldBePlaying, "Pause→play must clear sticky and plan playback")
        XCTAssertTrue(
            visual == .playing || visual == .prePlay,
            "Resume must reach Connecting or authoritative playing, not stay sticky paused"
        )
        XCTAssertNotEqual(visual, .userPaused, "Soft-pause resume must not remain userPaused")
    }

    /// Security recovery explicit play moves chrome to Connecting before validation / attach.
    ///
    /// - SeeAlso: ``SharedPlayerManager/setUserIntentToPlay()``,
    ///   ``PlayerVisualState/optimisticVisualAfterPlayPlan``
    func testSetUserIntentToPlayFromSecurityLockedUsesConnectingChrome() async {
        await manager.setVisualState(.securityLocked)
        await manager.setUserIntentToPlay()

        let visual = await manager.currentVisualState
        let intent = await manager.currentPlaybackIntent
        XCTAssertEqual(visual, .prePlay, "Security recovery must use Connecting chrome, not green playing")
        XCTAssertEqual(intent, .shouldBePlaying)
        XCTAssertFalse(visual.isActivelyPlaying)
    }

    /// Protects the user-pause engine-complete contract: ``stop()`` returns only after Icecast
    /// hard teardown (`isSoftPaused == false`, item niled), and media-surface coordination
    /// runs after that barrier — never while the keep-alive data task is still running.
    ///
    /// Why: Retaining the secured item on pause left ``StreamingSessionDelegate`` receiving
    /// MP3. SPM owns sticky `.userPaused` + one ``refreshAllMediaSurfaces`` after
    /// ``DirectStreamingPlayer/stopAndWait`` and audio-session deactivation.
    ///
    /// - SeeAlso: ``SharedPlayerManager/stop()``,
    ///   `DirectStreamingPlayer.stopAndWait(reason:silent:applyUserPauseVisualLock:)`,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md (user pause / transport coordination).
    func testStopAwaitsHardTeardownBeforeReturningAndRefreshingSurfaces() async {
        SharedPlayerManager._test_setRecordMediaSurfaceCoordinationOrder(true)
        SharedPlayerManager._test_clearMediaSurfaceCoordinationOrderLog()

        await manager.setUserIntentToPlay()
        await manager.stop()

        let softPaused = await MainActor.run {
            DirectStreamingPlayer.shared.test_isSoftPaused
        }
        let hasItem = await MainActor.run {
            DirectStreamingPlayer.shared.test_hasAttachedPlayerItem
        }
        XCTAssertFalse(
            softPaused,
            "stop() must not leave isSoftPaused (retained Icecast item leaves URLSession running)"
        )
        XCTAssertFalse(
            hasItem,
            "stop() must nil the player item before returning (engine-complete barrier)"
        )
        if let rate = await MainActor.run(body: { DirectStreamingPlayer.shared.test_playerRate }) {
            XCTAssertEqual(
                rate,
                0,
                accuracy: 0.001,
                "stop() must observe rate 0 before treating pause as engine-complete"
            )
        }

        let visual = await manager.currentVisualState
        let intent = await manager.currentPlaybackIntent
        XCTAssertEqual(visual, .userPaused)
        XCTAssertEqual(intent, .userPaused)

        // Under UITestMode, Live Activity is skipped; coordination may be empty or NP-only if
        // bypass is off. Invariant under test isolation: stop completed with Icecast torn down.
        SharedPlayerManager._test_setRecordMediaSurfaceCoordinationOrder(false)
        SharedPlayerManager._test_clearMediaSurfaceCoordinationOrderLog()
    }

    /// Protects the Tier 4 ``refreshAllMediaSurfaces(liveActivity:widgetRefresh:widgetRefreshImmediate:)``
    /// wrapper: visual mutations complete without trapping, and optional imperative widget refresh
    /// reaches ``WidgetRefreshManager/refreshIfNeeded(visualState:currentLanguage:hasError:immediate:)``
    /// when explicitly requested (default mutation paths remain on the PlayerEvent observer).
    ///
    /// - SeeAlso: docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   ``SharedPlayerManager/setPlaying()``, ``SharedPlayerManager/markAsUserPaused()``.
    func testRefreshAllMediaSurfacesCompletesAndOptionalWidgetRefreshPassesGates() async {
        await manager.setPlaying()
        await manager.refreshAllMediaSurfaces(liveActivity: .updateIfActive)

        await manager.markAsUserPaused()
        let visual = await manager.currentVisualState
        XCTAssertEqual(visual, .userPaused, "markAsUserPaused must lock sticky pause visual")

        await MainActor.run {
            WidgetRefreshManager._test_setBypassUITestModeForRefreshGateObservation(true)
            WidgetRefreshManager._test_setRecordRefreshIfNeededGateOutcomes(true)
            WidgetRefreshManager._test_clearRefreshIfNeededGateOutcomeLog()
        }

        await manager.refreshAllMediaSurfaces(
            liveActivity: .none,
            widgetRefresh: true,
            widgetRefreshImmediate: true
        )

        await MainActor.run {
            XCTAssertTrue(
                WidgetRefreshManager._test_refreshIfNeededGateOutcomeLog().contains(.passedGuards),
                "Optional widget refresh must pass gates when widgetRefresh is true"
            )
        }
    }

    /// Protects single-owner ICY SSOT: ``didUpdateStreamMetadata(_:)`` is idempotent for an
    /// identical raw payload so dual callers cannot double-emit `.metadataDidUpdate` or re-push
    /// Live Activity / Now Playing / widget snapshot on every StreamTitle.
    ///
    /// - SeeAlso: ``SharedPlayerManager/didUpdateStreamMetadata(_:)``,
    ///   ``DirectStreamingPlayer/safeOnMetadataChange(metadata:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   CODING_AGENT.md (Test Execution Patience and Fast, Reliable Test Patterns).
    func testDidUpdateStreamMetadataIdenticalRawIsIdempotent() async {
        let icyTitle = "Guest Speaker - The Good Shepherd"
        await manager.didUpdateStreamMetadata(icyTitle)

        let m = self.manager
        let liveEmissions = await collectSeamEvents(minimumCount: 1, timeout: 3.0) {
            await m.didUpdateStreamMetadata(icyTitle)
            // Brief settle so a true second emission would be collected if present.
            try? await Task.sleep(for: .milliseconds(200))
        }

        XCTAssertTrue(
            liveEmissions.isEmpty,
            "Identical raw ICY must not re-emit; got: \(liveEmissions)"
        )

        let state = await manager.currentState
        XCTAssertEqual(
            state.streamMetadata,
            StreamProgramMetadata.from(rawICYMetadata: icyTitle),
            "Parsed metadata must remain after the no-op second apply"
        )
    }

    /// Protects the catalog-title hygiene invariant: language-label strings must not stick as
    /// program titles when the SSOT is cleared (presentation uses station/language fallbacks).
    ///
    /// - SeeAlso: ``SharedPlayerManager/didUpdateStreamMetadata(_:)``,
    ///   ``StreamProgramMetadata/nowPlayingDisplayStrings(fromParsed:rawFallback:stationName:languageName:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
    func testDidUpdateStreamMetadataNilClearsCatalogShapedPollution() async {
        let station = String(localized: "lutheran_radio_title", table: "Localizable")
        let language = String(localized: "language_estonian", table: "Localizable")
        let catalogShaped = "\(station) - \(language)"

        await manager.didUpdateStreamMetadata(catalogShaped)
        var state = await manager.currentState
        XCTAssertEqual(state.streamMetadata?.programTitle, language)

        await manager.didUpdateStreamMetadata(nil)
        state = await manager.currentState
        XCTAssertNil(state.streamMetadata)

        let display = StreamProgramMetadata.nowPlayingDisplayStrings(
            fromParsed: nil,
            rawFallback: nil,
            stationName: station,
            languageName: language
        )
        XCTAssertEqual(display.title, station)
        XCTAssertEqual(display.artist, "\(language) • \(station)")
    }

    /// Protects lock-screen language hygiene: a destination-language snapshot write drops the
    /// previous station's program title, and ``persistedStreamMetadata(matchingLanguage:)``
    /// returns a title only when the snapshot language matches. A later same-language nil
    /// write keeps the new station's title (ICY gap / visual-only save).
    ///
    /// - SeeAlso: ``SharedPlayerManager/updateInMemorySessionSnapshot(visualState:language:streamMetadata:hasError:clearStreamMetadata:)``,
    ///   ``SharedPlayerManager/persistedStreamMetadata(matchingLanguage:)``,
    ///   ``SharedPlayerManager/saveCombinedWidgetState(language:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
    func testLanguageChangeDropsSessionSnapshotTitleAndSameLanguageNilKeepsIt() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        SharedPlayerManager.clearInMemorySessionSnapshot()

        await manager.didUpdateStreamMetadata("Evening Hymn")
        let evening = StreamProgramMetadata.from(rawICYMetadata: "Evening Hymn")
        let stamped = SharedPlayerManager.loadPersistedWidgetState()
        let stampedLanguage = stamped?.currentLanguage ?? ""
        XCTAssertFalse(stampedLanguage.isEmpty)
        XCTAssertEqual(stamped?.streamMetadata, evening)
        XCTAssertEqual(
            SharedPlayerManager.persistedStreamMetadata(matchingLanguage: stampedLanguage),
            evening
        )
        let otherLanguage = stampedLanguage == "de" ? "et" : "de"
        XCTAssertNil(
            SharedPlayerManager.persistedStreamMetadata(matchingLanguage: otherLanguage),
            "A different content language must not read the previous station's title"
        )

        await manager.saveCombinedWidgetState(language: otherLanguage)
        let cleared = SharedPlayerManager.loadPersistedWidgetState()
        XCTAssertEqual(cleared?.currentLanguage, otherLanguage)
        XCTAssertNil(
            cleared?.streamMetadata,
            "A language change must drop the session-snapshot program title"
        )
        XCTAssertNil(SharedPlayerManager.persistedStreamMetadata(matchingLanguage: stampedLanguage))
        XCTAssertNil(SharedPlayerManager.persistedStreamMetadata(matchingLanguage: otherLanguage))

        await manager.didUpdateStreamMetadata("Morning Prayer")
        let morning = StreamProgramMetadata.from(rawICYMetadata: "Morning Prayer")
        let afterMorning = SharedPlayerManager.loadPersistedWidgetState()
        XCTAssertEqual(afterMorning?.currentLanguage, otherLanguage)
        XCTAssertEqual(afterMorning?.streamMetadata, morning)

        SharedPlayerManager.updateInMemorySessionSnapshot(
            visualState: afterMorning?.visualState ?? .prePlay,
            language: otherLanguage,
            streamMetadata: nil
        )
        XCTAssertEqual(
            SharedPlayerManager.loadPersistedWidgetState()?.streamMetadata,
            morning,
            "A same-language nil write must keep the current program title"
        )
        XCTAssertEqual(
            SharedPlayerManager.persistedStreamMetadata(matchingLanguage: otherLanguage),
            morning
        )
    }

    /// Pause, switch to English, then Play must still accept later ICY for the lock-screen
    /// candidate. Playing fallback ``widgetLiveStreamFallback`` is what the card shows when
    /// ``ContentState/streamMetadata`` stays nil. This check covers actor title, snapshot
    /// language, and the same metadata inputs ``RadioLiveActivityManager/updateCurrentActivity()``
    /// reads. It does not show the lock-screen card.
    ///
    /// - SeeAlso: ``SharedPlayerManager/didUpdateStreamMetadata(_:)``,
    ///   ``SharedPlayerManager/persistStreamMetadataForWidgets()``,
    ///   ``SharedPlayerManager/persistedStreamMetadata(matchingLanguage:)``,
    ///   ``SharedPlayerManager/liveActivityLanguageCodeForContentPush()``,
    ///   ``SharedPlayerManager/saveCombinedWidgetState(language:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
    func testPausedSwitchToEnglishThenPlayKeepsLaterICYMetadata() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }

        let swedish = SharedPlayerManager.streamForLanguageCode("sv")
        let english = SharedPlayerManager.streamForLanguageCode("en")
        XCTAssertEqual(swedish.languageCode, "sv")
        XCTAssertEqual(english.languageCode, "en")

        await DirectStreamingPlayer.shared.switchToStream(swedish)
        await manager.saveCombinedWidgetState(language: "sv")
        await manager.setPlaying()
        await manager.didUpdateStreamMetadata("Swedish Hymn - Kantor")
        await manager.stop()

        await manager.stampStreamSwitchDestinationLanguage("en")
        await manager.saveCombinedWidgetState(language: "en")
        await DirectStreamingPlayer.shared.switchToStream(english)
        await manager.saveCombinedWidgetState(language: "en")
        await manager.clearSoftPauseMetadataStashForLanguageChange()
        await manager.clearStreamSwitchDestinationLanguageIfNotHolding()

        XCTAssertEqual(
            SharedPlayerManager.loadPersistedWidgetState()?.currentLanguage,
            "en",
            "Paused switch must stamp the English destination before Play"
        )
        let metadataAfterSwitch = await manager.currentStreamMetadata
        XCTAssertNil(
            metadataAfterSwitch,
            "Paused switch must drop the previous station title"
        )

        await manager.setUserIntentToPlay()
        await manager.setPlaying()

        let firstICY = "English Hymn - Cantor"
        await manager.didUpdateStreamMetadata(firstICY)
        let firstParsed = StreamProgramMetadata.from(rawICYMetadata: firstICY)
        let actorAfterFirst = await manager.currentStreamMetadata
        XCTAssertEqual(actorAfterFirst, firstParsed, "Actor must keep the new English program")

        let contentLanguage = await manager.liveActivityLanguageCodeForContentPush()
        XCTAssertEqual(contentLanguage, "en")
        let candidateAfterFirst = actorAfterFirst
            ?? SharedPlayerManager.persistedStreamMetadata(matchingLanguage: contentLanguage)
        XCTAssertEqual(
            candidateAfterFirst,
            firstParsed,
            "Live Activity candidate must carry the English program after Play"
        )
        XCTAssertEqual(
            SharedPlayerManager.loadPersistedWidgetState()?.currentLanguage,
            "en",
            "ICY persist must not rewrite the English snapshot back to the prior language"
        )
        XCTAssertEqual(
            SharedPlayerManager.persistedStreamMetadata(matchingLanguage: "en"),
            firstParsed
        )

        let laterICY = "Second English Hymn - Cantor"
        await manager.didUpdateStreamMetadata(laterICY)
        let laterParsed = StreamProgramMetadata.from(rawICYMetadata: laterICY)
        let actorAfterLater = await manager.currentStreamMetadata
        XCTAssertEqual(actorAfterLater, laterParsed, "A later track change must replace the program")
        let candidateAfterLater = actorAfterLater
            ?? SharedPlayerManager.persistedStreamMetadata(matchingLanguage: contentLanguage)
        XCTAssertEqual(
            candidateAfterLater,
            laterParsed,
            "Live Activity candidate must follow a later English track change"
        )
    }

    /// Production pause → lock-screen English chip → Play must keep later ICY on the
    /// Live Activity candidate. ``executeLiveActivityStreamSwitch`` is the lock-screen
    /// chip path; ``userRequestedPlay()`` waits until that paused switch finishes.
    /// ``DirectStreamingPlayer/selectedStream`` clears metadata on language change via
    /// an unstructured ``safeOnMetadataChange(metadata:)`` task, so this check yields
    /// after the first English title and then applies a later track change. Playing
    /// fallback ``widgetLiveStreamFallback`` is what the card shows when
    /// ``ContentState/streamMetadata`` stays nil. This check does not show the
    /// lock-screen card.
    ///
    /// - SeeAlso: ``WidgetIntentExecution/executeLiveActivityStreamSwitch(languageCode:)``,
    ///   ``SharedPlayerManager/userRequestedPlay()``,
    ///   ``SharedPlayerManager/didUpdateStreamMetadata(_:)``,
    ///   ``DirectStreamingPlayer/safeOnMetadataChange(metadata:)``,
    ///   ``SharedPlayerManager/liveActivityLanguageCodeForContentPush()``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
    func testPausedLiveActivitySwitchToEnglishThenPlayKeepsLaterICYMetadata() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }

        let swedish = SharedPlayerManager.streamForLanguageCode("sv")
        let english = SharedPlayerManager.streamForLanguageCode("en")
        XCTAssertEqual(swedish.languageCode, "sv")
        XCTAssertEqual(english.languageCode, "en")

        let coordinator: RadioPlayerCoordinator = await MainActor.run {
            let viewModel = PlayerViewModel()
            viewModel.selectedStreamIndex = SharedPlayerManager.indexForLanguageCode("sv")
            let coordinator = RadioPlayerCoordinator(
                backgroundImageController: BackgroundImageController(),
                streamingPlayer: DirectStreamingPlayer.shared
            )
            coordinator.viewModel = viewModel
            coordinator.selectedStreamIndex = viewModel.selectedStreamIndex
            return coordinator
        }

        await DirectStreamingPlayer.shared.setSelectedStreamModelOnly(to: swedish)
        await manager.saveCombinedWidgetState(language: "sv")
        await manager.setPlaying()
        await manager.didUpdateStreamMetadata("Swedish Hymn - Kantor")
        await manager.stop()

        let switched = await WidgetIntentExecution.executeLiveActivityStreamSwitch(
            languageCode: "en"
        )
        XCTAssertTrue(switched, "Lock-screen chip must resolve the English stream")
        XCTAssertEqual(
            SharedPlayerManager.loadPersistedWidgetState()?.currentLanguage,
            "en",
            "Paused lock-screen switch must persist the English destination before Play"
        )
        let metadataAfterSwitch = await manager.currentStreamMetadata
        XCTAssertNil(
            metadataAfterSwitch,
            "Paused lock-screen switch must drop the previous station title"
        )
        let engineAfterSwitch = await MainActor.run {
            DirectStreamingPlayer.shared.selectedStream.languageCode
        }
        XCTAssertEqual(engineAfterSwitch, "en")

        await manager.userRequestedPlay()

        let engineAfterPlay = await MainActor.run {
            DirectStreamingPlayer.shared.selectedStream.languageCode
        }
        XCTAssertEqual(
            engineAfterPlay,
            "en",
            "Play after a paused English switch must keep the English engine selection"
        )
        XCTAssertEqual(
            SharedPlayerManager.loadPersistedWidgetState()?.currentLanguage,
            "en",
            "Play must not rewrite the English snapshot back to Swedish"
        )

        let firstICY = "English Hymn - Cantor"
        await manager.didUpdateStreamMetadata(firstICY)
        await Task.yield()
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(300))

        let firstParsed = StreamProgramMetadata.from(rawICYMetadata: firstICY)
        let actorAfterFirst = await manager.currentStreamMetadata
        XCTAssertEqual(
            actorAfterFirst,
            firstParsed,
            "A late language-change metadata clear must not drop the first English program"
        )
        let contentLanguage = await manager.liveActivityLanguageCodeForContentPush()
        XCTAssertEqual(contentLanguage, "en")
        let candidateAfterFirst = actorAfterFirst
            ?? SharedPlayerManager.persistedStreamMetadata(matchingLanguage: contentLanguage)
        XCTAssertEqual(
            candidateAfterFirst,
            firstParsed,
            "Live Activity candidate must carry the English program after paused-switch Play"
        )
        XCTAssertEqual(
            SharedPlayerManager.persistedStreamMetadata(matchingLanguage: "en"),
            firstParsed
        )

        let laterICY = "Second English Hymn - Cantor"
        await manager.didUpdateStreamMetadata(laterICY)
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(150))
        let laterParsed = StreamProgramMetadata.from(rawICYMetadata: laterICY)
        let actorAfterLater = await manager.currentStreamMetadata
        XCTAssertEqual(
            actorAfterLater,
            laterParsed,
            "A later English track change must replace the program after paused-switch Play"
        )
        let candidateAfterLater = actorAfterLater
            ?? SharedPlayerManager.persistedStreamMetadata(matchingLanguage: contentLanguage)
        XCTAssertEqual(
            candidateAfterLater,
            laterParsed,
            "Live Activity candidate must follow a later English track change"
        )
        _ = coordinator
    }

    /// Paused lock-screen English switch with no in-process chrome owner must still keep
    /// later ICY on the Live Activity candidate. Destination snapshot language is written
    /// by ``WidgetIntentExecution/executeInProcessStreamSwitch(targetStream:)`` even when
    /// ``RadioPlayerCoordinator/syncInProcessLanguageChromeIfPresent(for:isAttaching:)``
    /// no-ops. ``setUserIntentToPlay()`` and Play alignment must not re-apply a leftover
    /// Swedish snapshot after that completed switch. Playing fallback
    /// ``widgetLiveStreamFallback`` is what the card shows when
    /// ``ContentState/streamMetadata`` stays nil. This check does not show the lock-screen
    /// card and does not attach a real item under UITestMode.
    ///
    /// - SeeAlso: ``WidgetIntentExecution/executeLiveActivityStreamSwitch(languageCode:)``,
    ///   ``RadioPlayerCoordinator/inProcessLanguageChromeOwner``,
    ///   ``SharedPlayerManager/userRequestedPlay()``,
    ///   ``SharedPlayerManager/didUpdateStreamMetadata(_:)``,
    ///   ``SharedPlayerManager/liveActivityLanguageCodeForContentPush()``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
    func testPausedLiveActivitySwitchWithoutChromeOwnerKeepsEnglishAndLaterICY() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }

        let previousOwner = await MainActor.run {
            RadioPlayerCoordinator.inProcessLanguageChromeOwner
        }
        await MainActor.run {
            RadioPlayerCoordinator.inProcessLanguageChromeOwner = nil
        }

        let swedish = SharedPlayerManager.streamForLanguageCode("sv")
        let english = SharedPlayerManager.streamForLanguageCode("en")
        XCTAssertEqual(swedish.languageCode, "sv")
        XCTAssertEqual(english.languageCode, "en")

        await DirectStreamingPlayer.shared.setSelectedStreamModelOnly(to: swedish)
        await manager.saveCombinedWidgetState(language: "sv")
        await manager.setPlaying()
        await manager.didUpdateStreamMetadata("Swedish Hymn - Kantor")
        await manager.stop()

        let attachedAfterPause = await MainActor.run {
            DirectStreamingPlayer.shared.attachedItemLanguageCode
        }
        XCTAssertNil(
            attachedAfterPause,
            "User pause hard-tears the item binding before the paused English switch"
        )

        let switched = await WidgetIntentExecution.executeLiveActivityStreamSwitch(
            languageCode: "en"
        )
        XCTAssertTrue(switched, "Lock-screen chip must resolve the English stream")
        let snapshotAfterSwitch = SharedPlayerManager.loadPersistedWidgetState()?.currentLanguage
        let engineAfterSwitch = await MainActor.run {
            DirectStreamingPlayer.shared.selectedStream.languageCode
        }
        XCTAssertEqual(engineAfterSwitch, "en")
        let attachedAfterSwitch = await MainActor.run {
            DirectStreamingPlayer.shared.attachedItemLanguageCode
        }
        XCTAssertNil(
            attachedAfterSwitch,
            "Paused switch must leave no attached item for Play to reuse"
        )
        let metadataAfterSwitch = await manager.currentStreamMetadata
        XCTAssertNil(
            metadataAfterSwitch,
            "Paused lock-screen switch must drop the previous station title"
        )

        await manager.userRequestedPlay()

        let engineAfterPlay = await MainActor.run {
            DirectStreamingPlayer.shared.selectedStream.languageCode
        }
        XCTAssertEqual(
            engineAfterPlay,
            "en",
            "Play after a paused English switch must keep English even without a chrome owner (snapshot was \(snapshotAfterSwitch ?? "nil"))"
        )
        XCTAssertEqual(
            SharedPlayerManager.loadPersistedWidgetState()?.currentLanguage,
            "en",
            "Play must not rewrite the snapshot back to Swedish when chrome owner is nil (snapshot after switch was \(snapshotAfterSwitch ?? "nil"))"
        )

        let firstICY = "English Hymn - Cantor"
        await manager.didUpdateStreamMetadata(firstICY)
        await Task.yield()
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(300))

        let firstParsed = StreamProgramMetadata.from(rawICYMetadata: firstICY)
        let actorAfterFirst = await manager.currentStreamMetadata
        XCTAssertEqual(
            actorAfterFirst,
            firstParsed,
            "Actor must keep the first English program without a chrome owner"
        )
        let contentLanguage = await manager.liveActivityLanguageCodeForContentPush()
        XCTAssertEqual(contentLanguage, "en")
        let candidateAfterFirst = actorAfterFirst
            ?? SharedPlayerManager.persistedStreamMetadata(matchingLanguage: contentLanguage)
        XCTAssertEqual(
            candidateAfterFirst,
            firstParsed,
            "Live Activity candidate must carry the English program after paused-switch Play without a chrome owner"
        )

        let laterICY = "Second English Hymn - Cantor"
        await manager.didUpdateStreamMetadata(laterICY)
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(150))
        let laterParsed = StreamProgramMetadata.from(rawICYMetadata: laterICY)
        let actorAfterLater = await manager.currentStreamMetadata
        XCTAssertEqual(
            actorAfterLater,
            laterParsed,
            "A later English track change must replace the program without a chrome owner"
        )
        let candidateAfterLater = actorAfterLater
            ?? SharedPlayerManager.persistedStreamMetadata(matchingLanguage: contentLanguage)
        XCTAssertEqual(
            candidateAfterLater,
            laterParsed,
            "Live Activity candidate must follow a later English track change without a chrome owner"
        )

        await MainActor.run {
            RadioPlayerCoordinator.inProcessLanguageChromeOwner = previousOwner
        }
    }

    /// Paused lock-screen English switch after the home-widget write gate closes must still
    /// keep English on Play. A leftover Swedish session snapshot can survive the true→false
    /// gate edge. Destination ``saveCombinedWidgetState(language:)`` then advances that
    /// leftover in-memory language to English without App Group writes, so
    /// ``setUserIntentToPlay()`` cannot re-apply Swedish onto ``selectedStream``.
    /// Playing fallback ``widgetLiveStreamFallback`` is what the card shows when
    /// ``ContentState/streamMetadata`` stays nil. This check does not show the lock-screen
    /// card and does not attach a real item under UITestMode.
    ///
    /// - SeeAlso: ``WidgetIntentExecution/executeLiveActivityStreamSwitch(languageCode:)``,
    ///   ``WidgetRefreshManager/setHasActiveLutheranWidgets(_:)``,
    ///   ``SharedPlayerManager/userRequestedPlay()``,
    ///   ``SharedPlayerManager/didUpdateStreamMetadata(_:)``,
    ///   ``SharedPlayerManager/saveCombinedWidgetState(language:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
    func testPausedLiveActivitySwitchAfterPrivacyGateClosedKeepsEnglishAndLaterICY() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }

        let swedish = SharedPlayerManager.streamForLanguageCode("sv")
        let english = SharedPlayerManager.streamForLanguageCode("en")
        XCTAssertEqual(swedish.languageCode, "sv")
        XCTAssertEqual(english.languageCode, "en")

        let coordinator: RadioPlayerCoordinator = await MainActor.run {
            let viewModel = PlayerViewModel()
            viewModel.selectedStreamIndex = SharedPlayerManager.indexForLanguageCode("sv")
            let coordinator = RadioPlayerCoordinator(
                backgroundImageController: BackgroundImageController(),
                streamingPlayer: DirectStreamingPlayer.shared
            )
            coordinator.viewModel = viewModel
            coordinator.selectedStreamIndex = viewModel.selectedStreamIndex
            return coordinator
        }

        await DirectStreamingPlayer.shared.setSelectedStreamModelOnly(to: swedish)
        await manager.saveCombinedWidgetState(language: "sv")
        await manager.setPlaying()
        await manager.didUpdateStreamMetadata("Swedish Hymn - Kantor")
        await manager.stop()

        XCTAssertEqual(
            SharedPlayerManager.loadPersistedWidgetState()?.currentLanguage,
            "sv",
            "Swedish pause must leave a session snapshot before the privacy gate closes"
        )

        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(false)
        }
        XCTAssertEqual(
            SharedPlayerManager.loadPersistedWidgetState()?.currentLanguage,
            "sv",
            "Closing the home-widget gate must not be assumed to drop the in-memory session snapshot"
        )

        let switched = await WidgetIntentExecution.executeLiveActivityStreamSwitch(
            languageCode: "en"
        )
        XCTAssertTrue(switched, "Lock-screen chip must resolve the English stream")
        let snapshotAfterSwitch = SharedPlayerManager.loadPersistedWidgetState()?.currentLanguage
        let engineAfterSwitch = await MainActor.run {
            DirectStreamingPlayer.shared.selectedStream.languageCode
        }
        XCTAssertEqual(engineAfterSwitch, "en")
        let metadataAfterSwitch = await manager.currentStreamMetadata
        XCTAssertNil(
            metadataAfterSwitch,
            "Paused lock-screen switch must drop the previous station title"
        )

        await manager.userRequestedPlay()

        let engineAfterPlay = await MainActor.run {
            DirectStreamingPlayer.shared.selectedStream.languageCode
        }
        XCTAssertEqual(
            engineAfterPlay,
            "en",
            "Play after a paused English switch must keep English when the home-widget gate is closed (snapshot was \(snapshotAfterSwitch ?? "nil"))"
        )

        let firstICY = "English Hymn - Cantor"
        await manager.didUpdateStreamMetadata(firstICY)
        await Task.yield()
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(300))

        let firstParsed = StreamProgramMetadata.from(rawICYMetadata: firstICY)
        let actorAfterFirst = await manager.currentStreamMetadata
        XCTAssertEqual(
            actorAfterFirst,
            firstParsed,
            "Actor must keep the first English program after a closed home-widget gate"
        )
        let contentLanguage = await manager.liveActivityLanguageCodeForContentPush()
        XCTAssertEqual(contentLanguage, "en")
        let candidateAfterFirst = actorAfterFirst
            ?? SharedPlayerManager.persistedStreamMetadata(matchingLanguage: contentLanguage)
        XCTAssertEqual(
            candidateAfterFirst,
            firstParsed,
            "Live Activity candidate must carry the English program after paused-switch Play with the home-widget gate closed"
        )

        let laterICY = "Second English Hymn - Cantor"
        await manager.didUpdateStreamMetadata(laterICY)
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(150))
        let laterParsed = StreamProgramMetadata.from(rawICYMetadata: laterICY)
        let actorAfterLater = await manager.currentStreamMetadata
        XCTAssertEqual(
            actorAfterLater,
            laterParsed,
            "A later English track change must replace the program after a closed home-widget gate"
        )
        let candidateAfterLater = actorAfterLater
            ?? SharedPlayerManager.persistedStreamMetadata(matchingLanguage: contentLanguage)
        XCTAssertEqual(
            candidateAfterLater,
            laterParsed,
            "Live Activity candidate must follow a later English track change with the home-widget gate closed"
        )

        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        _ = coordinator
    }

    /// Live Activity-only session: home-widget writes stay suppressed and no session snapshot
    /// exists. Paused English switch then Play must keep English, and later simulated ICY
    /// must still reach the actor and Live Activity candidate. Playing fallback
    /// ``widgetLiveStreamFallback`` is what the card shows when ``ContentState/streamMetadata``
    /// stays nil. This check does not show the lock-screen card and does not attach a real
    /// item under UITestMode.
    ///
    /// - SeeAlso: ``WidgetIntentExecution/executeLiveActivityStreamSwitch(languageCode:)``,
    ///   ``WidgetRefreshManager/setHasActiveLutheranWidgets(_:)``,
    ///   ``SharedPlayerManager/userRequestedPlay()``,
    ///   ``SharedPlayerManager/didUpdateStreamMetadata(_:)``,
    ///   ``SharedPlayerManager/loadPersistedWidgetState()``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
    func testPausedLiveActivitySwitchWithoutHomeWidgetsKeepsEnglishAndLaterICY() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(false)
        }
        SharedPlayerManager.clearInMemorySessionSnapshot()

        let swedish = SharedPlayerManager.streamForLanguageCode("sv")
        let english = SharedPlayerManager.streamForLanguageCode("en")
        XCTAssertEqual(swedish.languageCode, "sv")
        XCTAssertEqual(english.languageCode, "en")

        let coordinator: RadioPlayerCoordinator = await MainActor.run {
            let viewModel = PlayerViewModel()
            viewModel.selectedStreamIndex = SharedPlayerManager.indexForLanguageCode("sv")
            let coordinator = RadioPlayerCoordinator(
                backgroundImageController: BackgroundImageController(),
                streamingPlayer: DirectStreamingPlayer.shared
            )
            coordinator.viewModel = viewModel
            coordinator.selectedStreamIndex = viewModel.selectedStreamIndex
            return coordinator
        }

        await DirectStreamingPlayer.shared.setSelectedStreamModelOnly(to: swedish)
        await manager.setPlaying()
        await manager.didUpdateStreamMetadata("Swedish Hymn - Kantor")
        await manager.stop()

        XCTAssertNil(
            SharedPlayerManager.loadPersistedWidgetState(),
            "A Live Activity-only session must not invent a home-widget snapshot"
        )

        let switched = await WidgetIntentExecution.executeLiveActivityStreamSwitch(
            languageCode: "en"
        )
        XCTAssertTrue(switched, "Lock-screen chip must resolve the English stream")
        XCTAssertNil(
            SharedPlayerManager.loadPersistedWidgetState(),
            "Paused switch with the home-widget gate closed must not open snapshot writes"
        )
        let engineAfterSwitch = await MainActor.run {
            DirectStreamingPlayer.shared.selectedStream.languageCode
        }
        XCTAssertEqual(engineAfterSwitch, "en")

        await manager.userRequestedPlay()

        let engineAfterPlay = await MainActor.run {
            DirectStreamingPlayer.shared.selectedStream.languageCode
        }
        XCTAssertEqual(
            engineAfterPlay,
            "en",
            "Play after a paused English switch must keep English when no session snapshot exists"
        )
        let contentLanguageAfterPlay = await manager.liveActivityLanguageCodeForContentPush()
        XCTAssertEqual(
            contentLanguageAfterPlay,
            "en",
            "Live Activity language must follow the English engine when no snapshot exists"
        )

        let firstICY = "English Hymn - Cantor"
        await manager.didUpdateStreamMetadata(firstICY)
        await Task.yield()
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(300))

        let firstParsed = StreamProgramMetadata.from(rawICYMetadata: firstICY)
        let actorAfterFirst = await manager.currentStreamMetadata
        XCTAssertEqual(
            actorAfterFirst,
            firstParsed,
            "Actor must keep the first English program in a Live Activity-only session"
        )
        let contentLanguage = await manager.liveActivityLanguageCodeForContentPush()
        let candidateAfterFirst = actorAfterFirst
            ?? SharedPlayerManager.persistedStreamMetadata(matchingLanguage: contentLanguage)
        XCTAssertEqual(
            candidateAfterFirst,
            firstParsed,
            "Live Activity candidate must carry the English program in a Live Activity-only session"
        )

        let laterICY = "Second English Hymn - Cantor"
        await manager.didUpdateStreamMetadata(laterICY)
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(150))
        let laterParsed = StreamProgramMetadata.from(rawICYMetadata: laterICY)
        let actorAfterLater = await manager.currentStreamMetadata
        XCTAssertEqual(
            actorAfterLater,
            laterParsed,
            "A later English track change must replace the program in a Live Activity-only session"
        )
        let candidateAfterLater = actorAfterLater
            ?? SharedPlayerManager.persistedStreamMetadata(matchingLanguage: contentLanguage)
        XCTAssertEqual(
            candidateAfterLater,
            laterParsed,
            "Live Activity candidate must follow a later English track change in a Live Activity-only session"
        )

        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        _ = coordinator
    }

    /// Protects privacy write suppression for program metadata: while ``hasActiveWidgets`` is
    /// false, ICY still mutates in-memory SSOT / Live Activity path but must **not** write the
    /// privacy-gated home-widget App Group program-metadata mirror.
    ///
    /// - SeeAlso: ``SharedPlayerManager/persistStreamMetadataForWidgets()``,
    ///   ``SharedPlayerManager/persistHomeWidgetStreamMetadataMirror(_:)``,
    ///   ``SharedPlayerManager/loadHomeWidgetStreamMetadataMirror()``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
    func testPersistStreamMetadataSuppressedWhilePrivacyGateClosed() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(false)
        }
        SharedPlayerManager.clearHomeWidgetStreamMetadataMirror()

        let icyTitle = "Privacy Gate Speaker - Quiet Psalm"
        await manager.didUpdateStreamMetadata(icyTitle)

        let inMemory = await manager.currentStreamMetadata
        XCTAssertEqual(
            inMemory,
            StreamProgramMetadata.from(rawICYMetadata: icyTitle),
            "In-memory ICY SSOT must update even when home writes are suppressed"
        )
        XCTAssertNil(
            SharedPlayerManager.loadHomeWidgetStreamMetadataMirror(),
            "App Group program-metadata mirror must not write while the privacy gate is closed"
        )
    }

    /// Protects privacy→write handoff: ICY that arrived under write suppression is re-stamped into
    /// the session snapshot + App Group mirror when the home-widget gate opens, so extension
    /// Providers can show live program chrome without waiting for a *new* ICY payload (identical
    /// raw ICY is a no-op in ``didUpdateStreamMetadata(_:)``).
    ///
    /// - SeeAlso: ``SharedPlayerManager/restampHomeWidgetProgramMetadataAfterPrivacyGateOpenIfNeeded()``,
    ///   ``WidgetRefreshManager/setHasActiveLutheranWidgets(_:)``,
    ///   ``WidgetProviderSnapshotResolver/resolveFromSnapshot()``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
    func testPrivacyGateOpenRestampsInMemoryProgramMetadataForHomeWidgets() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(false)
        }
        SharedPlayerManager.clearHomeWidgetStreamMetadataMirror()
        SharedPlayerManager.clearInMemorySessionSnapshot()

        let icyTitle = "Handoff Speaker - Living Waters"
        let expected = StreamProgramMetadata.from(rawICYMetadata: icyTitle)
        await manager.didUpdateStreamMetadata(icyTitle)
        XCTAssertNil(SharedPlayerManager.loadHomeWidgetStreamMetadataMirror())

        // Open gate (false → true) and await the scheduled re-stamp Task.
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        // Allow the hop from setHasActiveLutheranWidgets → actor restamp to complete.
        for _ in 0..<10 {
            if SharedPlayerManager.loadHomeWidgetStreamMetadataMirror() != nil { break }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(50))
        }

        XCTAssertEqual(
            SharedPlayerManager.loadHomeWidgetStreamMetadataMirror(),
            expected,
            "Privacy gate open must re-stamp in-memory ICY into the App Group program-metadata mirror"
        )
        let fields = WidgetProviderSnapshotResolver.resolveFromSnapshot()
        XCTAssertEqual(
            fields.streamMetadata,
            expected,
            "Provider resolve must surface re-stamped program metadata for home chrome"
        )
        let display = widgetNowPlayingDisplayModel(
            visualState: .playing,
            streamMetadata: fields.streamMetadata,
            languageName: "English"
        )
        XCTAssertEqual(display.programTitle, expected?.programTitle)
        XCTAssertTrue(display.speakerVisible)
    }

    /// Protects the gate-close residual clear: closing ``hasActiveWidgets`` drops the program-
    /// metadata mirror so residual program titles do not linger without home widgets.
    ///
    /// - SeeAlso: ``WidgetRefreshManager/setHasActiveLutheranWidgets(_:)``,
    ///   ``SharedPlayerManager/clearHomeWidgetStreamMetadataMirror()``.
    func testPrivacyGateCloseClearsHomeWidgetProgramMetadataMirror() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        let icyTitle = "Close Gate - Residual Check"
        await manager.didUpdateStreamMetadata(icyTitle)
        XCTAssertNotNil(SharedPlayerManager.loadHomeWidgetStreamMetadataMirror())

        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(false)
        }
        XCTAssertNil(
            SharedPlayerManager.loadHomeWidgetStreamMetadataMirror(),
            "Closing the privacy gate must clear the home program-metadata mirror"
        )
    }

    // MARK: - Home live chrome App Group mirror (privacy-gated)

    /// Protects privacy write suppression for live home chrome: while ``hasActiveWidgets`` is
    /// false, the main-app path must **not** write ``homeWidgetLiveChrome``.
    ///
    /// - SeeAlso: ``SharedPlayerManager/persistHomeWidgetLiveChromeMirror(_:)``,
    ///   ``SharedPlayerManager/loadHomeWidgetLiveChromeMirror()``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§7, §10.1).
    func testPersistHomeWidgetLiveChromeSuppressedWhilePrivacyGateClosed() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(false)
        }
        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()

        let chrome = HomeWidgetLiveChrome(
            visualState: .playing,
            currentLanguage: "fi",
            hasError: false,
            updatedAt: Date().timeIntervalSince1970,
            stampReason: "testGateClosed"
        )
        SharedPlayerManager.persistHomeWidgetLiveChromeMirror(chrome)

        XCTAssertNil(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror(),
            "App Group live-chrome mirror must not write while the privacy gate is closed on main"
        )
    }

    /// Protects widget-process bypass: extension intent proof may stamp live chrome even when
    /// the main-app ``hasActiveWidgets`` flag is closed.
    ///
    /// - SeeAlso: ``SharedPlayerManager/_test_setSimulateWidgetProcessContext(_:)``,
    ///   ``SharedPlayerManager/persistHomeWidgetLiveChromeMirror(_:)``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§5.1 rank 3).
    func testPersistHomeWidgetLiveChromeAllowedUnderWidgetProcessBypass() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(false)
        }
        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()
        SharedPlayerManager._test_setSimulateWidgetProcessContext(true)
        defer { SharedPlayerManager._test_setSimulateWidgetProcessContext(false) }

        let chrome = HomeWidgetLiveChrome(
            visualState: .userPaused,
            currentLanguage: "sv",
            hasError: false,
            updatedAt: Date().timeIntervalSince1970,
            stampReason: "testWidgetBypass"
        )
        SharedPlayerManager.persistHomeWidgetLiveChromeMirror(chrome)

        let loaded = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()
        XCTAssertEqual(loaded?.visualState, .userPaused)
        XCTAssertEqual(loaded?.currentLanguage, "sv")
        XCTAssertEqual(loaded?.hasError, false)
    }

    /// Protects load hygiene: missing key, corrupt payload, and unknown visual tokens yield `nil`
    /// (safe factory path), never a crash or invented visual.
    ///
    /// - SeeAlso: ``SharedPlayerManager/loadHomeWidgetLiveChromeMirror()``,
    ///   ``HomeWidgetLiveChrome/playerVisualState(fromStableToken:)``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§3 encoding notes).
    func testLoadHomeWidgetLiveChromeMirrorMissingOrInvalidReturnsNil() async {
        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()
        XCTAssertNil(SharedPlayerManager.loadHomeWidgetLiveChromeMirror())

        guard let defaults = UserDefaults(suiteName: "group.radio.lutheran.shared") else {
            XCTFail("App Group UserDefaults unavailable")
            return
        }

        defaults.set(Data([0x00, 0x01, 0x02]), forKey: SharedPlayerManager.homeWidgetLiveChromeAppGroupKey)
        XCTAssertNil(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror(),
            "Corrupt JSON must treat the mirror as absent"
        )

        let unknownTokenJSON = """
        {"visualState":"notARealVisual","currentLanguage":"en","hasError":false,"updatedAt":1.0}
        """
        defaults.set(Data(unknownTokenJSON.utf8), forKey: SharedPlayerManager.homeWidgetLiveChromeAppGroupKey)
        XCTAssertNil(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror(),
            "Unknown visual token must treat the mirror as absent"
        )

        let emptyLanguageJSON = """
        {"visualState":"playing","currentLanguage":"","hasError":false,"updatedAt":1.0}
        """
        defaults.set(Data(emptyLanguageJSON.utf8), forKey: SharedPlayerManager.homeWidgetLiveChromeAppGroupKey)
        XCTAssertNil(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror(),
            "Empty language must treat the mirror as absent"
        )

        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()
    }

    /// Protects clear helper + gate-close residual path for live chrome.
    ///
    /// - SeeAlso: ``SharedPlayerManager/clearHomeWidgetLiveChromeMirror()``,
    ///   ``WidgetRefreshManager/setHasActiveLutheranWidgets(_:)``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§7).
    func testClearHomeWidgetLiveChromeMirrorRemovesKeyAndGateCloseClears() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        SharedPlayerManager.persistHomeWidgetLiveChromeMirror(
            HomeWidgetLiveChrome(
                visualState: .prePlay,
                currentLanguage: "en",
                hasError: false,
                updatedAt: Date().timeIntervalSince1970
            )
        )
        XCTAssertNotNil(SharedPlayerManager.loadHomeWidgetLiveChromeMirror())

        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()
        XCTAssertNil(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror(),
            "clearHomeWidgetLiveChromeMirror must remove the App Group key"
        )

        SharedPlayerManager.persistHomeWidgetLiveChromeMirror(
            HomeWidgetLiveChrome(
                visualState: .playing,
                currentLanguage: "fi",
                hasError: false,
                updatedAt: Date().timeIntervalSince1970
            )
        )
        XCTAssertNotNil(SharedPlayerManager.loadHomeWidgetLiveChromeMirror())

        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(false)
        }
        XCTAssertNil(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror(),
            "Closing the privacy gate (true→false edge) must clear the home live-chrome mirror"
        )
    }

    /// Protects residual-clear edge semantics: re-asserting a closed privacy gate must **not**
    /// wipe live chrome (or program-metadata) that extension intent paths stamped under
    /// widget-process bypass while main WidgetCenter still reports no configs.
    ///
    /// **Invariant protected:** ``WidgetRefreshManager/setHasActiveLutheranWidgets(_:)`` clears
    /// residual mirrors only on the true→false transition, not on every `false` call. Write
    /// suppression while the gate is closed remains in force for the main-app path.
    ///
    /// - SeeAlso: ``WidgetRefreshManager/setHasActiveLutheranWidgets(_:)``,
    ///   ``SharedPlayerManager/persistHomeWidgetLiveChromeMirror(_:)``,
    ///   ``SharedPlayerManager/_test_setSimulateWidgetProcessContext(_:)``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§7).
    func testReassertingPrivacyGateClosedDoesNotClearLiveChromeOrMetadataMirrors() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(false)
        }
        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()
        SharedPlayerManager.clearHomeWidgetStreamMetadataMirror()

        // Extension-style stamp while main gate is closed (widget-process bypass).
        SharedPlayerManager._test_setSimulateWidgetProcessContext(true)
        defer { SharedPlayerManager._test_setSimulateWidgetProcessContext(false) }

        SharedPlayerManager.persistHomeWidgetLiveChromeMirror(
            HomeWidgetLiveChrome(
                visualState: .playing,
                currentLanguage: "sv",
                hasError: false,
                updatedAt: Date().timeIntervalSince1970,
                stampReason: "extensionOptimisticWhileMainGateClosed"
            )
        )
        SharedPlayerManager.persistHomeWidgetStreamMetadataMirror(
            StreamProgramMetadata(programTitle: "Edge Residual Check", speaker: nil)
        )
        XCTAssertNotNil(SharedPlayerManager.loadHomeWidgetLiveChromeMirror())
        XCTAssertNotNil(SharedPlayerManager.loadHomeWidgetStreamMetadataMirror())

        // Main process repeatedly re-detects configs:0 → set(false) while already false.
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(false)
            WidgetRefreshManager.setHasActiveLutheranWidgets(false)
        }

        XCTAssertEqual(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror()?.visualState,
            .playing,
            "Re-asserting closed privacy gate must not wipe extension-stamped live chrome"
        )
        XCTAssertEqual(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror()?.currentLanguage,
            "sv"
        )
        XCTAssertEqual(
            SharedPlayerManager.loadHomeWidgetStreamMetadataMirror()?.programTitle,
            "Edge Residual Check",
            "Re-asserting closed privacy gate must not wipe extension-stamped program metadata"
        )

        // true→false still clears once the gate actually opens then closes.
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
            WidgetRefreshManager.setHasActiveLutheranWidgets(false)
        }
        XCTAssertNil(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror(),
            "true→false edge must still clear live chrome"
        )
        XCTAssertNil(
            SharedPlayerManager.loadHomeWidgetStreamMetadataMirror(),
            "true→false edge must still clear program-metadata mirror"
        )
    }

    /// Protects JSON round-trip for common presentation visuals via privacy-open persist/load.
    ///
    /// - SeeAlso: ``HomeWidgetLiveChrome``, ``SharedPlayerManager/persistHomeWidgetLiveChromeMirror(_:)``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§10.1).
    func testHomeWidgetLiveChromeRoundTripCommonVisuals() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        defer {
            SharedPlayerManager.clearHomeWidgetLiveChromeMirror()
        }

        let cases: [PlayerVisualState] = [.prePlay, .playing, .userPaused]
        for visual in cases {
            let chrome = HomeWidgetLiveChrome(
                visualState: visual,
                currentLanguage: "nb",
                hasError: visual == .prePlay,
                updatedAt: 1_700_000_000,
                stampReason: "roundTrip"
            )
            SharedPlayerManager.persistHomeWidgetLiveChromeMirror(chrome)
            let loaded = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()
            XCTAssertEqual(loaded?.visualState, visual, "Round-trip visual for \(visual)")
            XCTAssertEqual(loaded?.currentLanguage, "nb")
            XCTAssertEqual(loaded?.hasError, visual == .prePlay)
            XCTAssertEqual(loaded?.updatedAt, 1_700_000_000)
            XCTAssertEqual(loaded?.stampReason, "roundTrip")
        }
    }

    /// Protects privacy clear removing live chrome in the same transaction class as metadata.
    ///
    /// - SeeAlso: ``SharedPlayerManager/removeAllLocalPlaybackKeys()``,
    ///   ``SharedPlayerManager/clearHomeWidgetLiveChromeMirror()``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§7.2).
    func testRemoveAllLocalPlaybackKeysClearsHomeWidgetLiveChromeMirror() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        SharedPlayerManager.persistHomeWidgetLiveChromeMirror(
            HomeWidgetLiveChrome(
                visualState: .playing,
                currentLanguage: "de",
                hasError: false,
                updatedAt: Date().timeIntervalSince1970
            )
        )
        XCTAssertNotNil(SharedPlayerManager.loadHomeWidgetLiveChromeMirror())

        SharedPlayerManager.removeAllLocalPlaybackKeys()

        XCTAssertNil(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror(),
            "Privacy clear must remove homeWidgetLiveChrome"
        )
    }

    // MARK: - Home live chrome main-app stamp call sites (PR2)

    /// Protects early sticky pause honesty: privacy-open sticky lock projects ``.userPaused``
    /// into ``homeWidgetLiveChrome`` via ``persistEarlyStickyUserPausedSnapshotIfPrivacyAllows()``
    /// (before soft silence / deferred ``saveCurrentState()``).
    ///
    /// - SeeAlso: ``SharedPlayerManager/persistEarlyStickyUserPausedSnapshotIfPrivacyAllows()``,
    ///   ``SharedPlayerManager/stampHomeWidgetLiveChromeFromSession(visualState:language:hasError:reason:)``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§5.2 sticky pause).
    func testEarlyStickyUserPausedStampsHomeWidgetLiveChromeWhenGateOpen() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()
        SharedPlayerManager.clearInMemorySessionSnapshot()

        // Establish prior session language so sticky projection is deterministic.
        SharedPlayerManager.persistWidgetSnapshot(visualState: .playing, language: "fi")
        await manager.setUserPaused()
        // Early sticky runs inside setUserPaused before deferred save; mirror must already be pause.
        let chrome = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()
        XCTAssertEqual(
            chrome?.visualState,
            .userPaused,
            "Early sticky pause must stamp .userPaused live chrome while the privacy gate is open"
        )
        XCTAssertEqual(chrome?.currentLanguage, "fi")
        XCTAssertEqual(chrome?.hasError, false)
    }

    /// Protects authoritative ``setPlaying()`` projection: gate open → mirror ``.playing``.
    ///
    /// - SeeAlso: ``SharedPlayerManager/setPlaying()``,
    ///   ``SharedPlayerManager/savePersistedWidgetState(visualState:language:streamMetadata:hasError:)``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§5.2 setPlaying).
    func testSetPlayingStampsHomeWidgetLiveChromeWhenGateOpen() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()
        SharedPlayerManager.persistWidgetSnapshot(visualState: .userPaused, language: "sv")

        await manager.setPlaying()

        let chrome = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()
        XCTAssertEqual(
            chrome?.visualState,
            .playing,
            "setPlaying must project .playing into homeWidgetLiveChrome when the gate is open"
        )
        XCTAssertFalse(chrome?.currentLanguage.isEmpty ?? true)
        XCTAssertEqual(chrome?.hasError, false)
    }

    /// Protects write suppression: sticky / setPlaying paths must not write live chrome while
    /// ``hasActiveWidgets`` is false on the main app.
    ///
    /// - SeeAlso: ``SharedPlayerManager/persistEarlyStickyUserPausedSnapshotIfPrivacyAllows()``,
    ///   ``SharedPlayerManager/setPlaying()``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§7).
    func testHomeWidgetLiveChromeStampSuppressedWhilePrivacyGateClosed() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(false)
        }
        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()

        await manager.setUserPaused()
        XCTAssertNil(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror(),
            "Sticky pause must not stamp live chrome while the privacy gate is closed"
        )

        await manager.setPlaying()
        XCTAssertNil(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror(),
            "setPlaying must not stamp live chrome while the privacy gate is closed"
        )
    }

    /// Protects stream-switch hold honesty: active-intent Connecting projects ``.prePlay`` +
    /// destination language (never mid-hold ``.playing``).
    ///
    /// - SeeAlso: ``SharedPlayerManager/resetToPrePlayForNewStream(preserveActiveSleepTimer:connectingLanguageCode:)``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§5.2 switch hold, §9).
    func testStreamSwitchHoldStampsPrePlayPlusDestinationLanguageLiveChrome() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()
        SharedPlayerManager.persistWidgetSnapshot(visualState: .playing, language: "en")
        await manager.setPlaying()

        await manager.resetToPrePlayForNewStream(connectingLanguageCode: "de")

        let chrome = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()
        XCTAssertEqual(
            chrome?.visualState,
            .prePlay,
            "Switch hold must stamp Connecting (.prePlay), never invent .playing mid-hold"
        )
        XCTAssertEqual(
            chrome?.currentLanguage,
            "de",
            "Switch hold must project destination language into live chrome"
        )
        XCTAssertEqual(chrome?.hasError, false)
    }

    /// Protects paused stream switch: destination language with sticky ``.userPaused`` (no Connecting).
    ///
    /// - SeeAlso: ``SharedPlayerManager/saveCombinedWidgetState(language:)``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§5.2 paused switch).
    func testPausedStreamSwitchStampsUserPausedPlusDestinationLanguageLiveChrome() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()
        SharedPlayerManager.persistWidgetSnapshot(visualState: .userPaused, language: "en")
        await manager.setUserPaused()

        await manager.saveCombinedWidgetState(language: "et")

        let chrome = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()
        XCTAssertEqual(chrome?.visualState, .userPaused)
        XCTAssertEqual(chrome?.currentLanguage, "et")
        XCTAssertEqual(chrome?.hasError, false)
    }

    /// Protects soft-resume honesty: product skip policy retains sticky visual; live chrome must
    /// not invent Connecting when ``canSoftResumeSameStream`` is true. Pure policy + stamp projection.
    ///
    /// Under UITestMode the engine rarely reports soft-resume eligibility, so this gates the
    /// pure decision and verifies that holding ``.userPaused`` through save leaves the mirror
    /// at pause until authoritative ``setPlaying()``.
    ///
    /// - SeeAlso: ``PlaybackPlayDecision/shouldApplyConnectingPrePlayChrome(visualState:isActivePlaybackIntent:canSoftResumeSameStream:)``,
    ///   ``SharedPlayerManager/stampHomeWidgetLiveChromeFromSession(visualState:language:hasError:reason:)``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§9 soft-resume).
    func testSoftResumeSkipPolicyDoesNotStampFalseConnectingLiveChrome() async {
        // Pure product policy: soft-resume eligible → no Connecting chrome mutation.
        XCTAssertFalse(
            PlaybackPlayDecision.shouldApplyConnectingPrePlayChrome(
                visualState: .userPaused,
                isActivePlaybackIntent: true,
                canSoftResumeSameStream: true
            ),
            "Soft-resume eligible play must not apply Connecting (.prePlay) chrome"
        )
        XCTAssertTrue(
            PlaybackPlayDecision.shouldApplyConnectingPrePlayChrome(
                visualState: .userPaused,
                isActivePlaybackIntent: true,
                canSoftResumeSameStream: false
            ),
            "True attach must still receive Connecting chrome when soft-resume is unavailable"
        )

        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()
        SharedPlayerManager.persistWidgetSnapshot(visualState: .userPaused, language: "nb")
        await manager.setUserPaused()

        // Hold residual pause chrome (soft-resume path does not stamp intermediate Connecting).
        SharedPlayerManager.stampHomeWidgetLiveChromeFromSession(
            visualState: .userPaused,
            language: "nb",
            hasError: false,
            reason: "softResumeHold"
        )
        var chrome = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()
        XCTAssertEqual(
            chrome?.visualState,
            .userPaused,
            "Soft-resume honesty: mirror holds .userPaused until setPlaying"
        )

        await manager.setPlaying()
        chrome = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()
        XCTAssertEqual(
            chrome?.visualState,
            .playing,
            "Authoritative setPlaying must settle live chrome to .playing after soft-resume hold"
        )
    }

    /// Protects privacy→write live-chrome handoff: gate false→true re-stamps non-factory actor
    /// chrome once (install-while-playing / install-while-paused).
    ///
    /// - SeeAlso: ``SharedPlayerManager/restampHomeWidgetLiveChromeAfterPrivacyGateOpenIfNeeded()``,
    ///   ``WidgetRefreshManager/setHasActiveLutheranWidgets(_:)``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§5.5).
    func testPrivacyGateOpenRestampsHomeWidgetLiveChromeWhenSessionHasDisplayableChrome() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(false)
        }
        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()
        SharedPlayerManager.clearInMemorySessionSnapshot()

        // Actor chrome while writes suppressed (no session snapshot write under closed gate).
        await manager.setPlaying()
        XCTAssertNil(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror(),
            "Precondition: closed gate must suppress live-chrome stamps"
        )
        let visual = await manager.currentVisualState
        XCTAssertEqual(visual, .playing, "Precondition: actor must hold non-factory .playing")

        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        // Allow the hop from setHasActiveLutheranWidgets → actor restamp to complete.
        for _ in 0..<10 {
            if SharedPlayerManager.loadHomeWidgetLiveChromeMirror() != nil { break }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(50))
        }

        let chrome = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()
        XCTAssertEqual(
            chrome?.visualState,
            .playing,
            "Privacy gate open must re-stamp non-factory actor live chrome into App Group"
        )
        XCTAssertFalse(
            chrome?.currentLanguage.isEmpty ?? true,
            "Re-stamp must carry a non-empty language for Provider paint"
        )
    }

    // MARK: - Home live chrome Provider resolution + main settle overwrite (PR3)

    /// Protects Provider paint when session RAM is nil and only the privacy-gated live chrome
    /// mirror is present (extension cold wake after main-only transition).
    ///
    /// - SeeAlso: ``WidgetProviderSnapshotResolver/resolveFromSnapshot()``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§6.1).
    func testProviderResolveFromLiveChromeWhenSessionNilMainProfile() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        SharedPlayerManager.clearInMemorySessionSnapshot()
        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()

        SharedPlayerManager.stampHomeWidgetLiveChromeFromSession(
            visualState: .playing,
            language: "et",
            hasError: false,
            reason: "mainProfileMirrorOnly"
        )
        XCTAssertNil(SharedPlayerManager.loadPersistedWidgetState())

        let fields = WidgetProviderSnapshotResolver.resolveFromSnapshot()
        XCTAssertEqual(fields.visualState, .playing)
        XCTAssertEqual(fields.currentLanguage, "et")
        XCTAssertFalse(fields.hasError)
    }

    /// Protects main-app settle overwrite: authoritative ``setPlaying()`` replaces optimistic
    /// pause/connect chrome on the mirror when the privacy gate is open.
    ///
    /// - SeeAlso: ``SharedPlayerManager/setPlaying()``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§5.1 authority, §5.2 setPlaying).
    func testMainAppSetPlayingOverwritesOptimisticLiveChromeWhenGateOpen() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()

        // Simulate extension-shaped optimistic pause stamp still visible on App Group.
        SharedPlayerManager.stampHomeWidgetLiveChromeFromSession(
            visualState: .userPaused,
            language: "fi",
            hasError: false,
            reason: "optimisticToggle"
        )
        XCTAssertEqual(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror()?.visualState,
            .userPaused
        )

        SharedPlayerManager.persistWidgetSnapshot(visualState: .userPaused, language: "fi")
        await manager.setPlaying()

        let chrome = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()
        XCTAssertEqual(
            chrome?.visualState,
            .playing,
            "Main-app setPlaying must overwrite optimistic live chrome when the gate is open"
        )
        XCTAssertEqual(chrome?.hasError, false)
    }

    /// Protects identity skip: identical visual + language + hasError does not rewrite App Group
    /// (stampReason / updatedAt ignored).
    ///
    /// - SeeAlso: ``shouldSkipIdenticalHomeWidgetLiveChromeWrite(existing:candidate:)``,
    ///   ``SharedPlayerManager/stampHomeWidgetLiveChromeFromSession(visualState:language:hasError:reason:)``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§4 identity skip).
    func testStampHomeWidgetLiveChromeIdentitySkipLeavesUpdatedAtUnchanged() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()

        SharedPlayerManager.stampHomeWidgetLiveChromeFromSession(
            visualState: .prePlay,
            language: "en",
            hasError: false,
            reason: "first"
        )
        let first = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()
        XCTAssertNotNil(first)
        let firstUpdatedAt = first?.updatedAt ?? 0
        let firstReason = first?.stampReason

        // Identical payload (different reason) must skip rewrite.
        SharedPlayerManager.stampHomeWidgetLiveChromeFromSession(
            visualState: .prePlay,
            language: "en",
            hasError: false,
            reason: "secondIdentical"
        )
        let second = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()
        XCTAssertEqual(second?.updatedAt, firstUpdatedAt, "Identity skip must not refresh updatedAt")
        XCTAssertEqual(second?.stampReason, firstReason, "Identity skip must retain original stampReason")

        // Visual change must write.
        SharedPlayerManager.stampHomeWidgetLiveChromeFromSession(
            visualState: .playing,
            language: "en",
            hasError: false,
            reason: "playing"
        )
        let third = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()
        XCTAssertEqual(third?.visualState, .playing)
        XCTAssertEqual(third?.stampReason, "playing")
    }

    /// Sticky ``.userPaused`` identity skip still bumps interactive paint epoch (LIVE wake).
    ///
    /// **Invariant protected:** Main sticky pause after extension optimistic already stamped
    /// ``.userPaused`` identity-skips the JSON write. Epoch + signature still advance so
    /// interactive LIVE can re-resolve without thrashing App Group rewrites (force-rewrite thrash).
    /// Connecting identity skips must stay quiet (attach-path spam).
    ///
    /// - SeeAlso: ``SharedPlayerManager/stampHomeWidgetLiveChromeFromSession(visualState:language:hasError:reason:)``,
    ///   ``SharedPlayerManager/bumpHomeWidgetInteractivePaintEpoch(reason:)``,
    ///   ``LutheranRadioWidgetEntryView``.
    func testUserPausedLiveChromeIdentitySkipBumpsInteractivePaintEpoch() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()

        SharedPlayerManager.stampHomeWidgetLiveChromeFromSession(
            visualState: .userPaused,
            language: "fi",
            hasError: false,
            reason: "optimisticToggle"
        )
        let epochAfterWrite = SharedPlayerManager.loadHomeWidgetInteractivePaintEpoch()
        let firstUpdatedAt = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()?.updatedAt

        SharedPlayerManager.stampHomeWidgetLiveChromeFromSession(
            visualState: .userPaused,
            language: "fi",
            hasError: false,
            reason: "sessionSave"
        )
        XCTAssertEqual(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror()?.updatedAt,
            firstUpdatedAt,
            "Identity skip must not rewrite live-chrome JSON (avoid thrash)"
        )
        XCTAssertGreaterThan(
            SharedPlayerManager.loadHomeWidgetInteractivePaintEpoch(),
            epochAfterWrite,
            "Sticky pause identity skip must bump paint epoch for interactive LIVE re-resolve"
        )

        // Connecting identity skip must stay quiet (no epoch thrash).
        SharedPlayerManager.stampHomeWidgetLiveChromeFromSession(
            visualState: .prePlay,
            language: "fi",
            hasError: false,
            reason: "connecting"
        )
        let epochAfterConnectingWrite = SharedPlayerManager.loadHomeWidgetInteractivePaintEpoch()
        SharedPlayerManager.stampHomeWidgetLiveChromeFromSession(
            visualState: .prePlay,
            language: "fi",
            hasError: false,
            reason: "connectingIdentical"
        )
        XCTAssertEqual(
            SharedPlayerManager.loadHomeWidgetInteractivePaintEpoch(),
            epochAfterConnectingWrite,
            "Connecting identity skip must not bump paint epoch"
        )
    }

    /// Soft-resume ``.playing`` identity skip also bumps paint epoch (residual Tauko wake).
    ///
    /// - SeeAlso: ``SharedPlayerManager/stampHomeWidgetLiveChromeFromSession(visualState:language:hasError:reason:)``,
    ///   ``SharedPlayerManager/bumpHomeWidgetInteractivePaintEpoch(reason:)``.
    func testPlayingLiveChromeIdentitySkipBumpsInteractivePaintEpoch() async {
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }
        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()

        SharedPlayerManager.stampHomeWidgetLiveChromeFromSession(
            visualState: .playing,
            language: "fi",
            hasError: false,
            reason: "setPlaying"
        )
        let epochAfterWrite = SharedPlayerManager.loadHomeWidgetInteractivePaintEpoch()
        let firstUpdatedAt = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()?.updatedAt

        SharedPlayerManager.stampHomeWidgetLiveChromeFromSession(
            visualState: .playing,
            language: "fi",
            hasError: false,
            reason: "sessionSave"
        )
        XCTAssertEqual(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror()?.updatedAt,
            firstUpdatedAt,
            "Playing identity skip must not rewrite live-chrome JSON"
        )
        XCTAssertGreaterThan(
            SharedPlayerManager.loadHomeWidgetInteractivePaintEpoch(),
            epochAfterWrite,
            "Playing identity skip must bump paint epoch for residual Tauko re-resolve"
        )
    }

    /// Protects Tier 4 ``refreshAllMediaSurfaces(liveActivity:widgetRefresh:widgetRefreshImmediate:)``
    /// coordination ordering: Now Playing update precedes widget refresh; Live Activity IPC is
    /// skipped under UITestMode without blocking the NP path.
    ///
    /// Also verifies ``updateNowPlayingInfo()`` writes the ``StreamProgramMetadata/nowPlayingDisplayStrings(fromParsed:rawFallback:stationName:languageName:)``
    /// SSOT into `MPNowPlayingInfoCenter` when the DEBUG bypass seam is enabled, and keeps
    /// dictionary rate and `playbackState` aligned (`.playing` while actively playing).
    ///
    /// - SeeAlso: ``SharedPlayerManager/_test_setBypassUITestModeForNowPlayingUpdates(_:)``,
    ///   ``SharedPlayerManager/_test_mediaSurfaceCoordinationOrderLog()``,
    ///   StreamProgramMetadataTests, docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   docs/Widget-Functionality-Roadmap.md (Tier 4).
    func testRefreshAllMediaSurfacesOrdersNowPlayingBeforeWidgetRefreshAndWritesDisplayStrings() async {
        let icyTitle = "Guest Speaker - The Good Shepherd"
        let stationName = String(localized: "lutheran_radio_title", table: "Localizable")
        let languageCode = SharedPlayerManager.preferredWidgetLanguage()
        let languageName = SharedPlayerManager.streamForLanguageCode(languageCode).language

        await manager.setPlaying()
        await manager.didUpdateStreamMetadata(icyTitle)

        let expectedDisplay = StreamProgramMetadata.nowPlayingDisplayStrings(
            fromParsed: StreamProgramMetadata.from(rawICYMetadata: icyTitle),
            rawFallback: icyTitle,
            stationName: stationName,
            languageName: languageName
        )

        SharedPlayerManager._test_setBypassUITestModeForNowPlayingUpdates(true)
        SharedPlayerManager._test_setRecordMediaSurfaceCoordinationOrder(true)
        SharedPlayerManager._test_clearMediaSurfaceCoordinationOrderLog()

        await MainActor.run {
            WidgetRefreshManager._test_setBypassUITestModeForRefreshGateObservation(true)
            WidgetRefreshManager._test_setRecordRefreshIfNeededGateOutcomes(true)
            WidgetRefreshManager._test_clearRefreshIfNeededGateOutcomeLog()
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            MPNowPlayingInfoCenter.default().playbackState = .stopped
        }

        await manager.refreshAllMediaSurfaces(
            liveActivity: .updateIfActive,
            widgetRefresh: true,
            widgetRefreshImmediate: true
        )

        let order = SharedPlayerManager._test_mediaSurfaceCoordinationOrderLog()
        XCTAssertEqual(
            order,
            [.nowPlayingUpdate, .liveActivitySkippedUnderTest, .widgetRefresh],
            "Now Playing must run before widget refresh; LA IPC must be skipped under XCTest"
        )

        await MainActor.run {
            let center = MPNowPlayingInfoCenter.default()
            let info = center.nowPlayingInfo
            XCTAssertEqual(info?[MPMediaItemPropertyTitle] as? String, expectedDisplay.title)
            XCTAssertEqual(info?[MPMediaItemPropertyArtist] as? String, expectedDisplay.artist)
            XCTAssertEqual(info?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1.0)
            XCTAssertEqual(
                center.playbackState,
                .playing,
                "Live Now Playing write must set playbackState to .playing with rate 1 while actively playing"
            )
            XCTAssertTrue(
                WidgetRefreshManager._test_refreshIfNeededGateOutcomeLog().contains(.passedGuards),
                "Widget refresh must still pass gates after Now Playing update"
            )
        }
    }

    /// Protects live ``updateNowPlayingInfo()`` alignment of dictionary rate and
    /// `MPNowPlayingInfoCenter.playbackState` on user pause.
    ///
    /// While a session remains live (not torn down), pause must write rate 0 and
    /// `.paused` — not leave a stale `.playing` transport state from a prior play write,
    /// and not use teardown's `.stopped` (reserved for privacy clear / session end).
    ///
    /// - SeeAlso: ``SharedPlayerManager/updateNowPlayingInfo()``,
    ///   ``SharedPlayerManager/markAsUserPaused()``,
    ///   ``SharedPlayerManager/teardownNowPlayingSession()``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md
    func testUpdateNowPlayingInfoSetsPausedPlaybackStateWhenNotActivelyPlaying() async {
        SharedPlayerManager._test_setBypassUITestModeForNowPlayingUpdates(true)

        await manager.setPlaying()
        await manager.refreshAllMediaSurfaces(liveActivity: .none)

        await MainActor.run {
            XCTAssertEqual(
                MPNowPlayingInfoCenter.default().playbackState,
                .playing,
                "Precondition: actively playing must publish .playing"
            )
        }

        await manager.markAsUserPaused()
        await manager.refreshAllMediaSurfaces(liveActivity: .none)

        await MainActor.run {
            let center = MPNowPlayingInfoCenter.default()
            XCTAssertEqual(
                center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double,
                0.0,
                "User pause must publish rate 0 in the Now Playing dictionary"
            )
            XCTAssertEqual(
                center.playbackState,
                .paused,
                "User pause must set playbackState to .paused (not .stopped) while the session is live"
            )
        }
    }

    /// Protects install-time remote-command hygiene: play / pause / toggle / stop and
    /// next/previous (language step) are enabled. Seek/skip/rating and related commands
    /// stay disabled so system chrome does not present dead affordances.
    ///
    /// - SeeAlso: ``SharedPlayerManager/configureNowPlayingControlsIfNeeded()``,
    ///   ``MediaTransportCommand/nextLanguage``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md
    func testConfigureNowPlayingControlsDisablesUnsupportedRemoteCommands() async {
        await manager.configureNowPlayingControlsIfNeeded()

        await MainActor.run {
            let center = MPRemoteCommandCenter.shared()
            XCTAssertTrue(center.playCommand.isEnabled)
            XCTAssertTrue(center.pauseCommand.isEnabled)
            XCTAssertTrue(center.togglePlayPauseCommand.isEnabled)
            XCTAssertTrue(center.stopCommand.isEnabled)
            XCTAssertTrue(
                center.nextTrackCommand.isEnabled,
                "Next track must step the language catalog"
            )
            XCTAssertTrue(
                center.previousTrackCommand.isEnabled,
                "Previous track must step the language catalog"
            )

            let unsupported: [MPRemoteCommand] = [
                center.skipForwardCommand,
                center.skipBackwardCommand,
                center.seekForwardCommand,
                center.seekBackwardCommand,
                center.changePlaybackPositionCommand,
                center.changePlaybackRateCommand,
                center.changeRepeatModeCommand,
                center.changeShuffleModeCommand,
                center.ratingCommand,
                center.likeCommand,
                center.dislikeCommand,
                center.bookmarkCommand,
                center.enableLanguageOptionCommand,
                center.disableLanguageOptionCommand
            ]
            for command in unsupported {
                XCTAssertFalse(
                    command.isEnabled,
                    "Unsupported remote command must be disabled at install time"
                )
            }
        }
    }

    /// Next-track maps to catalog offset `+1` and previous-track to `-1`.
    ///
    /// Last stream (`et`) + next wraps to first (`en`). First stream (`en`) + previous
    /// wraps to last (`et`). Play/pause/stop/toggle are not language steps.
    /// Wrap math stays ``PlaybackKeyboardMenu/adjacentStreamIndex(current:offset:count:)``,
    /// the same function ``handleAdjacentLanguageSelection(offset:)`` uses.
    ///
    /// - SeeAlso: ``MediaTransportCommand/adjacentLanguageCatalogOffset``,
    ///   ``RadioPlayerCoordinator/handleAdjacentLanguageSelection(offset:)``,
    ///   ``DirectStreamingPlayer/availableStreams``
    func testNextAndPreviousLanguageCommandsWrapTheFiveStreamCatalog() throws {
        let codes = DirectStreamingPlayer.availableStreams.map(\.languageCode)
        XCTAssertEqual(codes, ["en", "de", "fi", "sv", "et"])
        let count = codes.count
        let last = count - 1

        let nextOffset = try XCTUnwrap(MediaTransportCommand.nextLanguage.adjacentLanguageCatalogOffset)
        let previousOffset = try XCTUnwrap(
            MediaTransportCommand.previousLanguage.adjacentLanguageCatalogOffset
        )
        XCTAssertEqual(nextOffset, 1)
        XCTAssertEqual(previousOffset, -1)
        XCTAssertNil(MediaTransportCommand.play.adjacentLanguageCatalogOffset)
        XCTAssertNil(MediaTransportCommand.pause.adjacentLanguageCatalogOffset)
        XCTAssertNil(MediaTransportCommand.stop.adjacentLanguageCatalogOffset)
        XCTAssertNil(MediaTransportCommand.togglePlayPause.adjacentLanguageCatalogOffset)

        let wrappedNext = try XCTUnwrap(
            PlaybackKeyboardMenu.adjacentStreamIndex(current: last, offset: nextOffset, count: count)
        )
        let wrappedPrevious = try XCTUnwrap(
            PlaybackKeyboardMenu.adjacentStreamIndex(current: 0, offset: previousOffset, count: count)
        )
        XCTAssertEqual(wrappedNext, 0)
        XCTAssertEqual(codes[wrappedNext], "en")
        XCTAssertEqual(wrappedPrevious, last)
        XCTAssertEqual(codes[wrappedPrevious], "et")
    }

    /// Mailbox next then previous forwards `+1` then `-1` and does not start playback
    /// under the XCTest host.
    ///
    /// The host skips ``handleAdjacentLanguageSelection(offset:)`` so ``switchToStream``
    /// cannot move the shared engine model. The capture seam is the observation of the
    /// offset ``performMediaTransportCommand(_:generation:)`` would forward.
    ///
    /// - SeeAlso: ``SharedPlayerManager/submitMediaTransportCommandAndWait(_:)``,
    ///   ``SharedPlayerManager/_test_setCaptureAdjacentLanguageOffsets(_:)``,
    ///   ``MediaTransportCommand/adjacentLanguageCatalogOffset``
    func testMediaTransportAdjacentLanguageVerbsForwardOffsetsInOrder() async {
        SharedPlayerManager._test_setCaptureAdjacentLanguageOffsets(true)
        defer { SharedPlayerManager._test_setCaptureAdjacentLanguageOffsets(false) }

        let visualBefore = await manager.currentVisualState
        let intentBefore = await manager.currentPlaybackIntent

        await manager.submitMediaTransportCommandAndWait(.nextLanguage)
        await manager.submitMediaTransportCommandAndWait(.previousLanguage)

        XCTAssertEqual(SharedPlayerManager._test_adjacentLanguageOffsetLog(), [1, -1])
        let visualAfter = await manager.currentVisualState
        let intentAfter = await manager.currentPlaybackIntent
        XCTAssertEqual(visualAfter, visualBefore)
        XCTAssertEqual(intentAfter, intentBefore)
    }

    /// Protects media-transport mailbox ordering for rapid headset / Now Playing toggles.
    ///
    /// Two ``MediaTransportCommand/togglePlayPause`` submits while actively playing must
    /// serialize as pause-then-play (end playing), not double-pause from two concurrent
    /// tasks both sampling `isActivelyPlaying == true` before either mutates state.
    ///
    /// Why: Remote handlers used to spawn unstructured tasks that split the visual read
    /// from `stop()` / `userRequestedPlay()`, so a double-click inverted or stuck paused.
    ///
    /// - SeeAlso: ``SharedPlayerManager/submitMediaTransportCommand(_:)``,
    ///   ``SharedPlayerManager/performMediaTransportCommand(_:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md
    func testMediaTransportDoubleToggleWhilePlayingEndsPlaying() async {
        await manager.setPlaying()
        let playing = await manager.currentVisualState
        XCTAssertEqual(playing, .playing, "Precondition: start from actively playing visual")
        XCTAssertTrue(playing.isActivelyPlaying)

        // Fire-and-forget style: two enqueues without awaiting between them (headset double-click).
        await manager.submitMediaTransportCommand(.togglePlayPause)
        await manager.submitMediaTransportCommand(.togglePlayPause)
        await manager.waitForMediaTransportIdle()

        let visual = await manager.currentVisualState
        let intent = await manager.currentPlaybackIntent
        XCTAssertEqual(
            visual,
            .playing,
            "Double toggle from playing must end playing (pause then play), not stuck .userPaused"
        )
        XCTAssertEqual(
            intent,
            .shouldBePlaying,
            "Second toggle must restore active playback intent after the serialized pause"
        )
    }

    /// Protects media-transport mailbox ordering for rapid toggles from a paused surface.
    ///
    /// Two toggles from sticky pause must serialize as play-then-pause (end paused).
    ///
    /// - SeeAlso: ``SharedPlayerManager/submitMediaTransportCommand(_:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md
    func testMediaTransportDoubleToggleWhilePausedEndsPaused() async {
        await manager.setPlaying()
        await manager.stop()
        let paused = await manager.currentVisualState
        XCTAssertEqual(paused, .userPaused, "Precondition: sticky user pause")

        await manager.submitMediaTransportCommand(.togglePlayPause)
        await manager.submitMediaTransportCommand(.togglePlayPause)
        await manager.waitForMediaTransportIdle()

        let visual = await manager.currentVisualState
        let intent = await manager.currentPlaybackIntent
        XCTAssertEqual(
            visual,
            .userPaused,
            "Double toggle from pause must end paused (play then pause), not stuck playing"
        )
        XCTAssertEqual(intent, .userPaused)
    }

    /// Protects pause preemption: an enqueued pause must not remain stuck behind a prior
    /// play on the mailbox; sticky `.userPaused` must win after drain.
    ///
    /// - SeeAlso: ``SharedPlayerManager/submitMediaTransportCommand(_:)``,
    ///   ``SharedPlayerManager/stop()``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md
    func testMediaTransportPausePreemptsInFlightPlayOnMailbox() async {
        await manager.submitMediaTransportCommand(.play)
        await manager.submitMediaTransportCommand(.pause)
        await manager.waitForMediaTransportIdle()

        let visual = await manager.currentVisualState
        let intent = await manager.currentPlaybackIntent
        XCTAssertEqual(
            visual,
            .userPaused,
            "Pause submitted after play must leave sticky .userPaused after mailbox drain"
        )
        XCTAssertEqual(intent, .userPaused)
    }

    /// Protects main-app Live Activity engine execution sharing the media-transport mailbox
    /// with remote commands: interleaved pause (LA) + toggle (remote-style) remains ordered.
    ///
    /// - SeeAlso: ``WidgetIntentExecution/executeLiveActivityToggle(plan:)``,
    ///   ``SharedPlayerManager/submitMediaTransportCommand(_:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md
    func testMediaTransportInterleavesLiveActivityPauseWithRemoteToggle() async {
        await manager.setPlaying()

        // LA pause plan shares the mailbox with a subsequent remote toggle (resume).
        await WidgetIntentExecution.executeLiveActivityToggle(plan: .pause)
        await manager.submitMediaTransportCommand(.togglePlayPause)
        await manager.waitForMediaTransportIdle()

        let visual = await manager.currentVisualState
        XCTAssertEqual(
            visual,
            .playing,
            "LA pause then remote toggle must resume (ordered mailbox), not invert to a second pause"
        )
        let intent = await manager.currentPlaybackIntent
        XCTAssertEqual(intent, .shouldBePlaying)
    }


    /// Verifies the orchestration contract of ``SharedPlayerManager/performSessionAndWidgetTeardown(includeFactoryReset:liveActivityTeardown:refreshWidgets:widgetVisualState:staleLiveness:)``.
    ///
    /// The test drives the full awaited path with factory reset, termination liveness sentinel,
    /// system Now Playing teardown, and post-teardown widget refresh. Live Activity dismissal is
    /// skipped (`.none`) to avoid ActivityKit IPC under the XCTest host.
    ///
    /// **Contracts protected:**
    /// - Optional factory reset purges on-disk visual keys and restores `.prePlay`.
    /// - `staleLiveness` writes the termination sentinel (`lastUpdateTime == 0`).
    /// - Phase-1 Now Playing metadata is cleared (orchestration order: NP clear before
    ///   Live Activity end and before post-teardown widget refresh).
    /// - The session-teardown gate is released when orchestration completes.
    /// - The terminal `refreshIfNeeded(..., immediate: true)` passes guards after teardown.
    ///
    /// - SeeAlso: ``SharedPlayerManager/teardownNowPlayingSession()``,
    ///   ``SharedPlayerManager/resetToFactoryDefaultsOnLaunch()``,
    ///   ``SharedPlayerManager/hasExplicitTerminationSentinel()``,
    ///   `WidgetRefreshManager.isSessionTeardownInProgress`,
    ///   docs/Event-Driven-Refactor-Roadmap.md (session + widget teardown follow-up).
    func testPerformSessionAndWidgetTeardownOrchestratesMetadataClearFactoryResetAndPostTeardownRefresh() async {
        let stale = SharedPlayerManager.PersistedWidgetState(
            visualState: .playing,
            currentLanguage: "sv"
        )
        let data = try! JSONEncoder().encode(stale)
        let defaults = UserDefaults(suiteName: "group.radio.lutheran.shared")
        defaults?.set(data, forKey: "persistedWidgetState")
        defaults?.set(data, forKey: "playerVisualState")

        SharedPlayerManager.bumpWidgetLivenessTimestamp(policy: .immediate)
        XCTAssertFalse(
            SharedPlayerManager.hasExplicitTerminationSentinel(),
            "Precondition: liveness heartbeat must be non-sentinel before teardown"
        )

        await manager.setUserPaused()

        await MainActor.run {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = [
                MPMediaItemPropertyTitle: "Svenska LIVE"
            ]
            MPNowPlayingInfoCenter.default().playbackState = .playing

            WidgetRefreshManager._test_setBypassUITestModeForRefreshGateObservation(true)
            WidgetRefreshManager._test_setRecordRefreshIfNeededGateOutcomes(true)
            WidgetRefreshManager._test_clearRefreshIfNeededGateOutcomeLog()
        }

        await manager.performSessionAndWidgetTeardown(
            includeFactoryReset: true,
            liveActivityTeardown: .none,
            refreshWidgets: true,
            staleLiveness: true
        )

        let visual = await manager.currentVisualState
        XCTAssertEqual(visual, .prePlay, "Factory reset must restore the safe pre-play visual")
        XCTAssertNil(SharedPlayerManager.loadPersistedWidgetState())
        XCTAssertNil(defaults?.data(forKey: "persistedWidgetState"))
        XCTAssertNil(defaults?.data(forKey: "playerVisualState"))
        XCTAssertTrue(
            SharedPlayerManager.hasExplicitTerminationSentinel(),
            "Termination liveness sentinel must be written when staleLiveness is true"
        )

        await MainActor.run {
            XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
            XCTAssertEqual(MPNowPlayingInfoCenter.default().playbackState, .stopped)
            XCTAssertFalse(
                WidgetRefreshManager.isSessionTeardownInProgress,
                "Orchestration must release the teardown gate before returning"
            )

            let gateLog = WidgetRefreshManager._test_refreshIfNeededGateOutcomeLog()
            XCTAssertTrue(
                gateLog.contains(.passedGuards),
                "Post-teardown widget refresh must pass guards; log: \(gateLog)"
            )
            XCTAssertFalse(
                gateLog.contains(.suppressedBySessionTeardown),
                "Terminal refresh must not be suppressed after orchestration completes; log: \(gateLog)"
            )
        }
    }

    /// Resign-active must not re-teardown a session already at `.cleared`, and must still
    /// skip while audio is flowing. Factory-idle Connecting (isolation `.prePlay` with
    /// no hold and no start pipeline) and sticky pause still tear down.
    ///
    /// **Invariant protected:** ``resignActiveSessionTeardownDecision()`` is the SceneDelegate
    /// policy SSOT. After ``clearAllLocalState()`` (visual `.cleared`) lock/inactive must
    /// not call ``performSessionAndWidgetTeardown`` again (second immediate Live Activity
    /// end races the graceful privacy-clear dismissal). `.playing` still skips. Isolation
    /// factory-idle `.prePlay` and ``setUserPaused()`` still return ``.perform``.
    /// Claimed Connecting (switch hold / start pipeline) is a separate test.
    ///
    /// Why this pattern is required: SceneDelegate is a thin scheduler; asserting the
    /// actor decision avoids a real ActivityKit wait or UIScene host.
    ///
    /// - SeeAlso: ``SharedPlayerManager/resignActiveSessionTeardownDecision()``,
    ///   ``SharedPlayerManager/shouldPreserveSessionAcrossResignActive``,
    ///   ``SharedPlayerManager/clearAllLocalState()``,
    ///   SceneDelegate.sceneWillResignActive,
    ///   docs/Event-Driven-Refactor-Roadmap.md,
    ///   CODING_AGENT.md (fast test patterns).
    func testResignActiveSessionTeardownSkipsClearedAndPlaying() async {
        let factoryIdle = await manager.resignActiveSessionTeardownDecision()
        XCTAssertEqual(
            factoryIdle,
            .perform,
            "Factory-idle .prePlay after isolation (no hold, no pipeline) must still run resign-active teardown"
        )

        await manager.setUserPaused()
        let paused = await manager.resignActiveSessionTeardownDecision()
        XCTAssertEqual(
            paused,
            .perform,
            "Sticky .userPaused must still run resign-active teardown"
        )

        await manager.setPlaying()
        let playing = await manager.resignActiveSessionTeardownDecision()
        XCTAssertEqual(
            playing,
            .skipActivePlayback,
            "Active playback must skip resign-active teardown so lock-screen LA survives"
        )

        await SharedPlayerManager.clearAllLocalState()
        let visual = await manager.currentVisualState
        XCTAssertEqual(visual, .cleared, "Precondition: privacy clear lands .cleared")
        let cleared = await manager.resignActiveSessionTeardownDecision()
        XCTAssertEqual(
            cleared,
            .skipAlreadyCleared,
            "Already-cleared session must skip a second resign-active teardown"
        )
    }

    /// Claimed Connecting (stream-switch hold or start pipeline) must skip resign-active
    /// teardown the same way audible play does — swipe-to-Home during yellow must not
    /// detach the in-flight attach.
    ///
    /// **Invariant protected:** ``shouldPreserveSessionAcrossResignActive`` is true for
    /// ``isStreamSwitchPrePlayHoldActive`` and ``isConnectingPlayback`` even while visual
    /// remains `.prePlay`. Factory-idle `.prePlay` (isolation, no claim) still returns
    /// ``.perform``. Does not set the start pipeline before a simulated ``play()`` —
    /// production ``play()`` would treat that as a duplicate start.
    ///
    /// Why this pattern is required: isolation lands factory-idle Connecting; the hold
    /// and DEBUG pipeline seams exercise the two claim bits without engine attach.
    ///
    /// - SeeAlso: ``SharedPlayerManager/shouldPreserveSessionAcrossResignActive``,
    ///   ``SharedPlayerManager/resignActiveSessionTeardownDecision()``,
    ///   ``SharedPlayerManager/resetToPrePlayForNewStream(preserveActiveSleepTimer:connectingLanguageCode:)``,
    ///   ``SharedPlayerManager/_test_setPlaybackStartPipelineActive(_:)``,
    ///   SceneDelegate.sceneWillResignActive,
    ///   CODING_AGENT.md (fast test patterns).
    func testResignActiveSessionTeardownPreservesClaimedConnecting() async {
        let factoryIdle = await manager.resignActiveSessionTeardownDecision()
        XCTAssertEqual(
            factoryIdle,
            .perform,
            "Precondition: isolation factory-idle Connecting still tears down"
        )
        let idlePreserve = await manager.shouldPreserveSessionAcrossResignActive
        XCTAssertFalse(idlePreserve, "Factory-idle .prePlay must not preserve the session")

        await manager.resetToPrePlayForNewStream(connectingLanguageCode: "fi")
        let holdActive = await manager.isStreamSwitchPrePlayHoldActive
        XCTAssertTrue(holdActive, "Precondition: switch hold claims Connecting")
        let holdDecision = await manager.resignActiveSessionTeardownDecision()
        XCTAssertEqual(
            holdDecision,
            .skipActivePlayback,
            "Stream-switch hold must skip resign-active teardown so attach can finish"
        )

        await manager.setUserPaused()
        let afterPause = await manager.resignActiveSessionTeardownDecision()
        XCTAssertEqual(
            afterPause,
            .perform,
            "Sticky pause after a claimed switch must still tear down"
        )

        await prepareSharedPlayerManagerEventTestIsolation(manager: manager)
        await manager._test_setPlaybackStartPipelineActive(true)
        let connecting = await manager.isConnectingPlayback
        XCTAssertTrue(connecting, "Precondition: start pipeline claims Connecting")
        let visual = await manager.currentVisualState
        XCTAssertEqual(visual, .prePlay, "Pipeline claim must not require .playing chrome")
        let pipelineDecision = await manager.resignActiveSessionTeardownDecision()
        XCTAssertEqual(
            pipelineDecision,
            .skipActivePlayback,
            "Active start pipeline must skip resign-active teardown (cold first play / switch attach)"
        )
        await manager._test_setPlaybackStartPipelineActive(false)
    }

    // MARK: - Attach-path sticky connecting snapshot quiet

    /// Pure policy: identical sticky Connecting chrome (``.prePlay`` / ``.cleared``) with
    /// unchanged language/error/metadata skips re-persist; first transition, language change,
    /// error, and sticky pause do not.
    ///
    /// - SeeAlso: ``SharedPlayerManager/shouldSkipIdenticalStickyConnectingSnapshotWrite(currentVisual:previousVisual:languageUnchanged:errorUnchanged:metadataUnchanged:hasError:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md
    func testShouldSkipIdenticalStickyConnectingSnapshotWritePolicy() {
        XCTAssertTrue(
            SharedPlayerManager.shouldSkipIdenticalStickyConnectingSnapshotWrite(
                currentVisual: .prePlay,
                previousVisual: .prePlay,
                languageUnchanged: true,
                errorUnchanged: true,
                metadataUnchanged: true,
                hasError: false
            ),
            "Identical sticky Connecting must skip re-persist"
        )
        XCTAssertTrue(
            SharedPlayerManager.shouldSkipIdenticalStickyConnectingSnapshotWrite(
                currentVisual: .cleared,
                previousVisual: .cleared,
                languageUnchanged: true,
                errorUnchanged: true,
                metadataUnchanged: true,
                hasError: false
            ),
            "Identical sticky cleared chrome must skip re-persist"
        )
        XCTAssertFalse(
            SharedPlayerManager.shouldSkipIdenticalStickyConnectingSnapshotWrite(
                currentVisual: .prePlay,
                previousVisual: .playing,
                languageUnchanged: true,
                errorUnchanged: true,
                metadataUnchanged: true,
                hasError: false
            ),
            "First transition into Connecting must write"
        )
        XCTAssertFalse(
            SharedPlayerManager.shouldSkipIdenticalStickyConnectingSnapshotWrite(
                currentVisual: .prePlay,
                previousVisual: .prePlay,
                languageUnchanged: false,
                errorUnchanged: true,
                metadataUnchanged: true,
                hasError: false
            ),
            "Language change must still write"
        )
        XCTAssertFalse(
            SharedPlayerManager.shouldSkipIdenticalStickyConnectingSnapshotWrite(
                currentVisual: .prePlay,
                previousVisual: .prePlay,
                languageUnchanged: true,
                errorUnchanged: true,
                metadataUnchanged: true,
                hasError: true
            ),
            "Error repairs must still write"
        )
        XCTAssertFalse(
            SharedPlayerManager.shouldSkipIdenticalStickyConnectingSnapshotWrite(
                currentVisual: .userPaused,
                previousVisual: .userPaused,
                languageUnchanged: true,
                errorUnchanged: true,
                metadataUnchanged: true,
                hasError: false
            ),
            "Sticky pause uses snapshot-unchanged + non-urgent path, not connecting skip"
        )
        XCTAssertFalse(
            SharedPlayerManager.shouldSkipIdenticalStickyConnectingSnapshotWrite(
                currentVisual: .playing,
                previousVisual: .playing,
                languageUnchanged: true,
                errorUnchanged: true,
                metadataUnchanged: true,
                hasError: false
            ),
            "Active playing must not use connecting skip"
        )
        XCTAssertFalse(
            SharedPlayerManager.shouldSkipIdenticalStickyConnectingSnapshotWrite(
                currentVisual: .prePlay,
                previousVisual: nil,
                languageUnchanged: true,
                errorUnchanged: true,
                metadataUnchanged: true,
                hasError: false
            ),
            "First session write (no previous snapshot) must not skip"
        )
    }

    /// Verifies attach-path quiet: after one authoritative Connecting write for a language,
    /// further ``saveCurrentState()`` calls do not re-emit ``.persistedWidgetStateDidUpdate``.
    ///
    /// Language change and visual transition to ``.playing`` still emit.
    ///
    /// - SeeAlso: ``SharedPlayerManager/performActualSave(_:)``,
    ///   ``SharedPlayerManager/shouldSkipIdenticalStickyConnectingSnapshotWrite(currentVisual:previousVisual:languageUnchanged:errorUnchanged:metadataUnchanged:hasError:)``
    func testSaveCurrentStateSkipsIdenticalStickyConnectingPersist() async {
        let manager = self.manager
        await manager.resetToPrePlayForNewStream(connectingLanguageCode: "de")
        await manager.saveCombinedWidgetState(language: "de")

        let first = await collectSeamEvents(minimumCount: 1, timeout: 3.0) {
            await manager.saveCurrentState()
        }
        let firstPersistCount = first.filter {
            if case .persistedWidgetStateDidUpdate = $0 { return true }
            return false
        }.count
        // First save may no-op if saveCombinedWidgetState already stamped identical chrome.
        // Either zero or one emit is fine; the storm gate is the second call.
        XCTAssertLessThanOrEqual(firstPersistCount, 1)

        let second = await collectSeamEvents(minimumCount: 1, timeout: 2.0) {
            await manager.saveCurrentState()
            await manager.saveCurrentState()
            await manager.saveCurrentState()
        }
        let secondPersistCount = second.filter {
            if case .persistedWidgetStateDidUpdate = $0 { return true }
            return false
        }.count
        XCTAssertEqual(
            secondPersistCount,
            0,
            "Identical sticky Connecting must not re-persist; got: \(second)"
        )

        let languageChange = await collectSeamEvents(minimumCount: 1, timeout: 3.0) {
            await manager.saveCombinedWidgetState(language: "fi")
            await manager.saveCurrentState()
        }
        XCTAssertTrue(
            languageChange.contains(where: {
                if case .persistedWidgetStateDidUpdate = $0 { return true }
                return false
            }),
            "Language change must still persist; got: \(languageChange)"
        )

        let playingTransition = await collectSeamEvents(minimumCount: 1, timeout: 3.0) {
            await manager.setPlaying()
            await manager.saveCurrentState()
        }
        XCTAssertTrue(
            playingTransition.contains(where: {
                if case .persistedWidgetStateDidUpdate = $0 { return true }
                return false
            }),
            "Transition to playing must still persist; got: \(playingTransition)"
        )
    }
}
