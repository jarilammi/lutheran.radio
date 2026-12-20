//
//  WidgetIntentContractTests.swift
//  Lutheran RadioTests
//
//  Created by Jari Lammi on 13.7.2026.
//
//  Tier 2 pending / instant / optimistic / switch / toggle-mapping contracts (main-app host).
//  Drain and joined round-trip coverage live in sibling suites split out later.
//

import XCTest
import WidgetSurface
@testable import Lutheran_Radio

/// Main-app host contracts for App Group pending actions, instant-feedback windows,
/// optimistic widget snapshots, widget stream-switch SSOT (Darwin drain **and**
/// in-process chip language chrome), and toggle-action mapping.
///
/// Pending-action drain execution and joined optimistic→drain round-trips live in
/// ``WidgetIntentPendingDrainTests`` and ``WidgetIntentJoinedRoundTripTests``.
/// Shared host factories live in `Support/WidgetIntentContractTestSupport.swift`.
///
/// Widget-process simulation skips Darwin notify so the live XCTest-host observer cannot
/// steal the pending mailbox (``notifyMainApp(action:parameter:)``). DEBUG Darwin-attempt
/// accounting still increments so extension-shaped tests can prove a switch note was
/// requested while in-process chip tests prove ``notifyMainApp`` was never entered.
/// Keep ``RadioPlayerCoordinator`` alive across ``handleWidgetSwitchToLanguage`` — the work
/// item captures `[weak self]`.
///
/// Never calls real `WidgetCenter.reloadTimelines` or ActivityKit IPC.
///
/// - SeeAlso: ``WidgetIntentPendingDrainTests``, ``WidgetIntentJoinedRoundTripTests``,
///   `SharedPlayerManager.swift`, `RadioPlayerCoordinator.swift`,
///   docs/Widget-Functionality-Roadmap.md (Tier 2),
///   docs/cold-launch-streamplay-regression-checklist.md (§6–§7),
///   CODING_AGENT.md (fast test patterns).

final class WidgetIntentContractTests: XCTestCase {

    private let manager = SharedPlayerManager.shared

    override func setUp() async throws {
        try await super.setUp()
        await MainActor.run {
            prepareWidgetIntentContractTestIsolation()
        }
        SharedPlayerManager.removeAllLocalPlaybackKeys()
        await manager._test_resetStreamSwitchOrchestration()
        await manager.setUserIntentToPlay()
        // Discard setUp emissions so live-stream emptiness contracts (widget-process
        // suppress) do not observe buffered ``events`` yields from this suite's setUp.
        await manager._test_resetEventsStreamForIsolation()
        _ = await manager.events
    }

    override func tearDown() async throws {
        await MainActor.run {
            tearDownWidgetIntentContractTestIsolation()
        }
        await manager._test_resetStreamSwitchOrchestration()
        SharedPlayerManager.removeAllLocalPlaybackKeys()
        try await super.tearDown()
    }

    // MARK: - Pending action dedup

    /// Rapid scheduling replaces the pending tuple; only the latest `actionId` is authoritative.
    func testRapidScheduleWidgetActionReplacesPendingWithLatest() {
        let firstId = manager.scheduleWidgetAction(action: "play")
        let secondId = manager.scheduleWidgetAction(action: "pause")

        XCTAssertNotNil(firstId)
        XCTAssertNotNil(secondId)
        XCTAssertNotEqual(firstId, secondId)

        guard let pending = manager.getPendingAction() else {
            XCTFail("Expected pending action after rapid schedule")
            return
        }
        XCTAssertEqual(pending.action, "pause")
        XCTAssertEqual(pending.actionId, secondId)
    }

    /// `clearPendingAction(actionId:)` is a no-op when the ID does not match the current pending action.
    func testClearPendingActionIgnoresStaleActionId() {
        let staleId = manager.scheduleWidgetAction(action: "play")!
        let currentId = manager.scheduleWidgetAction(action: "switch", parameter: "de")!

        manager.clearPendingAction(actionId: staleId)

        guard let pending = manager.getPendingAction() else {
            XCTFail("Stale clear must not remove the newer pending action")
            return
        }
        XCTAssertEqual(pending.action, "switch")
        XCTAssertEqual(pending.parameter, "de")
        XCTAssertEqual(pending.actionId, currentId)

        manager.clearPendingAction(actionId: currentId)
        XCTAssertNil(manager.getPendingAction())
    }

    /// Providers using `getPendingActionIfFresh` must drop expired pending actions.
    func testGetPendingActionIfFreshClearsStalePendingActionTime() {
        let actionId = manager.scheduleWidgetAction(action: "play")
        XCTAssertNotNil(actionId)

        guard let defaults = UserDefaults(suiteName: "group.radio.lutheran.shared") else {
            XCTFail("App Group UserDefaults unavailable")
            return
        }
        defaults.set(Date().timeIntervalSince1970 - 31, forKey: "pendingActionTime")

        XCTAssertNil(manager.getPendingActionIfFresh(maxAge: 30))
        XCTAssertNil(manager.getPendingAction())
    }

    // MARK: - Instant feedback expiry

    /// Instant feedback still wins inside the 15 s window when it **agrees** with the
    /// settled session / live-chrome language (optimistic switch after persist).
    ///
    /// **Invariant protected:** ``loadSharedState()`` uses ``instantFeedbackLanguage``
    /// when that code is already the session language.
    ///
    /// - SeeAlso: ``SharedPlayerManager/writeInstantFeedback(language:)``,
    ///   ``SharedPlayerManager/loadSharedState()``.
    func testLoadSharedStatePrefersInstantFeedbackWithinFifteenSecondWindow() {
        SharedPlayerManager.persistWidgetSnapshot(visualState: .playing, language: "fi")
        SharedPlayerManager.writeInstantFeedback(language: "fi")

        let state = manager.loadSharedState()
        XCTAssertEqual(state.currentLanguage, "fi")
        XCTAssertTrue(state.isPlaying)
        XCTAssertFalse(state.hasError)
    }

    /// Play/pause must not let a lagging instant-feedback language override a settled
    /// session / live-chrome stream.
    ///
    /// **Invariant protected:** After session + ``homeWidgetLiveChrome`` are `et`, a
    /// leftover ``instantFeedbackLanguage`` of `sv` (planted on the suite, not via
    /// ``writeInstantFeedback(language:)``) is ignored by ``loadSharedState()``. Instant
    /// feedback remains for switch flash when the destination already matches session
    /// or chrome. The writer itself coerces — this test keeps the read gate.
    ///
    /// - SeeAlso: ``SharedPlayerManager/loadSharedState()``,
    ///   ``SharedPlayerManager/settledSessionOrHomeLiveChromeLanguages()``,
    ///   ``SharedPlayerManager/languageForLiveActivityOrWidgetOptimistic()``.
    func testLoadSharedStateDoesNotOverrideSettledEtWithDisagreeingInstantFeedbackSv() {
        SharedPlayerManager.persistWidgetSnapshot(visualState: .playing, language: "et")
        SharedPlayerManager.persistLiveActivityLanguageMirror("sv")
        plantInstantFeedbackLanguage("sv")

        XCTAssertEqual(
            SharedPlayerManager.languageForLiveActivityOrWidgetOptimistic(),
            "et",
            "Play/pause optimistic language must prefer session/live chrome over a lagging LA mirror"
        )
        let state = manager.loadSharedState()
        XCTAssertEqual(state.currentLanguage, "et")
        XCTAssertTrue(state.isPlaying)
        XCTAssertFalse(state.hasError)
    }

    /// Play/pause instant-feedback **write** must persist settled chrome, not a locale
    /// or lagging caller language.
    ///
    /// **Invariant protected:** ``writeInstantFeedback(language:)`` stores `et` when
    /// session / ``homeWidgetLiveChrome`` are `et` even if the caller passes `sv`.
    ///
    /// - SeeAlso: ``SharedPlayerManager/writeInstantFeedback(language:)``,
    ///   ``SharedPlayerManager/languageForInstantFeedbackWrite(_:)``.
    func testWriteInstantFeedbackStoresSettledEtNotCallerSv() {
        SharedPlayerManager.persistWidgetSnapshot(visualState: .playing, language: "et")

        SharedPlayerManager.writeInstantFeedback(language: "sv")

        guard let defaults = UserDefaults(suiteName: "group.radio.lutheran.shared") else {
            XCTFail("App Group UserDefaults unavailable")
            return
        }
        XCTAssertEqual(defaults.string(forKey: "instantFeedbackLanguage"), "et")
        XCTAssertEqual(manager.loadSharedState().currentLanguage, "et")
    }

    /// Empty in-process session (OI-1 extension RAM) still follows stamped live chrome.
    ///
    /// **Invariant protected:** ``languageForInstantFeedbackWrite(_:)`` re-syncs
    /// ``homeWidgetLiveChrome`` and coerces locale `sv` to chrome `et`.
    ///
    /// - SeeAlso: ``SharedPlayerManager/writeInstantFeedback(language:)``,
    ///   ``SharedPlayerManager/settledSessionOrHomeLiveChromeLanguages()``.
    func testWriteInstantFeedbackStoresLiveChromeEtWhenSessionIsEmpty() {
        SharedPlayerManager.persistWidgetSnapshot(visualState: .playing, language: "et")
        SharedPlayerManager.inMemorySessionWidgetSnapshot = nil
        XCTAssertNil(SharedPlayerManager.loadPersistedWidgetState())
        XCTAssertEqual(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror()?.currentLanguage,
            "et"
        )

        SharedPlayerManager.writeInstantFeedback(language: "sv")

        guard let defaults = UserDefaults(suiteName: "group.radio.lutheran.shared") else {
            XCTFail("App Group UserDefaults unavailable")
            return
        }
        XCTAssertEqual(defaults.string(forKey: "instantFeedbackLanguage"), "et")
        XCTAssertEqual(
            SharedPlayerManager.languageForInstantFeedbackWrite("sv"),
            "et"
        )
        XCTAssertEqual(SharedPlayerManager.languageForLiveActivityOrWidgetOptimistic(), "et")
    }

    /// Leftover in-process session `sv` must not re-plant instant feedback when
    /// ``homeWidgetLiveChrome`` is already strictly fresher `et`.
    ///
    /// **Invariant protected:** ``settledLanguageForInstantFeedback()`` prefers chrome
    /// when `updatedAt` is strictly newer than session ``lastLanguageChangeTime``.
    /// ``writeInstantFeedback(language:)`` stores `et`; ``loadSharedState()`` reads `et`.
    ///
    /// - SeeAlso: ``SharedPlayerManager/settledLanguageForInstantFeedback()``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§5.3).
    func testWriteInstantFeedbackCoercesLeftoverSessionSvWhenLiveChromeEtIsFresher() {
        plantLeftoverSessionLanguage("sv", sessionStamp: 1_000)
        plantHomeWidgetLiveChrome(language: "et", updatedAt: 2_000)

        XCTAssertEqual(SharedPlayerManager.languageForInstantFeedbackWrite("sv"), "et")
        SharedPlayerManager.writeInstantFeedback(language: "sv")

        guard let defaults = UserDefaults(suiteName: "group.radio.lutheran.shared") else {
            XCTFail("App Group UserDefaults unavailable")
            return
        }
        XCTAssertEqual(defaults.string(forKey: "instantFeedbackLanguage"), "et")
        XCTAssertEqual(manager.loadSharedState().currentLanguage, "et")
    }

    /// Play/pause **proposal** must use fresher live chrome, not leftover session ``.first``.
    ///
    /// **Invariant protected:** Leftover in-process session `sv` (older stamp) plus
    /// ``homeWidgetLiveChrome`` `et` (newer `updatedAt`) →
    /// ``languageForLiveActivityOrWidgetOptimistic()`` and
    /// ``languageForPlayPauseOptimisticWrite(resolutionLanguage:)`` return `et` **before**
    /// writer coerce. ``settledSessionOrHomeLiveChromeLanguages().first`` remains `sv`
    /// (that list is not the play/pause proposal SSOT). Home pause persists `et`.
    /// Durable LA language is unused. Writer coerce and the read ignore stay defense
    /// in depth.
    ///
    /// - SeeAlso: ``SharedPlayerManager/languageForLiveActivityOrWidgetOptimistic()``,
    ///   ``WidgetIntentExecution/languageForPlayPauseOptimisticWrite(resolutionLanguage:)``,
    ///   ``SharedPlayerManager/settledLanguageForInstantFeedback()``,
    ///   ``WidgetIntentExecution/performHomeWidgetPause()``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§5.3).
    func testPlayPauseProposalUsesFresherLiveChromeEtNotLeftoverSessionSv() async {
        plantLeftoverSessionLanguage("sv", sessionStamp: 1_000)
        plantHomeWidgetLiveChrome(language: "et", updatedAt: 2_000)
        SharedPlayerManager.persistLiveActivityLanguageMirror("sv")

        XCTAssertEqual(
            SharedPlayerManager.settledSessionOrHomeLiveChromeLanguages().first,
            "sv",
            "Session-first list still exposes leftover sv; play/pause must not use .first"
        )
        XCTAssertEqual(SharedPlayerManager.settledLanguageForInstantFeedback(), "et")
        XCTAssertEqual(SharedPlayerManager.languageForLiveActivityOrWidgetOptimistic(), "et")
        XCTAssertEqual(
            WidgetIntentExecution.languageForPlayPauseOptimisticWrite(resolutionLanguage: "sv"),
            "et"
        )
        XCTAssertEqual(WidgetIntentExecution.languageForPlayPauseOptimisticWrite(), "et")

        await WidgetIntentExecution.performHomeWidgetPause()

        guard let defaults = UserDefaults(suiteName: "group.radio.lutheran.shared") else {
            XCTFail("App Group UserDefaults unavailable")
            return
        }
        XCTAssertEqual(defaults.string(forKey: "instantFeedbackLanguage"), "et")
        XCTAssertEqual(SharedPlayerManager.loadPersistedWidgetState()?.currentLanguage, "et")
        XCTAssertEqual(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror()?.currentLanguage,
            "et"
        )
        XCTAssertEqual(manager.loadSharedState().currentLanguage, "et")
        XCTAssertEqual(
            SharedPlayerManager.loadLiveActivityLanguageMirror(),
            "et",
            "Optimistic pause must warm the durable LA language mirror from freshness-settled et"
        )
    }

    /// Older chrome must not beat a fresher session `et` (ties stay session).
    ///
    /// **Invariant protected:** Leftover ``instantFeedbackLanguage`` `sv` is ignored
    /// when session `et` is fresher or tied vs chrome.
    func testLoadSharedStateKeepsFresherSessionEtWhenChromeAndInstantFeedbackAreSv() {
        plantLeftoverSessionLanguage("et", sessionStamp: 2_000)
        plantHomeWidgetLiveChrome(language: "sv", updatedAt: 1_000)
        plantInstantFeedbackLanguage("sv")

        XCTAssertEqual(SharedPlayerManager.languageForInstantFeedbackWrite("sv"), "et")
        XCTAssertEqual(SharedPlayerManager.languageForLiveActivityOrWidgetOptimistic(), "et")
        XCTAssertEqual(manager.loadSharedState().currentLanguage, "et")

        plantLeftoverSessionLanguage("et", sessionStamp: 1_500)
        plantHomeWidgetLiveChrome(language: "sv", updatedAt: 1_500)
        plantInstantFeedbackLanguage("sv")
        XCTAssertEqual(SharedPlayerManager.settledLanguageForInstantFeedback(), "et")
        XCTAssertEqual(SharedPlayerManager.languageForLiveActivityOrWidgetOptimistic(), "et")
        XCTAssertEqual(manager.loadSharedState().currentLanguage, "et")
    }

    /// Optimistic switch destination still flashes when it already matches fresher chrome.
    ///
    /// **Invariant protected:** Caller `fi` is stored when chrome is already fresher `fi`
    /// even if leftover session is `sv`.
    func testWriteInstantFeedbackStoresFresherChromeFiWhenCallerProposesSwitchDestination() {
        plantLeftoverSessionLanguage("sv", sessionStamp: 1_000)
        plantHomeWidgetLiveChrome(language: "fi", updatedAt: 2_000)

        XCTAssertEqual(SharedPlayerManager.languageForInstantFeedbackWrite("fi"), "fi")
        SharedPlayerManager.writeInstantFeedback(language: "fi")

        guard let defaults = UserDefaults(suiteName: "group.radio.lutheran.shared") else {
            XCTFail("App Group UserDefaults unavailable")
            return
        }
        XCTAssertEqual(defaults.string(forKey: "instantFeedbackLanguage"), "fi")
        XCTAssertEqual(manager.loadSharedState().currentLanguage, "fi")
    }

    /// ``executeOptimisticToggle(plan:language:)`` must persist `et` instant feedback
    /// (and not restamp chrome as `sv`) when the caller language is locale `sv` and
    /// live chrome is already `et`.
    ///
    /// **Invariant protected:** Play/pause coerce happens before
    /// ``persistOptimisticWidgetSnapshot`` so empty extension RAM cannot plant locale
    /// into session + ``homeWidgetLiveChrome``.
    ///
    /// - SeeAlso: ``WidgetIntentExecution/executeOptimisticToggle(plan:language:)``,
    ///   ``SharedPlayerManager/languageForInstantFeedbackWrite(_:)``.
    func testExecuteOptimisticTogglePauseCoercesCallerSvToLiveChromeEt() async {
        SharedPlayerManager.persistWidgetSnapshot(visualState: .playing, language: "et")
        SharedPlayerManager.inMemorySessionWidgetSnapshot = nil
        SharedPlayerManager.persistLiveActivityLanguageMirror("sv")

        let plan = WidgetIntentCoordinators.planHomeWidgetToggle(from: .playing)
        XCTAssertEqual(plan.action, .pause)
        await WidgetIntentExecution.executeOptimisticToggle(plan: plan, language: "sv")

        guard let defaults = UserDefaults(suiteName: "group.radio.lutheran.shared") else {
            XCTFail("App Group UserDefaults unavailable")
            return
        }
        XCTAssertEqual(defaults.string(forKey: "instantFeedbackLanguage"), "et")
        XCTAssertEqual(SharedPlayerManager.loadPersistedWidgetState()?.currentLanguage, "et")
        XCTAssertEqual(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror()?.currentLanguage,
            "et"
        )
        XCTAssertEqual(manager.loadSharedState().currentLanguage, "et")
    }

    /// Home Play from pause keeps the home pause hold and records a fresh-attach Live Activity visual.
    ///
    /// **Invariant protected:** ``planHomeWidgetPlay(from: .userPaused)`` leaves
    /// ``homeWidgetLiveChrome`` on ``.userPaused``. ``lastPushedContent.visualState`` is the
    /// planner’s result. This host has no retained item, so
    /// ``canSoftResumeSameStreamForPlayChrome()`` is false and the record is ``.prePlay``.
    /// ``.prePlay`` is the record that sets ``explicitFreshAttachPlayAllowsIneligibleVisual``
    /// for the later audible publish. Soft-resume is a different record: ``.playing``
    /// clears the flag before the mailbox, and this host does not cover that row.
    /// A following pause plan sets ``lastPushedContent`` to ``.userPaused``, which clears
    /// that flag. This does not prove the card. The home pause hold in this test is the
    /// optimistic stamp. It does not show ``retainHomeWidgetPauseHoldUntilAudible``
    /// staying true until ``setPlaying()`` — that boolean is cleared when the mailbox returns.
    ///
    /// - SeeAlso: ``WidgetIntentExecution/executeOptimisticToggle(plan:language:)``,
    ///   ``WidgetIntentCoordinators/optimisticLiveActivityVisualForTogglePlan(plan:canSoftResumeSameStream:)``,
    ///   ``RadioLiveActivityManager/recordOptimisticToggleContent(visualState:actorProgramMetadata:actorLanguage:)``,
    ///   ``RadioLiveActivityManager/shouldSuppressConnectingContentPushWhileIneligible(isRequestEligible:ownedVisual:candidateVisual:explicitFreshAttachPlay:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md (explicit Play visual).
    @MainActor
    func testExecuteOptimisticToggleHomePlayFromPauseRecordsFreshAttachLiveActivityVisual() async {
        SharedPlayerManager.clearHomeWidgetLiveChromeMirror()
        RadioLiveActivityManager.shared._test_clearLastPushedContent()

        let playPlan = WidgetIntentCoordinators.planHomeWidgetPlay(from: .userPaused)
        XCTAssertEqual(playPlan.targetVisualState, .userPaused)
        let expectedLiveActivity = WidgetIntentCoordinators.optimisticLiveActivityVisualForTogglePlan(
            plan: playPlan,
            canSoftResumeSameStream: false
        )
        XCTAssertEqual(expectedLiveActivity, .prePlay)

        await WidgetIntentExecution.executeOptimisticToggle(plan: playPlan, language: "sv")

        XCTAssertEqual(
            SharedPlayerManager.loadHomeWidgetLiveChromeMirror()?.visualState,
            .userPaused,
            "Home Play from pause must keep the pause hold until the station is audible"
        )
        XCTAssertEqual(
            RadioLiveActivityManager.shared.lastPushedContent?.visualState,
            expectedLiveActivity,
            ".prePlay is the record that sets explicitFreshAttachPlayAllowsIneligibleVisual"
        )

        let pausePlan = WidgetIntentCoordinators.planHomeWidgetPause()
        await WidgetIntentExecution.executeOptimisticToggle(plan: pausePlan, language: "sv")
        XCTAssertEqual(
            RadioLiveActivityManager.shared.lastPushedContent?.visualState,
            .userPaused,
            ".userPaused clears explicitFreshAttachPlayAllowsIneligibleVisual"
        )
    }

    /// Instant feedback remains the language signal when no session or live chrome exists.
    func testLoadSharedStateUsesInstantFeedbackWhenNoSettledSessionOrLiveChrome() {
        SharedPlayerManager.removeAllLocalPlaybackKeys()
        SharedPlayerManager.writeInstantFeedback(language: "fi")

        let state = manager.loadSharedState()
        XCTAssertEqual(state.currentLanguage, "fi")
    }

    /// Widget-process pause of a settled `et` session must write `et` instant feedback
    /// even when the durable LA language mirror still holds `sv`.
    ///
    /// **Invariant protected:** ``handleWidgetStop()`` uses
    /// ``languageForLiveActivityOrWidgetOptimistic()`` (freshness-settled session /
    /// live chrome, not a lagging LA mirror).
    ///
    /// - SeeAlso: ``SharedPlayerManager/handleWidgetStop()``,
    ///   ``SharedPlayerManager/writeInstantFeedback(language:)``.
    func testHandleWidgetStopWritesInstantFeedbackMatchingSettledEtNotLaggingSv() async {
        SharedPlayerManager.persistWidgetSnapshot(visualState: .playing, language: "et")
        SharedPlayerManager.persistLiveActivityLanguageMirror("sv")

        await manager.handleWidgetStop()

        guard let defaults = UserDefaults(suiteName: "group.radio.lutheran.shared") else {
            XCTFail("App Group UserDefaults unavailable")
            return
        }
        XCTAssertEqual(defaults.string(forKey: "instantFeedbackLanguage"), "et")
        XCTAssertEqual(manager.loadSharedState().currentLanguage, "et")
    }

    func testLoadSharedStateFallsBackAfterInstantFeedbackExpiry() {
        SharedPlayerManager.persistWidgetSnapshot(visualState: .userPaused, language: "en")

        guard let defaults = UserDefaults(suiteName: "group.radio.lutheran.shared") else {
            XCTFail("App Group UserDefaults unavailable")
            return
        }
        defaults.set(true, forKey: "isInstantFeedback")
        defaults.set("fi", forKey: "instantFeedbackLanguage")
        defaults.set(Date().timeIntervalSince1970 - 16, forKey: "instantFeedbackTime")

        let state = manager.loadSharedState()
        XCTAssertEqual(state.currentLanguage, "en")
        XCTAssertFalse(state.isPlaying)
        XCTAssertNil(defaults.object(forKey: "isInstantFeedback"))
    }

    // MARK: - Optimistic persist contract

    func testPersistOptimisticWidgetSnapshotWritesSnapshotWithoutPlayerEventYield() async {
        SharedPlayerManager._test_setSimulateWidgetProcessContext(true)
        defer { SharedPlayerManager._test_setSimulateWidgetProcessContext(false) }

        let liveStream = await manager.events
        let collectionTask = Task<[PlayerEvent], Never> {
            var collected: [PlayerEvent] = []
            for await event in liveStream {
                if Task.isCancelled { break }
                collected.append(event)
                if collected.count >= 1 { break }
            }
            return collected
        }

        await Task.yield()
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(100))

        SharedPlayerManager.shared.persistOptimisticWidgetSnapshot(.playing, language: "de")
        await manager.emit(.visualStateDidChange(.playing))

        await Task.yield()
        try? await Task.sleep(for: .milliseconds(100))
        collectionTask.cancel()
        try? await Task.sleep(for: .milliseconds(150))
        let streamEvents = await collectionTask.value

        XCTAssertTrue(streamEvents.isEmpty, "Widget process must suppress AsyncStream yields")

        let snapshot = SharedPlayerManager.loadPersistedWidgetState()
        XCTAssertEqual(snapshot?.visualState, .playing)
        XCTAssertEqual(snapshot?.currentLanguage, "de")

        SharedPlayerManager._test_setSimulateWidgetProcessContext(false)
        await manager.setUserPaused()

        let authoritative = SharedPlayerManager.loadPersistedWidgetState()
        XCTAssertEqual(authoritative?.visualState, .userPaused)
    }

    func testAuthoritativeSaveDoesNotClearUnprocessedPendingAction() async {
        SharedPlayerManager._test_setSimulateWidgetProcessContext(true)
        let actionId = manager.scheduleWidgetAction(action: "play")!
        SharedPlayerManager.shared.persistOptimisticWidgetSnapshot(.playing, language: "sv")
        SharedPlayerManager._test_setSimulateWidgetProcessContext(false)

        await manager.setUserPaused()

        guard let pending = manager.getPendingAction() else {
            XCTFail("Authoritative save must not clear an unprocessed pending action")
            return
        }
        XCTAssertEqual(pending.action, "play")
        XCTAssertEqual(pending.actionId, actionId)
    }

    // MARK: - Widget switch SSOT regression (checklist §6)

    /// Widget pause → language switch must preserve `.userPaused` in the optimistic snapshot
    /// (2026-06-12 desync fix) and schedule a single fresh pending switch.
    ///
    /// Widget-process simulation skips Darwin notify (`notifyMainApp`) so the live XCTest-host
    /// ``ViewController`` observer cannot UITestMode-clear the mailbox before this assertion.
    /// Darwin round-trip is covered separately in ``WidgetIntentPendingDrainTests``.
    ///
    /// - SeeAlso: ``SharedPlayerManager/switchToStream(_:)``,
    ///   ``SharedPlayerManager/notifyMainApp(action:parameter:)``,
    ///   ``_test_setSimulateWidgetProcessContext(_:)``,
    ///   docs/cold-launch-streamplay-regression-checklist.md (§6).
    func testWidgetSwitchPreservesUserPausedVisualInOptimisticSnapshot() async {
        let streams = manager.availableStreams
        guard streams.count >= 2 else {
            XCTFail("Catalog must include ≥2 streams")
            return
        }

        let source = streams[0]
        let target = streams[1]

        SharedPlayerManager.persistWidgetSnapshot(visualState: .userPaused, language: source.languageCode)

        SharedPlayerManager._test_setSimulateWidgetProcessContext(true)
        defer { SharedPlayerManager._test_setSimulateWidgetProcessContext(false) }

        SharedPlayerManager._test_resetDarwinNotifyAccounting()
        await manager.switchToStream(target)

        guard let pending = manager.getPendingActionIfFresh() else {
            XCTFail("Widget switch must schedule a pending switch action")
            return
        }
        XCTAssertEqual(pending.action, "switch")
        XCTAssertEqual(pending.parameter, target.languageCode)
        XCTAssertGreaterThan(
            SharedPlayerManager._test_darwinNotifyAttemptCount,
            0,
            "Extension-shaped switch must enter notifyMainApp (Darwin post skipped under widget-process simulation)"
        )
        XCTAssertEqual(
            SharedPlayerManager._test_lastDarwinNotifyAction,
            "switch",
            "Extension-shaped switch must request Darwin radio.lutheran.widget.action for switch"
        )

        let snapshot = SharedPlayerManager.loadPersistedWidgetState()
        XCTAssertEqual(snapshot?.visualState, .userPaused)
        XCTAssertEqual(snapshot?.currentLanguage, target.languageCode)

        // Isolation lock: same-process Darwin must not have stolen the mailbox after a yield.
        await Task.yield()
        XCTAssertNotNil(
            manager.getPendingActionIfFresh(),
            "Widget-process simulation must not Darwin-loop-clear pending in the unit host"
        )
    }

    /// Active-play widget-path switch stamps Connecting (``.prePlay``) + destination language on
    /// the optimistic session snapshot — never mid-switch ``.playing``.
    ///
    /// - SeeAlso: ``WidgetIntentCoordinators/optimisticLiveActivityVisualForStreamSwitch(from:)``,
    ///   docs/Widget-Presentation-Dataflow.md.
    func testWidgetSwitchFromPlayingUsesConnectingOptimisticSnapshot() async {
        let streams = manager.availableStreams
        guard streams.count >= 2 else { return }

        let source = streams[0]
        let target = streams[1]

        SharedPlayerManager.persistWidgetSnapshot(visualState: .playing, language: source.languageCode)

        SharedPlayerManager._test_setSimulateWidgetProcessContext(true)
        defer { SharedPlayerManager._test_setSimulateWidgetProcessContext(false) }

        SharedPlayerManager._test_resetDarwinNotifyAccounting()
        await manager.switchToStream(target)

        guard let pending = manager.getPendingActionIfFresh() else {
            XCTFail("Widget switch must schedule a pending switch action")
            return
        }
        XCTAssertEqual(pending.action, "switch")
        XCTAssertEqual(pending.parameter, target.languageCode)
        XCTAssertGreaterThan(
            SharedPlayerManager._test_darwinNotifyAttemptCount,
            0,
            "Extension-shaped playing switch must still enter notifyMainApp"
        )
        XCTAssertEqual(SharedPlayerManager._test_lastDarwinNotifyAction, "switch")

        let snapshot = SharedPlayerManager.loadPersistedWidgetState()
        XCTAssertEqual(
            snapshot?.visualState,
            .prePlay,
            "Active-play switch must not claim destination playing during attach hold"
        )
        XCTAssertEqual(snapshot?.currentLanguage, target.languageCode)
    }

    /// Main-app reconciliation for an explicit-paused widget switch updates the engine model
    /// without auto-resume (`switchToStreamFromWidget` paused branch).
    ///
    /// Protects: paused widget/LA language switch must not auto-resume. Intent stays
    /// `.userPaused`; engine model advances; in-app chrome paints visual SSOT grey
    /// (`lastAppliedVisualState == .userPaused`). No `play()` / `userRequestedPlay()`
    /// from the blocked branch.
    ///
    /// Holds the coordinator until the queued ``handleWidgetSwitchToLanguage`` work item
    /// finishes — the work item captures `[weak self]`, so a `MainActor.run` local would
    /// deinit before `DispatchQueue.main.async` ran and the switch would no-op.
    /// Catalog ``streamForLanguageCode`` is not engine selection; this asserts
    /// ``DirectStreamingPlayer/selectedStream``.
    ///
    /// - SeeAlso: ``RadioPlayerCoordinator/handleWidgetSwitchToLanguage(_:actionId:)``,
    ///   ``RadioPlayerCoordinator/paintBlockedSwitchChromeFromSSOTIfIntentStillNotActive()``,
    ///   ``SharedPlayerManager/_test_setSimulateWidgetProcessContext(_:)``,
    ///   docs/cold-launch-streamplay-regression-checklist.md (§6.12).
    @MainActor
    func testPausedWidgetSwitchReconciliationPreservesIntentAndUpdatesStreamModel() async {
        let streams = manager.availableStreams
        guard streams.count >= 2 else {
            XCTFail("Catalog must include ≥2 streams")
            return
        }

        let target = streams[1]
        await manager.setUserPaused()

        SharedPlayerManager._test_setSimulateWidgetProcessContext(true)
        manager.persistOptimisticWidgetSnapshot(.userPaused, language: streams[0].languageCode)
        await manager.switchToStream(target)
        SharedPlayerManager._test_setSimulateWidgetProcessContext(false)

        guard let pending = manager.getPendingActionIfFresh() else {
            XCTFail("Expected pending switch after widget path")
            return
        }

        let coordinator = RadioPlayerCoordinator(
            backgroundImageController: BackgroundImageController(),
            streamingPlayer: DirectStreamingPlayer.shared
        )
        coordinator.handleWidgetSwitchToLanguage(target.languageCode, actionId: pending.actionId)

        let pendingCleared = await waitUntilWidgetIntentCondition {
            manager.getPendingAction() == nil
        }
        XCTAssertTrue(pendingCleared, "Coordinator must clear pending switch after paused reconciliation")

        let intent = await manager.currentPlaybackIntent
        let visual = await manager.currentVisualState
        XCTAssertEqual(intent, .userPaused)
        XCTAssertEqual(visual, .userPaused)
        XCTAssertEqual(
            coordinator.lastAppliedVisualState,
            .userPaused,
            "Still-paused widget switch must paint visual SSOT .userPaused (no auto-resume chrome)"
        )
        XCTAssertEqual(
            DirectStreamingPlayer.shared.selectedStream.languageCode,
            target.languageCode,
            "Paused widget switch must update the engine stream model"
        )
        _ = coordinator
    }

    /// Presentable in-process Live Activity chip switch paints coordinator language chrome
    /// without writing a pending Darwin `"switch"` action.
    ///
    /// Protects: after `#114`, `LiveActivityIntent` / `AudioPlaybackIntent` hosts run
    /// ``WidgetIntentExecution/executeInProcessStreamSwitch`` inside the main app. Engine
    /// + snapshot move; flags / needle must follow via
    /// ``RadioPlayerCoordinator/syncLanguageChromeFromChosenStream(_:isAttaching:)``.
    /// This is the production presentable-app path, not Darwin drain
    /// (``testPausedWidgetSwitchReconciliationPreservesIntentAndUpdatesStreamModel``).
    /// UITestMode still skips ActivityKit / network; it must not hide chrome sync.
    ///
    /// - SeeAlso: ``WidgetIntentExecution/executeLiveActivityStreamSwitch(languageCode:)``,
    ///   ``RadioPlayerCoordinator/inProcessLanguageChromeOwner``,
    ///   docs/Widget-Presentation-Dataflow.md (Main-App Chrome Authority).
    @MainActor
    func testInProcessStreamSwitchSyncsMainAppLanguageChromeWithoutPendingDarwin() async {
        let streams = manager.availableStreams
        guard streams.count >= 2 else {
            XCTFail("Catalog must include ≥2 streams")
            return
        }

        let source = streams[0]
        let target = streams[1]
        guard let targetIndex = DirectStreamingPlayer.availableStreams.firstIndex(where: {
            $0.languageCode == target.languageCode
        }) else {
            XCTFail("Target stream must exist in the catalog")
            return
        }

        await manager.setUserPaused()
        await DirectStreamingPlayer.shared.setSelectedStreamModelOnly(to: source)

        let viewModel = PlayerViewModel()
        viewModel.selectedStreamIndex = 0
        let coordinator = RadioPlayerCoordinator(
            backgroundImageController: BackgroundImageController(),
            streamingPlayer: DirectStreamingPlayer.shared
        )
        coordinator.viewModel = viewModel
        coordinator.selectedStreamIndex = 0

        XCTAssertNil(manager.getPendingAction(), "Precondition: no leftover pending action")

        SharedPlayerManager._test_resetDarwinNotifyAccounting()
        let switched = await WidgetIntentExecution.executeLiveActivityStreamSwitch(
            languageCode: target.languageCode
        )
        XCTAssertTrue(switched, "In-process Live Activity switch must resolve the catalog stream")

        assertNoPendingDarwinSwitchNote(manager: manager)
        XCTAssertEqual(
            coordinator.selectedStreamIndex,
            targetIndex,
            "In-process chip switch must move the in-app flag highlight"
        )
        XCTAssertEqual(
            viewModel.selectedStreamIndex,
            targetIndex,
            "In-process chip switch must move the language-selector needle"
        )
        XCTAssertEqual(
            DirectStreamingPlayer.shared.selectedStream.languageCode,
            target.languageCode,
            "In-process chip switch must still update the engine stream model"
        )

        SharedPlayerManager._test_resetDarwinNotifyAccounting()
        let again = await WidgetIntentExecution.executeLiveActivityStreamSwitch(
            languageCode: target.languageCode
        )
        XCTAssertTrue(again, "Same-language in-process chip must stay idempotent")
        assertNoPendingDarwinSwitchNote(manager: manager)
        XCTAssertEqual(coordinator.selectedStreamIndex, targetIndex)
        XCTAssertEqual(viewModel.selectedStreamIndex, targetIndex)
        _ = coordinator
    }

    /// Active-intent in-process chip switch also syncs coordinator chrome without Darwin.
    ///
    /// Protects: attaching chips (Connecting hold + internal `play()`) must not leave
    /// flags on the last in-app tap. Same chrome owner as the paused test; `isAttaching`
    /// defers decorative background instead of applying immediately.
    ///
    /// - SeeAlso: ``testInProcessStreamSwitchSyncsMainAppLanguageChromeWithoutPendingDarwin``.
    @MainActor
    func testInProcessStreamSwitchWhileAttachingSyncsMainAppLanguageChromeWithoutPendingDarwin() async {
        let streams = manager.availableStreams
        guard streams.count >= 2 else {
            XCTFail("Catalog must include ≥2 streams")
            return
        }

        let source = streams[0]
        let target = streams[1]
        guard let targetIndex = DirectStreamingPlayer.availableStreams.firstIndex(where: {
            $0.languageCode == target.languageCode
        }) else {
            XCTFail("Target stream must exist in the catalog")
            return
        }

        await manager.setUserIntentToPlay()
        await DirectStreamingPlayer.shared.setSelectedStreamModelOnly(to: source)

        let viewModel = PlayerViewModel()
        viewModel.selectedStreamIndex = 0
        let coordinator = RadioPlayerCoordinator(
            backgroundImageController: BackgroundImageController(),
            streamingPlayer: DirectStreamingPlayer.shared
        )
        coordinator.viewModel = viewModel
        coordinator.selectedStreamIndex = 0

        XCTAssertNil(manager.getPendingAction(), "Precondition: no leftover pending action")

        SharedPlayerManager._test_resetDarwinNotifyAccounting()
        let switched = await WidgetIntentExecution.executeLiveActivityStreamSwitch(
            languageCode: target.languageCode
        )
        XCTAssertTrue(switched)

        assertNoPendingDarwinSwitchNote(manager: manager)
        XCTAssertEqual(coordinator.selectedStreamIndex, targetIndex)
        XCTAssertEqual(viewModel.selectedStreamIndex, targetIndex)
        XCTAssertEqual(
            DirectStreamingPlayer.shared.selectedStream.languageCode,
            target.languageCode
        )
        _ = coordinator
    }

    /// Paused in-process chip stamps destination language before optimistic last-pushed.
    ///
    /// Protects: ``executeLiveActivityStreamSwitch`` used to publish optimistic ContentState
    /// then call ``ensureAuthoritativeLanguageContentIfNeeded()`` while
    /// ``liveActivityLanguageCodeForContentPush()`` still named the prior stream (actor
    /// stamp happened later in ``executeInProcessStreamSwitch``). Language ensure then
    /// reversed to the previous station. Dest must already be stamped when last-pushed
    /// is recorded. Does **not** write Darwin. Does **not** invent `.playing`.
    ///
    /// - SeeAlso: ``WidgetIntentExecution/executeLiveActivityStreamSwitch(languageCode:)``,
    ///   ``SharedPlayerManager/stampStreamSwitchDestinationLanguage(_:)``,
    ///   ``testInProcessStreamSwitchSyncsMainAppLanguageChromeWithoutPendingDarwin``.
    @MainActor
    func testInProcessChipSwitchStampsDestinationLanguageBeforeOptimisticLastPushed() async {
        let streams = manager.availableStreams
        guard streams.count >= 2 else {
            XCTFail("Catalog must include ≥2 streams")
            return
        }

        let source = streams[0]
        let target = streams[1]

        await manager.setUserPaused()
        await DirectStreamingPlayer.shared.setSelectedStreamModelOnly(to: source)

        XCTAssertNotEqual(
            source.languageCode,
            target.languageCode,
            "Precondition: chip destination must differ from the selected stream"
        )
        XCTAssertEqual(
            DirectStreamingPlayer.shared.selectedStream.languageCode,
            source.languageCode
        )

        SharedPlayerManager._test_resetDarwinNotifyAccounting()
        let switched = await WidgetIntentExecution.executeLiveActivityStreamSwitch(
            languageCode: target.languageCode
        )
        XCTAssertTrue(switched)

        assertNoPendingDarwinSwitchNote(manager: manager)
        XCTAssertEqual(
            RadioLiveActivityManager.shared.lastPushedContent?.currentLanguage,
            target.languageCode,
            "Optimistic last-pushed must record the chip destination"
        )
        XCTAssertEqual(
            RadioLiveActivityManager.shared.languageForContentPushAtOptimisticStreamSwitch,
            target.languageCode,
            "Dest must already be stamped when optimistic last-pushed is recorded so language ensure cannot reverse to \(source.languageCode)"
        )
    }

    /// Attaching in-process chip stamps destination language before optimistic last-pushed.
    ///
    /// Same dest-before-ensure contract as the paused chip. When owned visual is still
    /// Connecting, ``beginAttachingStreamSwitchPrePlayHold(languageCode:)`` makes the hold
    /// visible before the optimistic update. ``executeInProcessStreamSwitch`` still runs
    /// ``resetToPrePlayForNewStream`` once for the start pipeline and prior metadata.
    /// Does **not** invent `.playing`.
    ///
    /// - SeeAlso: ``testInProcessChipSwitchStampsDestinationLanguageBeforeOptimisticLastPushed``.
    @MainActor
    func testInProcessChipSwitchWhileAttachingStampsDestinationLanguageBeforeOptimisticLastPushed() async {
        let streams = manager.availableStreams
        guard streams.count >= 2 else {
            XCTFail("Catalog must include ≥2 streams")
            return
        }

        let source = streams[0]
        let target = streams[1]

        await manager.setUserIntentToPlay()
        await DirectStreamingPlayer.shared.setSelectedStreamModelOnly(to: source)

        SharedPlayerManager._test_resetDarwinNotifyAccounting()
        let switched = await WidgetIntentExecution.executeLiveActivityStreamSwitch(
            languageCode: target.languageCode
        )
        XCTAssertTrue(switched)

        assertNoPendingDarwinSwitchNote(manager: manager)
        XCTAssertEqual(
            RadioLiveActivityManager.shared.lastPushedContent?.currentLanguage,
            target.languageCode
        )
        XCTAssertEqual(
            RadioLiveActivityManager.shared.languageForContentPushAtOptimisticStreamSwitch,
            target.languageCode,
            "Attaching chip must stamp dest before optimistic last-pushed / language ensure"
        )
    }

    /// Ineligible playing-chip optimistic last-pushed keeps owned `.playing` with dest
    /// language and cleared metadata. Durable toggle mirror matches playing (not Connecting).
    ///
    /// Protects: ``publishOptimisticStreamSwitchLanguageChrome`` used to map playing →
    /// Connecting even while request-ineligible. Apple applied dest+Connecting; later
    /// `.playing` over that Connecting did not apply under lock. Does **not** invent
    /// `.playing`. Does **not** write Darwin. XCTest is not lock-screen paint.
    ///
    /// - SeeAlso: ``RadioLiveActivityManager/optimisticLiveActivityVisualForStreamSwitchContent(surfaceVisual:isRequestEligible:ownedVisual:)``,
    ///   ``testInProcessChipSwitchStampsDestinationLanguageBeforeOptimisticLastPushed``.
    @MainActor
    func testIneligiblePlayingChipOptimisticLastPushedKeepsOwnedPlayingVisual() async {
        let streams = manager.availableStreams
        guard streams.count >= 2 else {
            XCTFail("Catalog must include ≥2 streams")
            return
        }

        let source = streams[0]
        let target = streams[1]
        await DirectStreamingPlayer.shared.setSelectedStreamModelOnly(to: source)
        SharedPlayerManager.persistWidgetSnapshot(
            visualState: .playing,
            language: source.languageCode
        )
        manager.persistOptimisticWidgetSnapshot(.playing, language: source.languageCode)
        SharedPlayerManager.persistLiveActivityToggleVisualStateMirror(.playing)
        RadioLiveActivityManager.shared._test_setInteractiveLiveActivityRequestEligibleOverride(false)
        defer {
            RadioLiveActivityManager.shared._test_setInteractiveLiveActivityRequestEligibleOverride(nil)
        }

        SharedPlayerManager._test_resetDarwinNotifyAccounting()
        let switched = await WidgetIntentExecution.executeLiveActivityStreamSwitch(
            languageCode: target.languageCode
        )
        XCTAssertTrue(switched)

        assertNoPendingDarwinSwitchNote(manager: manager)
        XCTAssertEqual(
            RadioLiveActivityManager.shared.lastPushedContent?.visualState,
            .playing,
            "Ineligible playing-chip last-pushed must keep owned playing"
        )
        XCTAssertEqual(
            RadioLiveActivityManager.shared.lastPushedContent?.currentLanguage,
            target.languageCode,
            "Dest language must still land on last-pushed"
        )
        XCTAssertNil(
            RadioLiveActivityManager.shared.lastPushedContent?.streamMetadata,
            "Playing-chip dest apply must clear prior-stream ICY"
        )
        XCTAssertEqual(
            SharedPlayerManager.loadLiveActivityToggleVisualStateMirror(),
            .playing,
            "Durable toggle mirror must match the kept playing glyph, not Connecting"
        )
        XCTAssertEqual(
            RadioLiveActivityManager.shared.languageForContentPushAtOptimisticStreamSwitch,
            target.languageCode
        )
    }

    /// Eligible playing-chip optimistic last-pushed still uses Connecting.
    ///
    /// Presentable honesty: destination language advances without claiming audible
    /// playback on a stream that has not attached. Does **not** invent `.playing`.
    @MainActor
    func testEligiblePlayingChipOptimisticLastPushedUsesConnecting() async {
        let streams = manager.availableStreams
        guard streams.count >= 2 else {
            XCTFail("Catalog must include ≥2 streams")
            return
        }

        let source = streams[0]
        let target = streams[1]
        await DirectStreamingPlayer.shared.setSelectedStreamModelOnly(to: source)
        SharedPlayerManager.persistWidgetSnapshot(
            visualState: .playing,
            language: source.languageCode
        )
        manager.persistOptimisticWidgetSnapshot(.playing, language: source.languageCode)
        SharedPlayerManager.persistLiveActivityToggleVisualStateMirror(.playing)
        RadioLiveActivityManager.shared._test_setInteractiveLiveActivityRequestEligibleOverride(true)
        defer {
            RadioLiveActivityManager.shared._test_setInteractiveLiveActivityRequestEligibleOverride(nil)
        }

        SharedPlayerManager._test_resetDarwinNotifyAccounting()
        let switched = await WidgetIntentExecution.executeLiveActivityStreamSwitch(
            languageCode: target.languageCode
        )
        XCTAssertTrue(switched)

        assertNoPendingDarwinSwitchNote(manager: manager)
        XCTAssertEqual(
            RadioLiveActivityManager.shared.lastPushedContent?.visualState,
            .prePlay,
            "Eligible playing-chip last-pushed must stay Connecting"
        )
        XCTAssertEqual(
            RadioLiveActivityManager.shared.lastPushedContent?.currentLanguage,
            target.languageCode
        )
        XCTAssertNil(RadioLiveActivityManager.shared.lastPushedContent?.streamMetadata)
        XCTAssertEqual(
            SharedPlayerManager.loadLiveActivityToggleVisualStateMirror(),
            .prePlay,
            "Eligible playing-chip toggle mirror must match Connecting"
        )
    }

    /// Paused-chip optimistic last-pushed stays paused regardless of request eligibility.
    @MainActor
    func testPausedChipOptimisticLastPushedStaysPausedWhileIneligible() async {
        let streams = manager.availableStreams
        guard streams.count >= 2 else {
            XCTFail("Catalog must include ≥2 streams")
            return
        }

        let source = streams[0]
        let target = streams[1]
        await manager.setUserPaused()
        await DirectStreamingPlayer.shared.setSelectedStreamModelOnly(to: source)
        SharedPlayerManager.persistWidgetSnapshot(
            visualState: .userPaused,
            language: source.languageCode
        )
        SharedPlayerManager.persistLiveActivityToggleVisualStateMirror(.userPaused)
        RadioLiveActivityManager.shared._test_setInteractiveLiveActivityRequestEligibleOverride(false)
        defer {
            RadioLiveActivityManager.shared._test_setInteractiveLiveActivityRequestEligibleOverride(nil)
        }

        SharedPlayerManager._test_resetDarwinNotifyAccounting()
        let switched = await WidgetIntentExecution.executeLiveActivityStreamSwitch(
            languageCode: target.languageCode
        )
        XCTAssertTrue(switched)

        assertNoPendingDarwinSwitchNote(manager: manager)
        XCTAssertEqual(
            RadioLiveActivityManager.shared.lastPushedContent?.visualState,
            .userPaused,
            "Paused chip must not invent Connecting or playing"
        )
        XCTAssertEqual(
            RadioLiveActivityManager.shared.lastPushedContent?.currentLanguage,
            target.languageCode
        )
        XCTAssertEqual(
            SharedPlayerManager.loadLiveActivityToggleVisualStateMirror(),
            .userPaused
        )
    }

    /// Home-widget in-process chip switch is the same no-note path as Live Activity chips.
    ///
    /// Protects: ``SwitchStreamIntent`` hosted as ``AudioPlaybackIntent`` must not write
    /// `pendingAction*` or Darwin. Flags / needle still follow the destination without
    /// a Darwin drain through ``handleWidgetSwitchToLanguage``.
    ///
    /// - SeeAlso: ``WidgetIntentExecution/executeHomeWidgetStreamSwitch(languageCode:)``,
    ///   ``testInProcessStreamSwitchSyncsMainAppLanguageChromeWithoutPendingDarwin``.
    @MainActor
    func testInProcessHomeWidgetStreamSwitchSyncsMainAppLanguageChromeWithoutPendingDarwin() async {
        let streams = manager.availableStreams
        guard streams.count >= 2 else {
            XCTFail("Catalog must include ≥2 streams")
            return
        }

        let source = streams[0]
        let target = streams[1]
        guard let targetIndex = DirectStreamingPlayer.availableStreams.firstIndex(where: {
            $0.languageCode == target.languageCode
        }) else {
            XCTFail("Target stream must exist in the catalog")
            return
        }

        await manager.setUserPaused()
        await DirectStreamingPlayer.shared.setSelectedStreamModelOnly(to: source)

        let viewModel = PlayerViewModel()
        viewModel.selectedStreamIndex = 0
        let coordinator = RadioPlayerCoordinator(
            backgroundImageController: BackgroundImageController(),
            streamingPlayer: DirectStreamingPlayer.shared
        )
        coordinator.viewModel = viewModel
        coordinator.selectedStreamIndex = 0

        XCTAssertNil(manager.getPendingAction(), "Precondition: no leftover pending action")

        SharedPlayerManager._test_resetDarwinNotifyAccounting()
        await WidgetIntentExecution.executeHomeWidgetStreamSwitch(languageCode: target.languageCode)

        assertNoPendingDarwinSwitchNote(manager: manager)
        XCTAssertEqual(
            coordinator.selectedStreamIndex,
            targetIndex,
            "Home-widget in-process chip must move the in-app flag highlight without Darwin drain"
        )
        XCTAssertEqual(viewModel.selectedStreamIndex, targetIndex)
        XCTAssertEqual(
            DirectStreamingPlayer.shared.selectedStream.languageCode,
            target.languageCode
        )
        _ = coordinator
    }

    /// Duplicate delivery of the same `actionId` to `handleWidgetSwitchToLanguage` is a no-op
    /// after the first insertion into `processedActionIds`.
    ///
    /// Holds the coordinator for the queued work item (`[weak self]`). Catalog
    /// ``streamForLanguageCode`` is not engine selection.
    ///
    /// - SeeAlso: ``RadioPlayerCoordinator/handleWidgetSwitchToLanguage(_:actionId:)``,
    ///   ``SharedPlayerManager/_test_setSimulateWidgetProcessContext(_:)``.
    @MainActor
    func testHandleWidgetSwitchToLanguageDedupsIdenticalActionId() async {
        let streams = manager.availableStreams
        guard streams.count >= 2 else {
            XCTFail("Catalog must include ≥2 streams")
            return
        }
        let source = streams[0]
        let target = streams[1]

        await manager.setUserPaused()
        await manager.switchToStream(source)

        SharedPlayerManager._test_setSimulateWidgetProcessContext(true)
        manager.persistOptimisticWidgetSnapshot(.userPaused, language: source.languageCode)
        await manager.switchToStream(target)
        SharedPlayerManager._test_setSimulateWidgetProcessContext(false)

        guard let pending = manager.getPendingActionIfFresh() else {
            XCTFail("Precondition: widget path must schedule a pending switch")
            return
        }
        XCTAssertEqual(pending.actionId.count, 36)

        let coordinator = RadioPlayerCoordinator(
            backgroundImageController: BackgroundImageController(),
            streamingPlayer: DirectStreamingPlayer.shared
        )
        coordinator.handleWidgetSwitchToLanguage(target.languageCode, actionId: pending.actionId)
        coordinator.handleWidgetSwitchToLanguage(target.languageCode, actionId: pending.actionId)

        let pendingCleared = await waitUntilWidgetIntentCondition {
            manager.getPendingAction() == nil
        }
        XCTAssertTrue(pendingCleared, "Coordinator must clear pending switch after reconciliation")
        XCTAssertEqual(
            DirectStreamingPlayer.shared.selectedStream.languageCode,
            target.languageCode,
            "Deduped widget switch must still apply the destination engine model once"
        )
        _ = coordinator
    }


    func testHomeWidgetToggleActionMappingMatrix() {
        let playEligible: [PlayerVisualState] = [
            .prePlay, .userPaused, .cleared, .securityLocked
        ]
        for state in playEligible {
            let mapped = WidgetIntentCoordinators.planHomeWidgetToggle(from: state)
            XCTAssertEqual(mapped.action, .play, "Play-eligible \(state) must schedule play")
            XCTAssertEqual(
                mapped.targetVisualState,
                state.optimisticHomeWidgetVisualAfterPlayPlan,
                "Home optimistic target for \(state) must hold pause or Connecting (never invent .playing)"
            )
        }

        let thermalMapped = WidgetIntentCoordinators.planHomeWidgetToggle(from: .thermalPaused)
        XCTAssertEqual(thermalMapped.action, .none)
        XCTAssertEqual(thermalMapped.targetVisualState, .thermalPaused)
        XCTAssertFalse(thermalMapped.shouldExecutePendingAction)

        let playingMapped = WidgetIntentCoordinators.planHomeWidgetToggle(from: .playing)
        XCTAssertEqual(playingMapped.action, .pause)
        XCTAssertEqual(playingMapped.targetVisualState, .userPaused)
    }

    /// Control widget `SetValueIntent` bool maps true → play, false → pause.
    func testControlWidgetToggleActionMappingMatrix() {
        let playMapped = WidgetIntentCoordinators.planControlWidgetToggle(isPlayingRequested: true)
        XCTAssertEqual(playMapped.action, .play)
        XCTAssertEqual(playMapped.targetVisualState, .playing)

        let pauseMapped = WidgetIntentCoordinators.planControlWidgetToggle(isPlayingRequested: false)
        XCTAssertEqual(pauseMapped.action, .pause)
        XCTAssertEqual(pauseMapped.targetVisualState, .userPaused)
    }

    /// End-to-end widget-simulated home-widget toggle uses the home-widget action mapping.
    func testSignalWidgetPendingActionUsesHomeWidgetToggleMapping() {
        SharedPlayerManager._test_setSimulateWidgetProcessContext(true)
        defer { SharedPlayerManager._test_setSimulateWidgetProcessContext(false) }

        for state in [PlayerVisualState.prePlay, .userPaused, .playing] {
            SharedPlayerManager.persistWidgetSnapshot(visualState: state, language: "en")
            let mapped = WidgetIntentCoordinators.planHomeWidgetToggle(from: state)

            if let stale = manager.getPendingAction() {
                manager.clearPendingAction(actionId: stale.actionId)
            }

            let actionId = SharedPlayerManager.shared.signalWidgetPendingAction(
                visualState: mapped.targetVisualState,
                action: mapped.action.wireValue,
                language: "en"
            )
            XCTAssertNotNil(actionId)

            guard let pending = manager.getPendingActionIfFresh() else {
                XCTFail("Expected pending for visual \(state)")
                continue
            }
            XCTAssertEqual(pending.action, mapped.action.wireValue)

            let snapshot = SharedPlayerManager.loadPersistedWidgetState()
            XCTAssertEqual(snapshot?.visualState, mapped.targetVisualState)
        }
    }

    /// End-to-end widget-simulated Control widget toggle uses bool → play/pause mapping.
    func testSignalWidgetPendingActionUsesControlWidgetToggleMapping() {
        SharedPlayerManager._test_setSimulateWidgetProcessContext(true)
        defer { SharedPlayerManager._test_setSimulateWidgetProcessContext(false) }

        SharedPlayerManager.persistWidgetSnapshot(visualState: .userPaused, language: "sv")

        for value in [true, false] {
            let mapped = WidgetIntentCoordinators.planControlWidgetToggle(isPlayingRequested: value)
            if let stale = manager.getPendingAction() {
                manager.clearPendingAction(actionId: stale.actionId)
            }

            let actionId = SharedPlayerManager.shared.signalWidgetPendingAction(
                visualState: mapped.targetVisualState,
                action: mapped.action.wireValue,
                language: "sv"
            )
            XCTAssertNotNil(actionId)

            guard let pending = manager.getPendingActionIfFresh() else {
                XCTFail("Expected pending for control value \(value)")
                continue
            }
            XCTAssertEqual(pending.action, mapped.action.wireValue)
            XCTAssertEqual(SharedPlayerManager.loadPersistedWidgetState()?.visualState, mapped.targetVisualState)
        }
    }

    /// ``handleWidgetPauseAction()`` is the coordinator surface invoked by pause drain.
    @MainActor
    func testHandleWidgetPauseActionSetsUserPaused() async {
        await manager.setPlaying()

        let coordinator = RadioPlayerCoordinator(
            backgroundImageController: BackgroundImageController(),
            streamingPlayer: DirectStreamingPlayer.shared
        )
        await coordinator.handleWidgetPauseAction()

        let visual = await manager.currentVisualState
        let intent = await manager.currentPlaybackIntent
        XCTAssertEqual(visual, .userPaused)
        XCTAssertEqual(intent, .userPaused)
    }


}
