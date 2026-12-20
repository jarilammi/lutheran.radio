//
//  SharedPlayerManagerEventStreamSwitchTests.swift
//  Lutheran RadioTests
//
//  Created by Jari Lammi on 26.7.2026.
//
//  Stream-switch / language-change emission contracts on `SharedPlayerManager`.
//  Split from ``SharedPlayerManagerEventTests``; method names preserved.
//
//  Shared collectors: `Lutheran RadioTests/Support/PlayerEventTestSupport.swift`.
//  Isolation: ``prepareSharedPlayerManagerEventTestIsolation`` /
//  ``tearDownSharedPlayerManagerEventTestIsolation``.
//
//  - SeeAlso: ``SharedPlayerManager``, ``PlayerEvent``,
//    ``SharedPlayerManagerEventTests``,
//    docs/Event-Driven-Refactor-Roadmap.md,
//    CODING_AGENT.md (Test Execution Patience and Fast, Reliable Test Patterns).
//

import MediaPlayer
import XCTest
import WidgetSurface
@testable import Lutheran_Radio

/// Language / stream-switch emission contracts for active and paused paths.
///
/// Covers ``resetToPrePlayForNewStream``, hold-time destination language mirrors,
/// paused-path destination stamp without Connecting hold, paused switch
/// metadata clear without visual/intent mutation, and explicit Play waiting
/// until a paused stream-switch orchestrator finishes.
///
/// - SeeAlso: ``SharedPlayerManagerEventTests``,
///   ``targetStreamDifferentFromCurrent(in:)``,
///   docs/Live-Activity-Stacking-and-Media-Surfaces.md,
///   docs/Event-Driven-Refactor-Roadmap.md,
///   CODING_AGENT.md (Test Execution Patience and Fast, Reliable Test Patterns).

final class SharedPlayerManagerEventStreamSwitchTests: XCTestCase {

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

    /// Verifies the full active-intent language-switch path emission contract.
    ///
    /// Mirrors the resume branch of `RadioPlayerCoordinator.completeStreamSwitch` /
    /// `switchToStreamFromWidget`: ``resetToPrePlayForNewStream()`` (yellow `.prePlay` hold
    /// **before** engine silent stop), engine prep via ``switchToStream(_:)``, then successful
    /// attach via ``setPlaying()`` (stand-in for ``play()`` under UITestMode).
    ///
    /// **Reset phase:** `visualStateDidChange(.prePlay)` and metadata clear precede engine prep;
    /// intent stays `.shouldBePlaying` (no `playbackIntentChanged`, no stream verbs).
    ///
    /// **Resume phase:** `visualStateDidChange(.playing)` → `streamDidStart` → persist signal;
    /// intent still unchanged.
    ///
    /// Collection uses the DEBUG notification seam. Ordered subsequence matching tolerates
    /// extra `.persistedWidgetStateDidUpdate` / `.metadataDidUpdate(nil)` emissions from the
    /// hold path and engine silent-stop save.
    ///
    /// - SeeAlso: ``resetToPrePlayForNewStream(preserveActiveSleepTimer:connectingLanguageCode:)``,
    ///   ``switchToStream(_:)``, ``setPlaying()``, ``isStreamSwitchPrePlayHoldActive``,
    ///   `RadioPlayerCoordinator.completeStreamSwitch`,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   docs/Event-Driven-Refactor-Roadmap.md (Tier 5),
    ///   CODING_AGENT.md (Test Execution Patience and Fast, Reliable Test Patterns).
    func testActiveLanguageSwitchResetThenResumeEmissionOrderPreservesIntent() async {
        let streams = manager.availableStreams
        guard streams.count >= 2 else { return }
        let other = await targetStreamDifferentFromCurrent(in: streams)

        await manager.setPlaying()
        let intentBefore = await manager.currentPlaybackIntent
        XCTAssertEqual(
            intentBefore,
            .shouldBePlaying,
            "Precondition: active switch path preserves an already-active playback intent"
        )

        let m = self.manager
        let liveEmissions = await collectSeamEvents(minimumCount: 4, timeout: 8.0) {
            await m.resetToPrePlayForNewStream()
            await m.switchToStream(other)
            await m.setPlaying()
        }

        assertEvents(liveEmissions, containInOrder: [
            { if case .visualStateDidChange(.prePlay) = $0 { return true }; return false },
            { if case .visualStateDidChange(.playing) = $0 { return true }; return false },
            { if case .streamDidStart = $0 { return true }; return false },
        ])
        XCTAssertTrue(
            liveEmissions.contains(.persistedWidgetStateDidUpdate),
            "Active switch path should persist at least once; got: \(liveEmissions)"
        )
        XCTAssertFalse(
            liveEmissions.contains { if case .playbackIntentChanged = $0 { return true }; return false },
            "Active language switch must not emit playbackIntentChanged — intent stays \(intentBefore); got: \(liveEmissions)"
        )
        XCTAssertFalse(
            liveEmissions.contains { if case .streamDidPause = $0 { return true }; return false } ||
            liveEmissions.contains { if case .streamDidStop = $0 { return true }; return false } ||
            liveEmissions.contains { if case .streamDidFail = $0 { return true }; return false },
            "Active switch must not emit terminal stream verbs; got: \(liveEmissions)"
        )

        let visualAfter = await manager.currentVisualState
        let intentAfter = await manager.currentPlaybackIntent
        XCTAssertEqual(visualAfter, .playing)
        XCTAssertEqual(intentAfter, .shouldBePlaying)

        let current = SharedPlayerManager.streamForLanguageCode(other.languageCode)
        XCTAssertEqual(current.languageCode, other.languageCode)
    }

    /// Active-intent stream switch must establish Connecting chrome and clear prior-language
    /// program metadata **before** engine silent stop, so lock-screen surfaces cannot keep
    /// `.playing` mid teardown.
    ///
    /// Protects the coordinator contract: ``resetToPrePlayForNewStream()`` then
    /// ``switchToStream(_:)`` leaves ``isStreamSwitchPrePlayHoldActive`` true with nil metadata
    /// until authoritative ``setPlaying()``.
    ///
    /// - SeeAlso: ``resetToPrePlayForNewStream(preserveActiveSleepTimer:connectingLanguageCode:)``,
    ///   ``isStreamSwitchPrePlayHoldActive``, ``switchToStream(_:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   docs/cold-launch-streamplay-regression-checklist.md (§6).
    func testActiveStreamSwitchHoldClearsPlayingChromeAndMetadataBeforeEnginePrep() async {
        let streams = manager.availableStreams
        guard streams.count >= 2 else { return }
        let other = await targetStreamDifferentFromCurrent(in: streams)

        await manager.setPlaying()
        await manager.didUpdateStreamMetadata("Prior Language Program • Speaker")
        var meta = await manager.currentStreamMetadata
        XCTAssertNotNil(meta, "Arrange: prior-language ICY title present before switch")

        await manager.resetToPrePlayForNewStream(connectingLanguageCode: other.languageCode)

        let visualDuringHold = await manager.currentVisualState
        let holdActive = await manager.isStreamSwitchPrePlayHoldActive
        meta = await manager.currentStreamMetadata
        XCTAssertEqual(visualDuringHold, .prePlay, "Hold must force Connecting chrome before silent stop")
        XCTAssertTrue(holdActive, "Stream-switch prePlay hold must be active before engine prep")
        XCTAssertNil(meta, "Prior-language program title must clear with the hold")

        await manager.switchToStream(other)

        let visualAfterEnginePrep = await manager.currentVisualState
        let holdAfterEnginePrep = await manager.isStreamSwitchPrePlayHoldActive
        XCTAssertEqual(
            visualAfterEnginePrep,
            .prePlay,
            "Silent streamSwitch stop must not restore .playing while hold is active"
        )
        XCTAssertTrue(
            holdAfterEnginePrep,
            "Hold must remain until authoritative setPlaying after attach"
        )

        let intent = await manager.currentPlaybackIntent
        XCTAssertTrue(
            intent.isActivePlaybackIntent,
            "Active-intent switch must preserve play intent through hold + engine prep"
        )
    }

    /// Attaching switch makes Connecting hold visible before ``resetToPrePlayForNewStream``.
    ///
    /// ``stampStreamSwitchDestinationLanguage(_:)`` does not set the hold. The begin-hold
    /// path sets the flag and actor ``.prePlay`` together, leaves prior metadata in place,
    /// and does not start teardown. A later paused stamp does not take the hold.
    /// Does **not** invent `.playing`.
    ///
    /// - SeeAlso: ``SharedPlayerManager/beginAttachingStreamSwitchPrePlayHold(languageCode:)``,
    ///   ``RadioLiveActivityManager/shouldBeginAttachingStreamSwitchPrePlayHold(isActivePlaybackIntent:ownedVisual:)``,
    ///   ``resetToPrePlayForNewStream(preserveActiveSleepTimer:connectingLanguageCode:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
    func testBeginAttachingStreamSwitchPrePlayHoldIsVisibleWithoutReset() async {
        await manager.setVisualState(.playing)
        await manager.didUpdateStreamMetadata("Prior Language Program")
        let holdBefore = await manager.isStreamSwitchPrePlayHoldActive
        let pipelineBefore = await manager.isPlaybackStartPipelineActive
        XCTAssertFalse(holdBefore)
        XCTAssertFalse(pipelineBefore)

        await manager.beginAttachingStreamSwitchPrePlayHold(languageCode: "fi")

        let holdAfter = await manager.isStreamSwitchPrePlayHoldActive
        let visualAfter = await manager.currentVisualState
        let stamp = await manager.streamSwitchConnectingLanguageCode
        let contentLanguage = await manager.liveActivityLanguageCodeForContentPush()
        let metadata = await manager.currentStreamMetadata
        let pipelineAfter = await manager.isPlaybackStartPipelineActive
        XCTAssertTrue(
            holdAfter,
            "Hold and actor Connecting must both be visible before the optimistic update returns"
        )
        XCTAssertEqual(visualAfter, .prePlay)
        XCTAssertEqual(stamp, "fi")
        XCTAssertEqual(contentLanguage, "fi")
        XCTAssertNotNil(
            metadata,
            "Prior title stays until resetToPrePlayForNewStream"
        )
        XCTAssertFalse(
            pipelineAfter,
            "Begin-hold does not arm or clear the start pipeline"
        )

        await manager.clearStreamSwitchPrePlayHold()
        await manager.setVisualState(.userPaused)
        await manager.stampStreamSwitchDestinationLanguage("et")
        let holdPaused = await manager.isStreamSwitchPrePlayHoldActive
        let visualPaused = await manager.currentVisualState
        let stampPaused = await manager.streamSwitchConnectingLanguageCode
        XCTAssertFalse(
            holdPaused,
            "A paused stamp must not set the Connecting hold"
        )
        XCTAssertEqual(visualPaused, .userPaused)
        XCTAssertEqual(stampPaused, "et")
    }

    /// Stream-switch Connecting hold must publish the **destination** language for Live Activity
    /// content **before** ``selectedStream`` updates, so Lock Screen chrome does not show
    /// `.prePlay` with the prior stream’s flag/name for one content push.
    ///
    /// After ``setPlaying()`` the hold-time override clears and language follows stream attach.
    ///
    /// - SeeAlso: ``resetToPrePlayForNewStream(preserveActiveSleepTimer:connectingLanguageCode:)``,
    ///   ``liveActivityLanguageCodeForContentPush()``, ``mainAppLiveActivityLanguageCode()``,
    ///   ``persistLiveActivityLanguageMirror(_:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   docs/Widget-Functionality-Roadmap.md (Live Activity language chrome SSOT).
    func testStreamSwitchHoldContentLanguageMatchesDestinationBeforeEnginePrep() async {
        let streams = manager.availableStreams
        guard streams.count >= 2 else { return }
        let other = await targetStreamDifferentFromCurrent(in: streams)
        let priorLanguage = await MainActor.run {
            DirectStreamingPlayer.shared.selectedStream.languageCode
        }
        XCTAssertNotEqual(
            priorLanguage,
            other.languageCode,
            "Arrange: destination must differ from engine selection before hold"
        )

        await manager.setPlaying()
        await manager.resetToPrePlayForNewStream(connectingLanguageCode: other.languageCode)

        let holdActive = await manager.isStreamSwitchPrePlayHoldActive
        let contentLanguage = await manager.liveActivityLanguageCodeForContentPush()
        let engineLanguage = SharedPlayerManager.mainAppLiveActivityLanguageCode()
        let mirror = SharedPlayerManager.loadLiveActivityLanguageMirror()

        XCTAssertTrue(holdActive, "Hold must be active for the content-language override")
        XCTAssertEqual(
            contentLanguage,
            other.languageCode,
            "LA ContentState language must be destination during Connecting hold"
        )
        XCTAssertEqual(
            engineLanguage,
            priorLanguage,
            "Engine selectedStream may still be prior until switchToStream — that is the race this override covers"
        )
        XCTAssertEqual(
            mirror,
            other.languageCode,
            "Durable LA language mirror must warm destination on hold (extension optimistic paths)"
        )

        await manager.switchToStream(other)
        let contentAfterPrep = await manager.liveActivityLanguageCodeForContentPush()
        XCTAssertEqual(contentAfterPrep, other.languageCode)

        await manager.setPlaying()
        let contentAfterPlay = await manager.liveActivityLanguageCodeForContentPush()
        let engineAfterPlay = SharedPlayerManager.mainAppLiveActivityLanguageCode()
        XCTAssertEqual(contentAfterPlay, other.languageCode)
        XCTAssertEqual(engineAfterPlay, other.languageCode)
        XCTAssertEqual(
            contentAfterPlay,
            engineAfterPlay,
            "After setPlaying, content language must equal stream-attach language (hold override cleared)"
        )
    }

    /// Verifies the full paused language-switch path emission contract.
    ///
    /// Mirrors the explicit-paused branch of `RadioPlayerCoordinator.completeStreamSwitch` /
    /// `switchToStreamFromWidget`: engine prep via ``switchToStream(_:)`` (no auto-resume),
    /// then ``clearSoftPauseMetadataStashForLanguageChange()`` to drop stale ICY titles.
    ///
    /// Visual and intent must remain sticky `.userPaused`. The canonical clear must be the
    /// final `.metadataDidUpdate` in the collected window (engine prep may emit a prior
    /// non-nil update). Engine silent-stop may add `.persistedWidgetStateDidUpdate`
    /// without changing visual or intent.
    ///
    /// - SeeAlso: ``clearSoftPauseMetadataStashForLanguageChange()``,
    ///   ``switchToStream(_:)``, `RadioPlayerCoordinator.completeStreamSwitch`,
    ///   docs/Event-Driven-Refactor-Roadmap.md (Tier 5),
    ///   CODING_AGENT.md (Test Execution Patience and Fast, Reliable Test Patterns).
    func testPausedLanguageSwitchFullPathClearsMetadataWithoutVisualOrIntentMutation() async {
        let streams = manager.availableStreams
        guard streams.count >= 2 else { return }
        let other = await targetStreamDifferentFromCurrent(in: streams)

        await manager.setUserPaused()
        await manager.didUpdateStreamMetadata("Test Program • Speaker")

        let visualBefore = await manager.currentVisualState
        let intentBefore = await manager.currentPlaybackIntent
        XCTAssertEqual(visualBefore, .userPaused)
        XCTAssertEqual(intentBefore, .userPaused)

        let m = self.manager
        let liveEmissions = await collectSeamEventsUntil(timeout: 8.0, until: { event in
            if case .metadataDidUpdate(nil) = event { return true }
            return false
        }) {
            await m.switchToStream(other)
            await m.clearSoftPauseMetadataStashForLanguageChange()
        }

        XCTAssertTrue(
            liveEmissions.contains { if case .metadataDidUpdate(nil) = $0 { return true }; return false },
            "Paused switch must emit .metadataDidUpdate(nil); got: \(liveEmissions)"
        )
        XCTAssertFalse(
            liveEmissions.contains { if case .visualStateDidChange = $0 { return true }; return false },
            "Paused switch must not mutate visual state via events; got: \(liveEmissions)"
        )
        XCTAssertFalse(
            liveEmissions.contains { if case .playbackIntentChanged = $0 { return true }; return false },
            "Paused switch must not emit playbackIntentChanged; got: \(liveEmissions)"
        )
        XCTAssertFalse(
            liveEmissions.contains { if case .streamDidStart = $0 { return true }; return false } ||
            liveEmissions.contains { if case .streamDidPause = $0 { return true }; return false } ||
            liveEmissions.contains { if case .streamDidStop = $0 { return true }; return false } ||
            liveEmissions.contains { if case .streamDidFail = $0 { return true }; return false },
            "Paused switch must not emit stream transition verbs; got: \(liveEmissions)"
        )

        // Visual + intent postconditions only: engine async callbacks may repopulate display
        // metadata after the authoritative clear returns (race under full-suite ordering).
        let visualAfter = await manager.currentVisualState
        let intentAfter = await manager.currentPlaybackIntent
        XCTAssertEqual(visualAfter, visualBefore)
        XCTAssertEqual(intentAfter, intentBefore)

        let current = SharedPlayerManager.streamForLanguageCode(other.languageCode)
        XCTAssertEqual(current.languageCode, other.languageCode)
    }

    /// Sticky-paused language switch stamps destination **without** Connecting hold so
    /// content push + snapshot resolve use the target language while visual stays
    /// `.userPaused` and intent stays sticky (no auto-resume).
    ///
    /// Protects the coordinator paused branch contract:
    /// ``stampStreamSwitchDestinationLanguage`` → engine prep → explicit language write →
    /// ``clearStreamSwitchDestinationLanguageIfNotHolding()``. After clear, content language
    /// follows stream attach (model already on destination).
    ///
    /// - SeeAlso: ``stampStreamSwitchDestinationLanguage(_:)``,
    ///   ``clearStreamSwitchDestinationLanguageIfNotHolding()``,
    ///   ``liveActivityLanguageCodeForContentPush()``,
    ///   ``saveCombinedWidgetState(language:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   CODING_AGENT.md (Test Execution Patience and Fast, Reliable Test Patterns).
    func testPausedLanguageSwitchDestinationStampAdvancesContentLanguageWithoutHold() async {
        let streams = manager.availableStreams
        guard streams.count >= 2 else { return }
        let other = await targetStreamDifferentFromCurrent(in: streams)
        let priorLanguage = await MainActor.run {
            DirectStreamingPlayer.shared.selectedStream.languageCode
        }
        XCTAssertNotEqual(
            priorLanguage,
            other.languageCode,
            "Arrange: destination must differ from engine selection"
        )

        await manager.setUserPaused()
        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(true)
        }

        // Prior snapshot still on the old language (lagging preferred during a real switch).
        await manager.saveCombinedWidgetState(language: priorLanguage)

        await manager.stampStreamSwitchDestinationLanguage(other.languageCode)

        let holdActive = await manager.isStreamSwitchPrePlayHoldActive
        let contentLanguage = await manager.liveActivityLanguageCodeForContentPush()
        let visual = await manager.currentVisualState
        let intent = await manager.currentPlaybackIntent
        let mirror = SharedPlayerManager.loadLiveActivityLanguageMirror()

        XCTAssertFalse(holdActive, "Paused stamp must not enable Connecting hold")
        XCTAssertEqual(visual, .userPaused, "Paused stamp must not force .prePlay")
        XCTAssertEqual(intent, .userPaused, "Paused stamp must not change intent")
        XCTAssertEqual(
            contentLanguage,
            other.languageCode,
            "LA content language must be destination before engine model settles"
        )
        XCTAssertEqual(
            mirror,
            other.languageCode,
            "Durable LA language mirror must warm destination on paused stamp"
        )

        // Concurrent saveCurrentState must not re-persist the prior preferred code.
        await manager.saveCurrentState()
        let snapshotAfterStamp = SharedPlayerManager.loadPersistedWidgetState()
        XCTAssertEqual(
            snapshotAfterStamp?.currentLanguage,
            other.languageCode,
            "Destination stamp must outrank lagging preferred/snapshot on saveCurrentState"
        )
        XCTAssertEqual(snapshotAfterStamp?.visualState, .userPaused)

        await manager.switchToStream(other)
        await manager.saveCombinedWidgetState(language: other.languageCode)
        await manager.clearStreamSwitchDestinationLanguageIfNotHolding()

        let contentAfterClear = await manager.liveActivityLanguageCodeForContentPush()
        let engineAfter = SharedPlayerManager.mainAppLiveActivityLanguageCode()
        let visualAfter = await manager.currentVisualState
        let intentAfter = await manager.currentPlaybackIntent

        XCTAssertEqual(contentAfterClear, other.languageCode)
        XCTAssertEqual(engineAfter, other.languageCode)
        XCTAssertEqual(visualAfter, .userPaused)
        XCTAssertEqual(intentAfter, .userPaused)
        let holdAfterClear = await manager.isStreamSwitchPrePlayHoldActive
        XCTAssertFalse(holdAfterClear, "Clear after paused stamp must leave hold inactive")

        await MainActor.run {
            WidgetRefreshManager.setHasActiveLutheranWidgets(false)
        }
    }

    /// Explicit Play after pause must not start while a stream-switch orchestrator
    /// token is held.
    ///
    /// Protects the pause → language change → Play overlap: a paused switch that
    /// silent-stops an in-flight attach leaves ``isPlaybackStartPipelineActive``
    /// set, so status stays Connecting/Paused until pause clears the pipeline.
    /// ``userRequestedPlay()`` waits for ``waitUntilStreamSwitchOrchestrationIdle()``
    /// before ``setUserIntentToPlay()``. Internal attaching-switch ``play()`` does
    /// not wait. This check does not show the lock-screen card.
    ///
    /// - SeeAlso: ``SharedPlayerManager/userRequestedPlay()``,
    ///   ``SharedPlayerManager/beginStreamSwitchOrchestration()``,
    ///   ``SharedPlayerManager/waitUntilStreamSwitchOrchestrationIdle()``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   CODING_AGENT.md (Test Execution Patience and Fast, Reliable Test Patterns).
    func testExplicitPlayWaitsUntilPausedStreamSwitchOrchestrationFinishes() async {
        await manager.setUserPaused()
        let intentBefore = await manager.currentPlaybackIntent
        XCTAssertEqual(intentBefore, .userPaused, "Arrange: Play starts from sticky pause")

        let token = await manager._test_beginStreamSwitchOrchestration()
        // Capture the actor, not XCTestCase self: Task closures are sending
        // under Swift 6 complete concurrency.
        let playManager = manager
        let playTask = Task {
            await playManager.userRequestedPlay()
        }

        await Task.yield()
        try? await Task.sleep(for: .milliseconds(150))

        let intentWhileHeld = await manager.currentPlaybackIntent
        let visualWhileHeld = await manager.currentVisualState
        XCTAssertEqual(
            intentWhileHeld,
            .userPaused,
            "Explicit Play must not clear sticky pause while the stream-switch token is held"
        )
        XCTAssertEqual(
            visualWhileHeld,
            .userPaused,
            "Explicit Play must not stamp Connecting while the stream-switch token is held"
        )

        await manager._test_endStreamSwitchOrchestration(token)
        await playTask.value

        let intentAfter = await manager.currentPlaybackIntent
        XCTAssertTrue(
            intentAfter.isActivePlaybackIntent,
            "Explicit Play must proceed after the stream-switch orchestrator ends"
        )
    }

    /// Pause during the Play wait must not start audio after the switch finishes.
    ///
    /// - SeeAlso: ``SharedPlayerManager/userRequestedPlay()``,
    ///   ``SharedPlayerManager/stop()``,
    ///   ``SharedPlayerManager/explicitUserPauseEpoch``
    func testExplicitPlayAbortsWhenPauseArrivesDuringStreamSwitchWait() async {
        await manager.setUserPaused()
        let token = await manager._test_beginStreamSwitchOrchestration()
        let playManager = manager
        let playTask = Task {
            await playManager.userRequestedPlay()
        }

        await Task.yield()
        try? await Task.sleep(for: .milliseconds(150))
        await manager.stop()
        await manager._test_endStreamSwitchOrchestration(token)
        await playTask.value

        let intentAfter = await manager.currentPlaybackIntent
        let visualAfter = await manager.currentVisualState
        XCTAssertEqual(intentAfter, .userPaused, "Pause during the Play wait must keep sticky pause")
        XCTAssertEqual(visualAfter, .userPaused, "Pause during the Play wait must keep paused chrome")
    }

    /// Internal ``play()`` must not wait on a stream-switch token.
    ///
    /// Attaching orchestrators call ``play()`` while they still hold the token.
    /// Waiting there would deadlock the switch.
    ///
    /// - SeeAlso: ``SharedPlayerManager/play()``,
    ///   ``SharedPlayerManager/userRequestedPlay()``
    func testInternalPlayDoesNotWaitForStreamSwitchOrchestration() async {
        await manager.setUserIntentToPlay()
        let token = await manager._test_beginStreamSwitchOrchestration()
        let playManager = manager

        let finished = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await playManager.play()
                return true
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }

        await manager._test_endStreamSwitchOrchestration(token)
        XCTAssertTrue(finished, "Internal play() must finish while a stream-switch token is held")
    }

}
