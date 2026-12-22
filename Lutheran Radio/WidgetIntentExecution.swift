//
//  WidgetIntentExecution.swift
//  Lutheran Radio
//
//  Created by Jari Lammi on 23.7.2026.
//
//  SHARED: Cross-target membership-exception source (main app + extension +
//  LutheranRadioWidgetTests). AppIntent perform SSOT and side effects via
//  SharedPlayerManager + WidgetRefreshManager.
//
//  Interactive AppIntent **types** live in `WidgetInteractiveIntents.swift` (same
//  membership set). Planning (pure mapping) lives in WidgetIntentCoordinators
//  (WidgetSurface). Snapshot hygiene / Provider assembly live in WidgetDisplayModels.swift.
//
//  Main-app play/pause: media-transport mailbox (no pendingAction + Darwin on the
//  same tap). Extension: pending + Darwin ``radio.lutheran.widget.action``.
//  Main-app stream chips: in-process engine switch + destination session snapshot
//  (independent of chrome owner) + coordinator language chrome when the owner
//  exists (no pendingAction + Darwin on the same tap).
//
//  - SeeAlso: WidgetInteractiveIntents.swift, WidgetDisplayModels.swift,
//    WidgetIntentCoordinators, docs/Live-Activity-Stacking-and-Media-Surfaces.md,
//    docs/Widget-Functionality-Roadmap.md, CODING_AGENT.md (cross-target membership exceptions).
//

// SAFETY: ActivityKit's `Activity` is not Sendable; optimistic ContentState pushes from
// lock-screen intents use `nonisolated(unsafe)` + `unsafe await activity.update` with a
// local strong capture (same boundary as RadioLiveActivityManager). Prefer
// `@unsafe @preconcurrency` over bare `@preconcurrency` under SWIFT_STRICT_MEMORY_SAFETY.
@unsafe @preconcurrency import ActivityKit
import Foundation
import WidgetSurface
#if LUTHERAN_MAIN_APP
import UIKit
#endif

// MARK: - Intent execution (cross-target SSOT)

/// Executes widget intent plans that require ``SharedPlayerManager`` and ``WidgetRefreshManager``.
///
/// Planning (pure mapping) lives in ``WidgetIntentCoordinators`` (WidgetSurface).
/// Extension `perform()` bodies and extension-profile unit tests both call the
/// ``perform*`` entry points so AppIntent side effects have a single compile-time SSOT
/// under the extension compile profile (no `LUTHERAN_MAIN_APP`).
///
/// - SeeAlso: ``WidgetIntentCoordinators``, docs/Widget-Functionality-Roadmap.md,
///   docs/Widget-Presentation-Dataflow.md.
enum WidgetIntentExecution {

    // MARK: - AppIntent perform entry points (extension `perform()` + tests)

    /// Full home-widget toggle path used by legacy ``WidgetToggleRadioIntent/perform()``.
    ///
    /// Resolves paint-aligned visual state via ``resolveHomeWidgetChromeFields`` (process-local
    /// session + privacy-gated ``homeWidgetLiveChrome``), then plans with main-process liveness
    /// and post-termination / reboot play distrust so an empty extension session never invents
    /// **play** after main process exit. When ``shouldDistrustDurableMirrorPlayPlanning()`` is
    /// true, residual live chrome is ignored for resolve (same as Providers) so planning matches
    /// factory / non-playing paint after dirty exit or reboot.
    ///
    /// **Prefer direction-explicit buttons:** home family views use ``performHomeWidgetPlay()`` /
    /// ``performHomeWidgetPause()`` so residual LIVE glyphs cannot invert the scheduled verb.
    /// This toggle path remains for tests and any single-intent call sites.
    ///
    /// **Why not bare ``loadPersistedVisualStateDirect()``:** after dirty kill / reboot the
    /// in-process session is empty (OI-1) and that helper returns factory ``.prePlay``, which
    /// always planned play. While main is live, Providers paint residual live chrome and planning
    /// must match that resolve path.
    ///
    /// - SeeAlso: ``performHomeWidgetPlay()``, ``performHomeWidgetPause()``,
    ///   ``WidgetIntentCoordinators/planHomeWidgetToggle(resolution:distrustDurableMirrorPlay:mainProcessRecentlyActive:)``,
    ///   ``resolveHomeWidgetChromeFields(sessionVisual:sessionLanguage:sessionHasError:sessionUpdatedAt:liveChrome:distrustLiveChrome:)``,
    ///   ``SharedPlayerManager/shouldDistrustDurableMirrorPlayPlanning()``,
    ///   ``SharedPlayerManager/isMainAppProcessRecentlyActive()``,
    ///   ``languageForPlayPauseOptimisticWrite(resolutionLanguage:)``,
    ///   docs/Widget-Presentation-Dataflow.md.
    static func performHomeWidgetToggle() async {
        // Intent execution proves a home widget surface exists (symmetric with Control / switch).
        // Await the gate so optimistic stamp + extensionOptimistic reload are not suppressed
        // by a cold extension process where ``hasActiveLutheranWidgets`` is still false.
        await MainActor.run { WidgetRefreshManager.setHasActiveLutheranWidgets(true) }

        let session = SharedPlayerManager.loadPersistedWidgetState()
        let liveChrome = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()
        let distrust = SharedPlayerManager.shouldDistrustDurableMirrorPlayPlanning()
        let resolution = resolveHomeWidgetChromeFields(
            sessionVisual: session?.visualState,
            sessionLanguage: session?.currentLanguage,
            sessionHasError: session?.hasError,
            sessionUpdatedAt: session?.updatedAt,
            liveChrome: liveChrome,
            distrustLiveChrome: distrust
        )
        let plan = WidgetIntentCoordinators.planHomeWidgetToggle(
            resolution: resolution,
            distrustDurableMirrorPlay: distrust,
            mainProcessRecentlyActive: SharedPlayerManager.isMainAppProcessRecentlyActive()
        )
        // Thermal refuse + post-exit residual-play refuse: no optimistic flip, no pending drain.
        guard plan.shouldExecutePendingAction else { return }
        let language = languageForPlayPauseOptimisticWrite(
            resolutionLanguage: resolution.currentLanguage
        )
        await executeOptimisticToggle(plan: plan, language: language)
    }

    /// Direction-explicit **pause** from the home play/pause control.
    ///
    /// Always schedules pause / sticky ``.userPaused`` chrome. Residual LIVE that still shows a
    /// pause glyph while App Group is already paused re-stamps pause — never plans play from a
    /// lagging toggle resolve (the inverted-tap failure class when glyph and App Group disagree).
    ///
    /// - SeeAlso: ``performHomeWidgetPlay()``, ``WidgetIntentCoordinators/planHomeWidgetPause()``,
    ///   ``languageForPlayPauseOptimisticWrite(resolutionLanguage:)``,
    ///   ``executeOptimisticToggle(plan:language:)``.
    static func performHomeWidgetPause() async {
        await MainActor.run { WidgetRefreshManager.setHasActiveLutheranWidgets(true) }

        let session = SharedPlayerManager.loadPersistedWidgetState()
        let liveChrome = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()
        let distrust = SharedPlayerManager.shouldDistrustDurableMirrorPlayPlanning()
        let resolution = resolveHomeWidgetChromeFields(
            sessionVisual: session?.visualState,
            sessionLanguage: session?.currentLanguage,
            sessionHasError: session?.hasError,
            sessionUpdatedAt: session?.updatedAt,
            liveChrome: liveChrome,
            distrustLiveChrome: distrust
        )
        let plan = WidgetIntentCoordinators.planHomeWidgetPause()
        let language = languageForPlayPauseOptimisticWrite(
            resolutionLanguage: resolution.currentLanguage
        )
        await executeOptimisticToggle(plan: plan, language: language)
    }

    /// Direction-explicit **play** from the home play/pause control.
    ///
    /// Applies thermal refuse and post-exit residual-play distrust. Optimistic chrome uses
    /// ``optimisticHomeWidgetVisualAfterPlayPlan`` (hold sticky pause or Connecting — never invent
    /// home ``.playing`` before engine ``setPlaying()``). When chrome is already ``.playing``,
    /// re-stamps playing + bumps paint epoch so residual Tauko heals without a second engine play.
    ///
    /// - SeeAlso: ``performHomeWidgetPause()``, ``WidgetIntentCoordinators/planHomeWidgetPlay(from:)``,
    ///   ``languageForPlayPauseOptimisticWrite(resolutionLanguage:)``,
    ///   ``PlayerVisualState/optimisticHomeWidgetVisualAfterPlayPlan``.
    static func performHomeWidgetPlay() async {
        await MainActor.run { WidgetRefreshManager.setHasActiveLutheranWidgets(true) }

        let session = SharedPlayerManager.loadPersistedWidgetState()
        let liveChrome = SharedPlayerManager.loadHomeWidgetLiveChromeMirror()
        let distrust = SharedPlayerManager.shouldDistrustDurableMirrorPlayPlanning()
        let resolution = resolveHomeWidgetChromeFields(
            sessionVisual: session?.visualState,
            sessionLanguage: session?.currentLanguage,
            sessionHasError: session?.hasError,
            sessionUpdatedAt: session?.updatedAt,
            liveChrome: liveChrome,
            distrustLiveChrome: distrust
        )
        let language = languageForPlayPauseOptimisticWrite(
            resolutionLanguage: resolution.currentLanguage
        )

        // Already authoritative playing: heal residual non-playing LIVE paint; do not re-queue play.
        if resolution.visualState.isActivelyPlaying {
            let manager = SharedPlayerManager.shared
            manager.persistOptimisticWidgetSnapshot(.playing, language: language)
            await manager._forceSetCurrentVisualState(.playing)
            SharedPlayerManager.bumpHomeWidgetInteractivePaintEpoch(reason: "homePlayHealAlreadyPlaying")
            SharedPlayerManager.publishHomeWidgetInteractivePaintSignature(
                visualState: .playing,
                language: language,
                epoch: SharedPlayerManager.loadHomeWidgetInteractivePaintEpoch(),
                postPaintWake: false
            )
            await Task.yield()
            await Task.yield()
            let state = manager.loadSharedState()
            await WidgetRefreshManager.shared.refreshIfNeeded(
                visualState: .playing,
                currentLanguage: language,
                hasError: state.hasError,
                immediate: true,
                trigger: .extensionOptimistic
            )
            return
        }

        var plan = WidgetIntentCoordinators.planHomeWidgetPlay(from: resolution.visualState)
        // Same residual/factory play distrust as toggle path when main cannot service audio.
        let residualOrFactory =
            resolution.source == .liveChrome || resolution.source == .factory
        let mainCannotServiceAudio =
            !SharedPlayerManager.isMainAppProcessRecentlyActive() || distrust
        if mainCannotServiceAudio, residualOrFactory, plan.action == .play {
            plan = WidgetToggleActionPlan(action: .none, targetVisualState: resolution.visualState)
        }
        guard plan.shouldExecutePendingAction else { return }
        await executeOptimisticToggle(plan: plan, language: language)
    }

    /// Full Control Center toggle path used by ``ToggleRadioIntent/perform()``.
    ///
    /// Maps ``ControlWidgetToggle`` `value` (`true` = play, `false` = pause) through the raw
    /// bool planner ``planControlWidgetToggle(isPlayingRequested:)``. Residual-only **play**
    /// uses the same honesty flags as ``performHomeWidgetToggle()``: when
    /// ``shouldDistrustDurableMirrorPlayPlanning()`` is true or
    /// ``isMainAppProcessRecentlyActive()`` is false, play is refused — no optimistic
    /// snapshot, no pending mailbox write, no Darwin. Pause still executes so the Control
    /// glyph can settle to honest paused chrome.
    ///
    /// After the user opens main, factory reset records this boot so distrust is false and
    /// a real Control tap still plays.
    ///
    /// - Parameter isPlayingRequested: `true` = play, `false` = pause (ControlWidgetToggle value).
    /// - SeeAlso: ``performHomeWidgetToggle()``,
    ///   ``WidgetIntentCoordinators/planControlWidgetToggle(isPlayingRequested:)``,
    ///   ``languageForPlayPauseOptimisticWrite(resolutionLanguage:)``,
    ///   ``SharedPlayerManager/shouldDistrustDurableMirrorPlayPlanning()``,
    ///   ``SharedPlayerManager/isMainAppProcessRecentlyActive()``,
    ///   docs/Widget-Presentation-Dataflow.md.
    static func performControlWidgetToggle(isPlayingRequested: Bool) async {
        await MainActor.run { WidgetRefreshManager.setHasActiveLutheranWidgets(true) }

        // Same residual-play refuse as home: Control `true` must not invent a playing
        // session (or pending play + Darwin) when main cannot service audio.
        let distrust = SharedPlayerManager.shouldDistrustDurableMirrorPlayPlanning()
        let mainCannotServiceAudio =
            !SharedPlayerManager.isMainAppProcessRecentlyActive() || distrust
        if isPlayingRequested, mainCannotServiceAudio {
            return
        }

        let plan = WidgetIntentCoordinators.planControlWidgetToggle(isPlayingRequested: isPlayingRequested)
        let language = languageForPlayPauseOptimisticWrite()
        await executeOptimisticToggle(plan: plan, language: language)
    }

    /// Full home-widget stream switch path used by ``SwitchStreamIntent/perform()``.
    ///
    /// - Parameter languageCode: Target stream BCP-47-style code.
    static func performHomeWidgetStreamSwitch(languageCode: String) async {
        await executeHomeWidgetStreamSwitch(languageCode: languageCode)
    }

    /// Full Live Activity toggle path used by ``LiveActivityTogglePlaybackIntent/perform()``.
    ///
    /// Resolves visual state with multi-source priority so lock-screen pause matches the
    /// control glyph the user saw:
    /// 1. Active ActivityKit ``ContentState/visualState`` (same SSOT as the LA UI)
    /// 2. Durable App Group mirror (last LA push; not gated by home-widget write suppression)
    /// 3. Actor / in-process session snapshot fallbacks
    ///
    /// Extension processes often start with an empty memory-only session snapshot and
    /// default actor `.prePlay`; planning from actor alone inverted the first pause while
    /// audio was already playing.
    ///
    /// **Optimistic ContentState:** after planning, the path publishes the target visual into
    /// ActivityKit content and the durable mirror so a rapid second tap resolves from the
    /// post-toggle glyph rather than stale pre-tap content. Same-language toggles keep
    /// program metadata; a language co-heal drops the previous station's title.
    /// Main-app language-mirror warm uses ``SharedPlayerManager/liveActivityLanguageCodeForContentPush()``
    /// so a destination stamp already live during a chip switch is not rewritten to the
    /// previous station. Main-app ``RadioLiveActivityManager/lastPushedContent`` is aligned
    /// so actor-driven pushes do not thrash the optimistic glyph before sticky lock /
    /// soft silence converge.
    ///
    /// **Post-term / reboot:** when ``SharedPlayerManager/shouldDistrustDurableMirrorPlayPlanning()``
    /// is true, durable mirror alone must not plan `.play` (stale App Group after dirty
    /// power-off). ContentState remains trusted for explicit lock-screen glyphs.
    ///
    /// **Connecting / thermal / security:** when the main-app start pipeline is active
    /// (``SharedPlayerManager/isConnectingPlayback``), plan pause to cancel connect.
    /// Thermal refuses play while the hardware gate is authoritative. Security recovery
    /// may plan play but optimistic chrome uses connecting (``.prePlay``), not `.playing`.
    /// Soft-resume play may stamp ``.playing`` via
    /// ``PlayerVisualState/optimisticLiveActivityVisualAfterPlayPlan(canSoftResumeSameStream:)``.
    /// Fresh attach after hard teardown stays ``.prePlay`` until the engine publishes playing.
    ///
    /// - SeeAlso: ``WidgetIntentCoordinators/resolveLiveActivityToggleVisualState(liveActivityContent:durableMirror:actorVisualState:sessionSnapshot:)``,
    ///   ``WidgetIntentCoordinators/planLiveActivityToggle(resolution:distrustDurableMirrorPlay:isConnectingPlayback:)``,
    ///   ``pushOptimisticLiveActivityToggleContent(visualState:)``,
    ///   ``SharedPlayerManager/persistLiveActivityToggleVisualStateMirror(_:)``,
    ///   ``SharedPlayerManager/liveActivityLanguageCodeForContentPush()``,
    ///   ``SharedPlayerManager/shouldDistrustDurableMirrorPlayPlanning()``,
    ///   ``SharedPlayerManager/isConnectingPlayback``,
    ///   ``PlayerVisualState/optimisticLiveActivityVisualAfterPlayPlan(canSoftResumeSameStream:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md (explicit Play visual),
    ///   ``MediaTransportLatencyTimeline`` (DEBUG latency milestones).
    static func performLiveActivityToggle() async {
        #if DEBUG
        MediaTransportLatencyTimeline.mark(.liveActivityToggleStarted)
        #endif

        let liveActivityContent = currentLiveActivityContentVisualState()
        let durableMirror = SharedPlayerManager.loadLiveActivityToggleVisualStateMirror()
        let actorVisualState = await SharedPlayerManager.shared.currentVisualState
        let sessionSnapshot = SharedPlayerManager.loadPersistedWidgetState()?.visualState
        let distrustDurableMirrorPlay = SharedPlayerManager.shouldDistrustDurableMirrorPlayPlanning()
        let isConnectingPlayback = await SharedPlayerManager.shared.isConnectingPlayback

        let resolution = WidgetIntentCoordinators.resolveLiveActivityToggleVisualState(
            liveActivityContent: liveActivityContent,
            durableMirror: durableMirror,
            actorVisualState: actorVisualState,
            sessionSnapshot: sessionSnapshot
        )
        let plan = WidgetIntentCoordinators.planLiveActivityToggle(
            resolution: resolution,
            distrustDurableMirrorPlay: distrustDurableMirrorPlay,
            isConnectingPlayback: isConnectingPlayback
        )

        #if DEBUG
        MediaTransportLatencyTimeline.mark(
            .liveActivityTogglePlanResolved,
            detail: "plan=\(plan) source=\(resolution.source.rawValue) state=\(resolution.visualState) distrustMirrorPlay=\(distrustDurableMirrorPlay) connecting=\(isConnectingPlayback)"
        )
        #endif

        // Thermal refuse: keep policy chrome; do not optimistic-flip or drain engine work.
        guard plan != .refuse else { return }

        // Optimistic mirror + ActivityKit ContentState so a second rapid tap plans against
        // the intended post-toggle visual (content wins resolve when activities are visible).
        // Under distrust, forced-pause plans also pin the mirror to `.userPaused` (never
        // re-warm a play-biased token from a stale non-playing mirror alone).
        // Security recovery play plans use connecting chrome (not green/playing) until engine-complete.
        let optimisticTarget: PlayerVisualState
        switch plan {
        case .pause:
            optimisticTarget = .userPaused
        case .play:
            // Soft-resume may show pause immediately. Fresh attach after hard teardown
            // stays Connecting until publishAuthoritativePlayingIfNeeded().
            let canSoftResume = await SharedPlayerManager.shared.canSoftResumeSameStreamForPlayChrome()
            optimisticTarget = resolution.visualState.optimisticLiveActivityVisualAfterPlayPlan(
                canSoftResumeSameStream: canSoftResume
            )
        case .refuse:
            return
        @unknown default:
            return
        }
        SharedPlayerManager.persistLiveActivityToggleVisualStateMirror(optimisticTarget)
        // Main-app Live Activity language follows content-push so a destination stamp
        // already warmed by a chip switch is not rewritten to the previous station
        // while selectedStream still lags. Extension hosts keep the play/pause
        // proposal: settled session / live chrome, then the durable language mirror.
        #if LUTHERAN_MAIN_APP
        let optimisticLanguage = await SharedPlayerManager.shared.liveActivityLanguageCodeForContentPush()
        #else
        let optimisticLanguage = SharedPlayerManager.languageForLiveActivityOrWidgetOptimistic()
        #endif
        if !optimisticLanguage.isEmpty {
            SharedPlayerManager.persistLiveActivityLanguageMirror(optimisticLanguage)
        }
        await pushOptimisticLiveActivityToggleContent(visualState: optimisticTarget)
        #if DEBUG
        MediaTransportLatencyTimeline.mark(
            .liveActivityToggleOptimisticPublished,
            detail: "visual=\(optimisticTarget)"
        )
        #endif

        #if DEBUG
        MediaTransportLatencyTimeline.mark(.liveActivityToggleExecuteStarted, detail: "plan=\(plan)")
        #endif
        await executeLiveActivityToggle(plan: plan)
        #if DEBUG
        MediaTransportLatencyTimeline.mark(.liveActivityToggleExecuteFinished, detail: "plan=\(plan)")
        #endif
    }

    /// Reads `ContentState.visualState` from the first active/stale Lutheran Radio Live Activity.
    ///
    /// - Returns: Visual state when ActivityKit exposes a live activity in this process; otherwise `nil`.
    /// - Note: App Intent hosts sometimes report an empty activities list; the durable App Group
    ///   mirror is the required fallback in that case.
    nonisolated static func currentLiveActivityContentVisualState() -> PlayerVisualState? {
        firstInteractiveLiveActivity()?.content.state.visualState
    }

    /// Reads `ContentState.currentLanguage` from the first interactive Live Activity.
    ///
    /// - Returns: Stream language code when ActivityKit exposes content; otherwise `nil`.
    /// - SeeAlso: ``currentLiveActivityContentVisualState()``,
    ///   ``SharedPlayerManager/languageForLiveActivityOrWidgetOptimistic()``.
    nonisolated static func currentLiveActivityContentLanguage() -> String? {
        guard let code = firstInteractiveLiveActivity()?.content.state.currentLanguage, !code.isEmpty else {
            return nil
        }
        return code
    }

    /// Publishes an optimistic Live Activity control visual for lock-screen toggle intents.
    ///
    /// Updates every active/stale `Activity` whose content visual differs from `visualState`.
    /// On the main app, a same-language pause or Play copies the actor's current program
    /// title onto that ContentState when it is displayable and belongs to the attached
    /// station
    /// (``RadioLiveActivityManager/streamMetadataForOptimisticToggle(actorMetadata:actorLanguage:systemHeldMetadata:systemHeldLanguage:resolvedLanguage:)``).
    /// Destination language may already be on the card while the actor title still
    /// belongs to the previous station; same-language copy must not treat the
    /// content-push destination stamp as proof of title ownership. A language co-heal
    /// (content-push language differs from owned content language) drops the previous
    /// station's ``streamMetadata`` unless the actor already has a displayable
    /// destination title. Extension hosts keep visual-only replace. On the main app,
    /// aligns ``RadioLiveActivityManager/lastPushedContent`` to the same title
    /// and glyph so subsequent ``updateCurrentActivity()`` calls do not regress while the
    /// actor catches up.
    ///
    /// - Parameter visualState: Live Activity record from
    ///   ``WidgetIntentCoordinators/optimisticLiveActivityVisualForTogglePlan(plan:canSoftResumeSameStream:)``
    ///   (``.userPaused`` after pause, ``.prePlay`` for a fresh-attach home Play from the
    ///   pause hold, ``.playing`` for soft-resume or Control Play). Not the home-widget hold.
    /// - Note: Skips ActivityKit IPC under ``SharedPlayerManager/isRunningInUITestMode`` and
    ///   ``SharedPlayerManager/isRunningAsIOSAppOnMac`` (Designed-for-iPhone Mac has no
    ///   ActivityKit service) so those hosts stay free of system-service connection failures;
    ///   main-app last-pushed alignment
    ///   still runs so white-box suppression tests can exercise the thrash guard. On the main
    ///   app, when ``SharedPlayerManager/liveActivityLanguageCodeForContentPush()`` differs
    ///   from owned ContentState language, the optimistic push co-heals language with the
    ///   visual flip so pause after stream switch does not re-stamp lagging prior-language
    ///   chrome, and it does not keep the previous station's program title under the new
    ///   language. Content-push language prefers ``streamSwitchConnectingLanguageCode``
    ///   while that stamp is live, so pause during an in-flight chip switch cannot snap
    ///   the card back to ``DirectStreamingPlayer/selectedStream``. Title selection
    ///   follows ``RadioLiveActivityManager/languageForOptimisticToggleActorTitle(attachedItemLanguageCode:)``,
    ///   not that destination stamp.
    /// - Important: While request is ineligible, Connecting (``.prePlay``) over owned
    ///   ``.userPaused`` or ``.playing`` does not call `Activity.update`, including explicit
    ///   fresh-attach Play. The main-app record below still runs. ``.prePlay`` sets
    ///   ``explicitFreshAttachPlayAllowsIneligibleVisual`` so the later audible ``.playing``
    ///   update may replace that pause. ``.playing`` (same-stream soft-resume or Control)
    ///   clears that flag in this same record, before the mailbox, so a dropped optimistic
    ///   playing update is not repaired by the audible publish. In-app chrome and the
    ///   durable mirror may still move through Connecting. Request-eligible Play with no
    ///   retained item still publishes Connecting. Soft-resume ``.playing`` is not the
    ///   Connecting skip.
    /// - SeeAlso: ``performLiveActivityToggle()``,
    ///   ``pushOptimisticLiveActivityStreamSwitchContent(languageCode:visualState:)``,
    ///   ``LutheranRadioLiveActivityAttributes/ContentState/replacingVisualState(_:)``,
    ///   ``RadioLiveActivityManager/streamMetadataForOptimisticToggle(actorMetadata:actorLanguage:systemHeldMetadata:systemHeldLanguage:resolvedLanguage:)``,
    ///   ``RadioLiveActivityManager/languageForOptimisticToggleContentCoHeal(ownedContentLanguage:contentPushLanguage:)``,
    ///   ``RadioLiveActivityManager/languageForOptimisticToggleContentAlignment(lastPushedLanguage:ownedContentLanguage:selectedStreamLanguage:durableLanguageMirror:destinationLanguage:)``,
    ///   ``RadioLiveActivityManager/languageForOptimisticToggleActorTitle(attachedItemLanguageCode:)``,
    ///   ``SharedPlayerManager/liveActivityLanguageCodeForContentPush()``,
    ///   ``RadioLiveActivityManager/shouldSuppressConnectingContentPushWhileIneligible(isRequestEligible:ownedVisual:candidateVisual:explicitFreshAttachPlay:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md (explicit Play visual, Home-widget Play).
    static func pushOptimisticLiveActivityToggleContent(visualState: PlayerVisualState) async {
        let skipActivityKitIPC = SharedPlayerManager.isRunningInUITestMode
            || SharedPlayerManager.isRunningAsIOSAppOnMac

        #if LUTHERAN_MAIN_APP
        // Read before ActivityKit IPC. ``stop()`` is already suspended on this await,
        // so the actor hop is re-entrant and sees the title the player already has.
        // Content-push language is chrome. Title ownership follows the attached station.
        let actorMetadata = await SharedPlayerManager.shared.currentStreamMetadata
        let contentPushLanguage = await SharedPlayerManager.shared.liveActivityLanguageCodeForContentPush()
        let actorTitleLanguage = await MainActor.run {
            RadioLiveActivityManager.languageForOptimisticToggleActorTitle(
                attachedItemLanguageCode: DirectStreamingPlayer.shared.attachedItemLanguageCode
            )
        }
        #endif

        if !skipActivityKitIPC {
            #if LUTHERAN_MAIN_APP
            let requestEligible = await MainActor.run {
                RadioLiveActivityManager.isInteractiveLiveActivityRequestEligible(
                    areActivitiesEnabled: RadioLiveActivityManager.areActivitiesEnabledOnThisHost,
                    isApplicationActive: UIApplication.shared.applicationState == .active
                )
            }
            #endif
            for activity in interactiveLiveActivities() {
                let current = activity.content.state
                #if LUTHERAN_MAIN_APP
                // Same decision as updateCurrentActivity. Skipping this IPC does not
                // clear the fresh-attach flag; recordOptimisticToggleContent still runs.
                if RadioLiveActivityManager.shouldSuppressConnectingContentPushWhileIneligible(
                    isRequestEligible: requestEligible,
                    ownedVisual: current.visualState,
                    candidateVisual: visualState,
                    explicitFreshAttachPlay: visualState == .prePlay
                ) {
                    continue
                }
                #else
                // Extension host is not the presentable app and does not compile
                // RadioLiveActivityManager. Match the ineligible arm of
                // shouldSuppressConnectingContentPushWhileIneligible: do not spend
                // Activity.update on Connecting over owned pause or playing.
                if visualState == .prePlay,
                   current.visualState == .userPaused || current.visualState == .playing {
                    continue
                }
                #endif
                // Main-app: co-heal language chrome when content-push language already
                // advanced but system-held ContentState language still lags (pause/play
                // after switch must not re-stamp prior-language via replacingVisualState
                // alone). Content-push prefers the destination stamp while selectedStream
                // still names the previous station, so pause during that window cannot
                // snap the card back. Same-language pause/play carries the actor title
                // only when that title belongs to the attached station. Dest chrome
                // already on the card is not proof of title ownership. A language
                // co-heal drops the previous station's title unless the actor already
                // has the destination title. Extension keeps visual-only replace.
                #if LUTHERAN_MAIN_APP
                let resolvedLanguage = RadioLiveActivityManager.languageForOptimisticToggleContentCoHeal(
                    ownedContentLanguage: current.currentLanguage,
                    contentPushLanguage: contentPushLanguage
                )
                let metadata = RadioLiveActivityManager.streamMetadataForOptimisticToggle(
                    actorMetadata: actorMetadata,
                    actorLanguage: actorTitleLanguage,
                    systemHeldMetadata: current.streamMetadata,
                    systemHeldLanguage: current.currentLanguage,
                    resolvedLanguage: resolvedLanguage
                )
                let candidate = LutheranRadioLiveActivityAttributes.ContentState(
                    visualState: visualState,
                    streamMetadata: metadata,
                    currentLanguage: resolvedLanguage
                )
                #else
                let candidate = current.replacingVisualState(visualState)
                #endif
                guard candidate != current else { continue }

                nonisolated(unsafe) let safeActivity = activity
                // SAFETY: Activity.update is not Sendable in the current SDK; capture is a
                // local strong reference from Activity.activities (same pattern as
                // RadioLiveActivityManager.updateCurrentActivity).
                unsafe await safeActivity.update(.init(state: candidate, staleDate: nil))
            }
        }

        #if LUTHERAN_MAIN_APP
        await MainActor.run {
            RadioLiveActivityManager.shared.recordOptimisticToggleContent(
                visualState: visualState,
                actorProgramMetadata: actorMetadata,
                actorLanguage: actorTitleLanguage,
                destinationLanguage: contentPushLanguage
            )
        }
        #endif
    }

    /// Publishes optimistic Live Activity language chrome for lock-screen stream-language chips.
    ///
    /// Updates every interactive activity whose content would change under destination
    /// language + switch visual. Eligible / presentable playing chips use Connecting;
    /// sticky pause is preserved. While request is ineligible and owned ContentState
    /// visual is already ``.playing``, the main-app path keeps that glyph (language-only
    /// dest, clear ICY) so optimistic Connecting cannot overwrite the pause control.
    /// Clears prior-stream program metadata by default so an old title does not ride under
    /// the new flag. Warms the durable language mirror and, on the main app, aligns
    /// ``RadioLiveActivityManager/lastPushedContent`` so engine-complete pushes can suppress
    /// when they match the optimistic destination **and** owned `content.state` language.
    /// The durable toggle mirror matches the pushed visual (playing stays playing).
    ///
    /// After each ActivityKit update, re-reads `content.state.currentLanguage`. DEBUG logs do
    /// not claim success when the surface still holds the prior language. On the main app,
    /// destination language is stamped on ``SharedPlayerManager`` **before** this push so
    /// ``liveActivityLanguageCodeForContentPush()`` already names dest when
    /// ``ensureAuthoritativeLanguageContentIfNeeded()`` runs (owned language beats
    /// optimistic suppress memory; ensure must not reverse to the previous stream).
    ///
    /// - Parameters:
    ///   - languageCode: Destination stream language code (flag / name / alt-current).
    ///   - visualState: Optimistic control visual from
    ///     ``RadioLiveActivityManager/optimisticLiveActivityVisualForStreamSwitchContent(surfaceVisual:isRequestEligible:ownedVisual:)``
    ///     on the main app, or
    ///     ``WidgetIntentCoordinators/optimisticLiveActivityVisualForStreamSwitch(from:)``
    ///     in the extension.
    /// - Note: Skips ActivityKit IPC under ``SharedPlayerManager/isRunningInUITestMode``
    ///   and ``SharedPlayerManager/isRunningAsIOSAppOnMac``;
    ///   mirror + main-app last-pushed alignment still run for white-box contracts.
    /// - SeeAlso: ``executeLiveActivityStreamSwitch(languageCode:)``,
    ///   ``RadioLiveActivityManager/ensureAuthoritativeLanguageContentIfNeeded()``,
    ///   ``RadioLiveActivityManager/shouldSuppressLiveActivityContentPush(lastPushed:candidate:ownedContentLanguage:)``,
    ///   ``LutheranRadioLiveActivityAttributes/ContentState/replacingStreamSwitchDestination(language:visualState:clearStreamMetadata:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   docs/Widget-Functionality-Roadmap.md (Live Activity language chrome SSOT).
    static func pushOptimisticLiveActivityStreamSwitchContent(
        languageCode: String,
        visualState: PlayerVisualState
    ) async {
        guard !languageCode.isEmpty else { return }

        SharedPlayerManager.persistLiveActivityLanguageMirror(languageCode)
        // When leaving play for Connecting, keep durable toggle mirror coherent with ContentState.
        SharedPlayerManager.persistLiveActivityToggleVisualStateMirror(visualState)

        let skipActivityKitIPC = SharedPlayerManager.isRunningInUITestMode
            || SharedPlayerManager.isRunningAsIOSAppOnMac
        var anySurfaceAcceptedDestination = false

        if !skipActivityKitIPC {
            for activity in interactiveLiveActivities() {
                let current = activity.content.state
                let candidate = current.replacingStreamSwitchDestination(
                    language: languageCode,
                    visualState: visualState,
                    clearStreamMetadata: true
                )
                if candidate == current {
                    if current.currentLanguage == languageCode {
                        anySurfaceAcceptedDestination = true
                    }
                    continue
                }

                nonisolated(unsafe) let safeActivity = activity
                // SAFETY: Activity.update / content.state / id are not Sendable in the current
                // SDK; capture is a local strong reference from Activity.activities, and
                // post-update reads use explicit `unsafe` under SWIFT_STRICT_MEMORY_SAFETY
                // (same pattern as RadioLiveActivityManager.updateCurrentActivity).
                unsafe await safeActivity.update(.init(state: candidate, staleDate: nil))

                let acceptedLanguage = unsafe safeActivity.content.state.currentLanguage
                if acceptedLanguage == languageCode {
                    anySurfaceAcceptedDestination = true
                }
                #if DEBUG
                // SAFETY: Activity.id on the nonisolated(unsafe) capture (DEBUG diagnostics only).
                let activityId = unsafe safeActivity.id
                if acceptedLanguage != languageCode {
                    print(
                        "🔴 Optimistic LA stream-switch: content.state language still " +
                        "\(acceptedLanguage.isEmpty ? "empty" : acceptedLanguage) " +
                        "after update (destination=\(languageCode) id=\(activityId)); " +
                        "not treating as accepted"
                    )
                } else {
                    print(
                        "🔴 Optimistic LA stream-switch accepted: language=\(languageCode) " +
                        "visual=\(visualState) id=\(activityId)"
                    )
                }
                #endif
            }
        }

        #if LUTHERAN_MAIN_APP
        let contentPushLanguage = await SharedPlayerManager.shared.liveActivityLanguageCodeForContentPush()
        await MainActor.run {
            RadioLiveActivityManager.shared.recordOptimisticStreamSwitchContent(
                language: languageCode,
                visualState: visualState
            )
            #if DEBUG
            RadioLiveActivityManager.shared.languageForContentPushAtOptimisticStreamSwitch =
                contentPushLanguage
            #endif
        }
        // Owned content language beats optimistic lastPushedContent for suppress; reconcile
        // when the surface still holds the prior stream after the intent-path push.
        if !skipActivityKitIPC, !anySurfaceAcceptedDestination {
            await RadioLiveActivityManager.shared.ensureAuthoritativeLanguageContentIfNeeded()
        } else if !skipActivityKitIPC {
            // Even when one surface accepted, owned main-app activity may still lag — cheap no-op.
            await RadioLiveActivityManager.shared.ensureAuthoritativeLanguageContentIfNeeded()
        }
        #endif
    }

    /// Active or stale Lutheran Radio Live Activities visible to this process.
    ///
    /// - Returns: Activities whose content may drive lock-screen toggle resolve and optimistic push.
    nonisolated private static func interactiveLiveActivities()
        -> [Activity<LutheranRadioLiveActivityAttributes>]
    {
        if SharedPlayerManager.isRunningInUITestMode
            || SharedPlayerManager.isRunningAsIOSAppOnMac
        {
            return []
        }
        return Activity<LutheranRadioLiveActivityAttributes>.activities.filter {
            switch $0.activityState {
            case .active, .stale:
                return true
            default:
                return false
            }
        }
    }

    /// First interactive Live Activity, if any.
    nonisolated private static func firstInteractiveLiveActivity()
        -> Activity<LutheranRadioLiveActivityAttributes>?
    {
        interactiveLiveActivities().first
    }

    /// Full Live Activity stream switch path used by ``LiveActivitySwitchStreamIntent/perform()``.
    ///
    /// Extension-profile contracts (`WidgetIntentContractExtensionTests`): unknown codes
    /// return `false` without mutating the optimistic snapshot; known codes:
    /// 1. Push optimistic ActivityKit ``ContentState`` with destination language (flag/name
    ///    chrome) and Connecting or preserved pause visual
    /// 2. Warm durable language mirror
    /// 3. **Extension host:** ``SharedPlayerManager/switchToStream(_:)`` (pending + Darwin).
    ///    **Main-app ``LiveActivityIntent`` host:** ``executeInProcessStreamSwitch``
    ///    (engine + in-app chrome; no pendingAction / Darwin)
    ///
    /// Home-widget snapshot visual may still preserve `.playing` across the optimistic
    /// App Group write. Live Activity ContentState uses Connecting when leaving active play
    /// **and** request is eligible; while ineligible, owned `.playing` stays playing.
    ///
    /// - Parameter languageCode: Target stream code.
    /// - Returns: `true` when a matching stream was found and the switch was invoked.
    /// - SeeAlso: ``executeLiveActivityStreamSwitch(languageCode:)``,
    ///   ``pushOptimisticLiveActivityStreamSwitchContent(languageCode:visualState:)``,
    ///   ``performHomeWidgetStreamSwitch(languageCode:)``, docs/Widget-Functionality-Roadmap.md,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
    @discardableResult
    static func performLiveActivityStreamSwitch(languageCode: String) async -> Bool {
        await executeLiveActivityStreamSwitch(languageCode: languageCode)
    }

    // MARK: - Primitive side effects

    /// Session / ``homeWidgetLiveChrome`` language for play/pause optimistic writes.
    ///
    /// Proposes ``SharedPlayerManager/settledLanguageForInstantFeedback()`` so leftover
    /// in-process session language is not passed into ``executeOptimisticToggle(plan:language:)``
    /// when live chrome is already strictly fresher. Empty extension RAM (OI-1) still
    /// follows stamped chrome (that helper re-syncs the App Group suite) and must not
    /// fall through to ``preferredWidgetLanguage()`` (device locale).
    ///
    /// ``executeOptimisticToggle(plan:language:)`` still coerces via
    /// ``SharedPlayerManager/languageForInstantFeedbackWrite(_:)`` before persist
    /// (empty-RAM locale and leftover-session defense in depth).
    ///
    /// - Parameter resolutionLanguage: Optional chrome-field language already resolved for
    ///   this intent (used only when session and live chrome are both empty).
    /// - Returns: Freshness-settled session / live-chrome code, else `resolutionLanguage`,
    ///   else ``SharedPlayerManager/preferredWidgetLanguage()``.
    /// - SeeAlso: ``SharedPlayerManager/settledLanguageForInstantFeedback()``,
    ///   ``SharedPlayerManager/languageForLiveActivityOrWidgetOptimistic()``,
    ///   ``SharedPlayerManager/settledSessionOrHomeLiveChromeLanguages()``,
    ///   ``SharedPlayerManager/languageForInstantFeedbackWrite(_:)``,
    ///   ``WidgetIntentCoordinators/languageForOptimisticUpdate(persistedLanguage:preferredLanguage:)``.
    static func languageForPlayPauseOptimisticWrite(
        resolutionLanguage: String? = nil
    ) -> String {
        WidgetIntentCoordinators.languageForOptimisticUpdate(
            persistedLanguage: SharedPlayerManager.settledLanguageForInstantFeedback()
                ?? resolutionLanguage,
            preferredLanguage: SharedPlayerManager.preferredWidgetLanguage()
        )
    }

    /// Optimistic snapshot + engine work + immediate widget refresh for play/pause toggles.
    ///
    /// Imperative **extensionOptimistic** path: the extension process cannot emit
    /// ``PlayerEvent``; immediate ``refreshIfNeeded`` is the only cross-process reload lever
    /// until the main app drains the pending action (extension) or the in-process mailbox
    /// completes (``AudioPlaybackIntent`` host).
    ///
    /// **Process split:** extension writes pending + Darwin via ``signalWidgetPendingAction``.
    /// Main-app ``AudioPlaybackIntent`` persists optimistic chrome then
    /// ``submitMediaTransportCommandAndWait`` — never both Darwin and mailbox for one tap.
    ///
    /// **Home live chrome:** ``persistOptimisticWidgetSnapshot`` stamps privacy-gated
    /// ``homeWidgetLiveChrome`` with the plan’s ``targetVisualState``
    /// (reason `"optimisticToggle"`). Pause → ``.userPaused``; home play →
    /// ``optimisticHomeWidgetVisualAfterPlayPlan`` (hold sticky pause or Connecting — never invent
    /// home ``.playing`` before engine settle); Control may still target ``.playing``. Main-app
    /// settle overwrites when the gate is open.
    ///
    /// **Interactive LIVE paint:** Always bumps ``homeWidgetInteractivePaintEpoch`` (+ signature
    /// + Darwin/local paint-advanced wake) after the optimistic stamp so
    /// ``LutheranRadioWidgetEntryView`` re-resolves via suite observation / paint-advanced NC +
    /// ``resolveFromSnapshot()`` even when live-chrome identity skip suppresses a second JSON
    /// write. WidgetCenter wake path is WRM ``extensionOptimistic`` only — do **not** add
    /// ``reloadAllTimelines`` here (dual wakes thrashed residual LIVE without healing it).
    /// System also reloads the Provider after ``perform()`` returns (App Intent contract).
    ///
    /// **Two visuals.** Home chrome, the actor visual, the paint epoch, and the widget
    /// refresh all use ``plan.targetVisualState``. Home Play from pause stays ``.userPaused``
    /// until audible ``setPlaying()``. A fresh-attach home Play sets
    /// ``SharedPlayerManager/retainHomeWidgetPauseHoldUntilAudible`` only for the mailbox
    /// below, and clears it when that mailbox returns — including a background ``play()``
    /// that returns before the item is ready. The pause hold after that is the visual the
    /// three Connecting stamps left in place. Do not extend the boolean until
    /// ``setPlaying()``. Lock-screen and in-app play do not set it.
    /// The Live Activity record is
    /// ``WidgetIntentCoordinators/optimisticLiveActivityVisualForTogglePlan(plan:canSoftResumeSameStream:)``.
    /// Pause returns ``.userPaused`` (``recordOptimisticToggleContent`` clears
    /// ``explicitFreshAttachPlayAllowsIneligibleVisual``). Fresh-attach home Play from the
    /// pause hold returns ``.prePlay``, which sets the flag. Connecting IPC is still
    /// skipped, so that record is what leaves the later audible ``.playing`` update
    /// allowed to replace owned pause. Same-stream soft-resume and Control Play return
    /// ``.playing``. That record runs here, before the mailbox, and clears the flag.
    /// The optimistic ``.playing`` update is the one that may move the card. A drop of
    /// that update is not repaired by ``setPlaying()``. Home connect Play (target
    /// ``.prePlay``) and ``.none`` return `nil` and do not touch the Live Activity record.
    ///
    /// Attach state (``SharedPlayerManager/canSoftResumeSameStreamForPlayChrome()``) is read
    /// only for the home-hold Play row. The widget extension compiles that read; outside
    /// ``LUTHERAN_MAIN_APP`` the method returns `false` (no retained item).
    ///
    /// - Parameters:
    ///   - plan: Home-widget or Control-widget toggle plan.
    ///   - language: Language code from ``languageForPlayPauseOptimisticWrite(resolutionLanguage:)``
    ///     (freshness-settled session / ``homeWidgetLiveChrome`` — the stream just paused or
    ///     resumed). Coerced again via ``SharedPlayerManager/languageForInstantFeedbackWrite(_:)``
    ///     so a locale fallback or leftover session code cannot persist into the optimistic
    ///     snapshot or instant-feedback keys while fresher live chrome already names the stream.
    /// - SeeAlso: ``WidgetIntentCoordinators/optimisticLiveActivityVisualForTogglePlan(plan:canSoftResumeSameStream:)``,
    ///   ``PlayerVisualState/optimisticHomeWidgetVisualAfterPlayPlan``,
    ///   ``PlayerVisualState/optimisticLiveActivityVisualAfterPlayPlan(canSoftResumeSameStream:)``,
    ///   ``WidgetRefreshTrigger/extensionOptimistic``,
    ///   ``pushOptimisticLiveActivityToggleContent(visualState:)``,
    ///   ``RadioLiveActivityManager/recordOptimisticToggleContent(visualState:actorProgramMetadata:actorLanguage:)``,
    ///   ``RadioLiveActivityManager/shouldSuppressConnectingContentPushWhileIneligible(isRequestEligible:ownedVisual:candidateVisual:explicitFreshAttachPlay:)``,
    ///   ``SharedPlayerManager/persistLiveActivityToggleVisualStateMirror(_:)``,
    ///   ``SharedPlayerManager/canSoftResumeSameStreamForPlayChrome()``,
    ///   ``SharedPlayerManager/retainHomeWidgetPauseHoldUntilAudible``,
    ///   ``SharedPlayerManager/writeInstantFeedback(language:)``,
    ///   ``SharedPlayerManager/languageForInstantFeedbackWrite(_:)``,
    ///   ``SharedPlayerManager/stampHomeWidgetLiveChromeFromSession(visualState:language:hasError:reason:)``,
    ///   ``SharedPlayerManager/bumpHomeWidgetInteractivePaintEpoch(reason:)``,
    ///   ``SharedPlayerManager/publishHomeWidgetInteractivePaintSignature(visualState:language:epoch:)``,
    ///   ``WidgetProviderSnapshotResolver/resolveFromSnapshot()``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§5.3),
    ///   docs/Event-Driven-Refactor-Roadmap.md,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md (explicit Play visual, Home-widget Play).
    static func executeOptimisticToggle(plan: WidgetToggleActionPlan, language: String) async {
        guard plan.shouldExecutePendingAction else { return }
        // Coerce before persist so an empty extension session that passed locale `sv` cannot
        // stamp that locale into session + live chrome while ``homeWidgetLiveChrome`` is `et`.
        let language = SharedPlayerManager.languageForInstantFeedbackWrite(language)
        let manager = SharedPlayerManager.shared
        #if LUTHERAN_MAIN_APP
        // AudioPlaybackIntent hosts `perform()` in the app process. Persist optimistic
        // chrome here, then run the media-transport mailbox below. Do **not** write
        // pendingAction* + Darwin for the same tap — that double-drains with mailbox
        // ``stop()`` / ``userRequestedPlay()``.
        manager.persistOptimisticWidgetSnapshot(plan.targetVisualState, language: language)
        SharedPlayerManager.bumpWidgetLivenessTimestamp(policy: .immediate)
        #else
        _ = manager.signalWidgetPendingAction(
            visualState: plan.targetVisualState,
            action: plan.action.wireValue,
            language: language
        )
        #endif
        // Instant-feedback language must match the optimistic snapshot / live chrome just
        // stamped above — play/pause of a settled stream, not a prior Live Activity language.
        if !language.isEmpty {
            SharedPlayerManager.writeInstantFeedback(language: language)
        }
        // Align actor memory **before** extensionOptimistic wake discard samples
        // ``currentVisualState``. ``persistOptimisticWidgetSnapshot`` already wrote session +
        // live chrome; awaiting here closes the fire-and-forget race that could leave memory
        // at residual ``.playing`` while App Group already holds ``.userPaused``.
        await manager._forceSetCurrentVisualState(plan.targetVisualState)
        // Always bump interactive paint epoch + signature after toggle so LIVE body re-eval
        // advances even when live-chrome was already at target visual (identity skip).
        SharedPlayerManager.bumpHomeWidgetInteractivePaintEpoch(reason: "optimisticToggle")
        // Re-publish signature with the plan target (authoritative for this intent) without a
        // second Darwin/local wake — bump already posted paint-advanced.
        SharedPlayerManager.publishHomeWidgetInteractivePaintSignature(
            visualState: plan.targetVisualState,
            language: language,
            epoch: SharedPlayerManager.loadHomeWidgetInteractivePaintEpoch(),
            postPaintWake: false
        )
        // Home chrome stays on plan.targetVisualState (pause hold or Connecting).
        // The Live Activity record is a different visual: home Play from .userPaused
        // must not record that hold, or the fresh-attach flag stays clear.
        // Query attach state only for that home-hold Play row. Extension hosts and a
        // test process with no retained item get false from the method below.
        let canSoftResumeSameStream: Bool
        if plan.action == .play, plan.targetVisualState == .userPaused {
            canSoftResumeSameStream = await manager.canSoftResumeSameStreamForPlayChrome()
        } else {
            canSoftResumeSameStream = false
        }
        if let liveActivityVisual = WidgetIntentCoordinators.optimisticLiveActivityVisualForTogglePlan(
            plan: plan,
            canSoftResumeSameStream: canSoftResumeSameStream
        ) {
            SharedPlayerManager.persistLiveActivityToggleVisualStateMirror(liveActivityVisual)
            if !language.isEmpty {
                SharedPlayerManager.persistLiveActivityLanguageMirror(language)
            } else if let contentLanguage = currentLiveActivityContentLanguage(), !contentLanguage.isEmpty {
                SharedPlayerManager.persistLiveActivityLanguageMirror(contentLanguage)
            }
            await pushOptimisticLiveActivityToggleContent(visualState: liveActivityVisual)
        }
        // Yield so App Group live-chrome / session writers, paint epoch, and actor force-set are
        // visible to Provider re-resolve and interactive entry-view heal before WidgetCenter wakes.
        await Task.yield()
        await Task.yield()
        let state = manager.loadSharedState()
        await WidgetRefreshManager.shared.refreshIfNeeded(
            visualState: plan.targetVisualState,
            currentLanguage: language,
            hasError: state.hasError,
            immediate: true,
            trigger: .extensionOptimistic
        )
        #if LUTHERAN_MAIN_APP
        // Fresh attach only. Soft-resume already skips Connecting without this boolean.
        // Clear it when the mailbox returns. Do not hold it until `setPlaying()`.
        let retainHomePauseHold = plan.action == .play
            && plan.targetVisualState == .userPaused
            && !canSoftResumeSameStream
        if retainHomePauseHold {
            await manager.setRetainHomeWidgetPauseHoldUntilAudible(true)
        }
        await executeHomeOrControlToggleViaMailbox(plan: plan)
        if retainHomePauseHold {
            await manager.setRetainHomeWidgetPauseHoldUntilAudible(false)
        }
        #endif
    }

    #if LUTHERAN_MAIN_APP
    /// Home / Control play-pause engine work when ``AudioPlaybackIntent`` hosts `perform()`
    /// in the app process (same mailbox as Now Playing remotes and Live Activity toggle).
    ///
    /// - Parameter plan: Executable play or pause plan (caller already guarded refuse).
    /// - SeeAlso: ``executeLiveActivityToggle(plan:)``,
    ///   ``SharedPlayerManager/submitMediaTransportCommandAndWait(_:)``.
    private static func executeHomeOrControlToggleViaMailbox(plan: WidgetToggleActionPlan) async {
        let manager = SharedPlayerManager.shared
        switch plan.action {
        case .pause:
            await manager.submitMediaTransportCommandAndWait(.pause)
        case .play:
            await manager.submitMediaTransportCommandAndWait(.play)
        case .none:
            break
        @unknown default:
            break
        }
    }
    #endif

    /// Home-widget stream switch: optimistic chrome, then engine work.
    ///
    /// Imperative **extensionOptimistic** path (no PlayerEvent emission in the extension process).
    /// When a Live Activity is visible in this process, also pushes destination language into
    /// ActivityKit ContentState so lock-screen flag chrome does not lag a home-widget chip tap.
    ///
    /// **Process split:** extension ``switchToStream`` → ``handleWidgetSwitch`` →
    /// ``signalWidgetSwitchAction`` writes pending + Darwin. Main-app
    /// ``AudioPlaybackIntent`` hosts persist optimistic home chrome then run silent
    /// in-process orchestration (pause-preserving; never invent `.playing`) without a
    /// Darwin drain note, then sync in-app language chrome via
    /// ``RadioPlayerCoordinator/syncLanguageChromeFromChosenStream``.
    ///
    /// **First home paint honesty:** The optimistic refresh visual uses the same pure stream-switch
    /// rule as Live Activity ContentState — actively playing → Connecting (``.prePlay``); sticky
    /// pause preserved. Extension ``signalWidgetSwitchAction`` / main-app
    /// ``persistHomeSwitchOptimisticChrome`` write that visual + destination language into
    /// session RAM **and** privacy-gated ``homeWidgetLiveChrome`` (reason `"optimisticSwitch"`)
    /// before the immediate reload, so destination language does not flash mid-switch
    /// "playing" chrome during silent attach hold. Authoritative ``.playing`` arrives later
    /// via main-app attach / ``setPlaying()``.
    ///
    /// - Parameter languageCode: Target stream BCP-47-style code from ``SwitchStreamIntent``.
    /// - SeeAlso: ``WidgetRefreshTrigger/extensionOptimistic``,
    ///   ``WidgetIntentCoordinators/optimisticLiveActivityVisualForStreamSwitch(from:)``,
    ///   ``pushOptimisticLiveActivityStreamSwitchContent(languageCode:visualState:)``,
    ///   ``SharedPlayerManager/signalWidgetSwitchAction(visualState:language:)``,
    ///   ``WidgetProviderSnapshotResolver/resolveFromSnapshot()``,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§5.3, §9),
    ///   docs/Widget-Presentation-Dataflow.md.
    static func executeHomeWidgetStreamSwitch(languageCode: String) async {
        await MainActor.run { WidgetRefreshManager.setHasActiveLutheranWidgets(true) }

        let manager = SharedPlayerManager.shared
        guard let targetStream = manager.availableStreams.first(where: { $0.languageCode == languageCode }) else {
            return
        }

        // Hold explicit Play until engine prep and destination snapshot write finish.
        // A paused chip that silent-stops an overlapping Play attach leaves Connecting
        // stuck until pause. See ``userRequestedPlay()``.
        let streamSwitchToken = await manager.beginStreamSwitchOrchestration()

        // Snapshot visual before switch (playing / paused) drives optimistic chrome for both
        // LA ContentState and the home timeline reload. Do not re-read after switch alone —
        // prefer the pure rule explicitly so a lagging disk playing cannot force a dishonest
        // first paint if the snapshot write and refresh ever race.
        let preSwitchVisual = SharedPlayerManager.loadPersistedVisualStateDirect()
        let optimisticHomeVisual = WidgetIntentCoordinators.optimisticLiveActivityVisualForStreamSwitch(
            from: preSwitchVisual
        )

        // Lock-screen LA may coexist with the home widget — advance flag chrome before drain.
        await publishOptimisticStreamSwitchLanguageChrome(languageCode: languageCode)

        #if LUTHERAN_MAIN_APP
        persistHomeSwitchOptimisticChrome(visualState: optimisticHomeVisual, language: languageCode)
        await executeInProcessStreamSwitch(targetStream: targetStream)
        #else
        await manager.switchToStream(targetStream)
        #endif
        // Same LIVE wake as toggle: sticky / identical chrome still needs interactive re-resolve.
        SharedPlayerManager.bumpHomeWidgetInteractivePaintEpoch(reason: "optimisticSwitch")
        SharedPlayerManager.publishHomeWidgetInteractivePaintSignature(
            visualState: optimisticHomeVisual,
            language: languageCode,
            epoch: SharedPlayerManager.loadHomeWidgetInteractivePaintEpoch(),
            postPaintWake: false
        )

        let state = manager.loadSharedState()
        await WidgetRefreshManager.shared.refreshIfNeeded(
            visualState: optimisticHomeVisual,
            currentLanguage: languageCode,
            hasError: state.hasError,
            immediate: true,
            trigger: .extensionOptimistic
        )
        await manager.endStreamSwitchOrchestration(streamSwitchToken)
    }

    /// Live Activity stream switch: optimistic language ContentState, then engine work.
    ///
    /// Stamps destination language on ``SharedPlayerManager`` then publishes destination
    /// ``ContentState/currentLanguage`` **before** engine work so lock-screen flag/name
    /// track the chip tap immediately and language ensure cannot reverse to the previous
    /// stream. Eligible / presentable playing chips use Connecting; ineligible owned
    /// `.playing` stays playing (language-only dest). Sticky pause is preserved.
    /// Extension hosts keep pending + Darwin. Main-app ``LiveActivityIntent`` hosts run
    /// silent in-process orchestration (same pause-preserving rules as
    /// ``RadioPlayerCoordinator`` widget reconciliation, including in-app language chrome)
    /// — never invent `.playing`.
    ///
    /// - Parameter languageCode: Target stream code from ``LiveActivitySwitchStreamIntent``.
    /// - Returns: `true` when a matching stream was found and the switch was invoked.
    /// - SeeAlso: ``pushOptimisticLiveActivityStreamSwitchContent(languageCode:visualState:)``,
    ///   ``SharedPlayerManager/stampStreamSwitchDestinationLanguage(_:)``,
    ///   ``WidgetIntentCoordinators/optimisticLiveActivityVisualForStreamSwitch(from:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
    @discardableResult
    static func executeLiveActivityStreamSwitch(languageCode: String) async -> Bool {
        let manager = SharedPlayerManager.shared
        guard let targetStream = manager.availableStreams.first(where: { $0.languageCode == languageCode }) else {
            return false
        }

        // Hold explicit Play until engine prep and destination snapshot write finish.
        // Optimistic language lands first, so Play after the flag changes must not
        // attach while this paused switch can still silent-stop that attach.
        let streamSwitchToken = await manager.beginStreamSwitchOrchestration()
        await publishOptimisticStreamSwitchLanguageChrome(languageCode: languageCode)

        #if LUTHERAN_MAIN_APP
        await executeInProcessStreamSwitch(targetStream: targetStream)
        #else
        await manager.switchToStream(targetStream)
        #endif
        await manager.endStreamSwitchOrchestration(streamSwitchToken)
        return true
    }

    #if LUTHERAN_MAIN_APP
    /// Silent in-process stream switch for app-hosted Live Activity / home chip intents.
    ///
    /// Mirrors ``RadioPlayerCoordinator`` widget reconciliation: Connecting hold when
    /// playback intent is active; destination stamp only when sticky-paused; engine prep
    /// via ``DirectStreamingPlayer/switchToStream(_:)``; awaited destination snapshot via
    /// ``SharedPlayerManager/saveCombinedWidgetState(language:)`` **independent of**
    /// ``RadioPlayerCoordinator/inProcessLanguageChromeOwner``; in-app language chrome via
    /// ``RadioPlayerCoordinator/syncLanguageChromeFromChosenStream(_:isAttaching:)``
    /// (flags / needle / background) when that owner exists; internal ``play()``
    /// continuation when intent was already active. Chrome sync may write the same
    /// destination again. Does **not** write `pendingAction*` or Darwin.
    /// Does **not** play tuning / open UI. Never invents `.playing` during hold.
    ///
    /// Play alignment in ``SharedPlayerManager/setUserIntentToPlay()`` reads the session
    /// snapshot after the destination stamp is cleared. The destination write therefore
    /// cannot live only in chrome sync: a nil owner would leave a leftover prior-language
    /// snapshot, and Play would re-apply that language onto ``DirectStreamingPlayer/selectedStream``.
    ///
    /// - Parameter targetStream: Catalog stream already resolved by the caller.
    /// - SeeAlso: ``SharedPlayerManager/resetToPrePlayForNewStream(preserveActiveSleepTimer:connectingLanguageCode:)``,
    ///   ``SharedPlayerManager/stampStreamSwitchDestinationLanguage(_:)``,
    ///   ``SharedPlayerManager/saveCombinedWidgetState(language:)``,
    ///   ``RadioPlayerCoordinator/syncInProcessLanguageChromeIfPresent(for:isAttaching:)``,
    ///   docs/Widget-Presentation-Dataflow.md (Main-App Chrome Authority),
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
    private static func executeInProcessStreamSwitch(
        targetStream: DirectStreamingPlayer.Stream
    ) async {
        let manager = SharedPlayerManager.shared
        let playbackIntent = await manager.currentPlaybackIntent
        let shouldResume = playbackIntent.isActivePlaybackIntent
        if shouldResume {
            await manager.resetToPrePlayForNewStream(
                preserveActiveSleepTimer: playbackIntent == .sleepTimer,
                connectingLanguageCode: targetStream.languageCode
            )
        } else {
            await manager.stampStreamSwitchDestinationLanguage(targetStream.languageCode)
        }
        await DirectStreamingPlayer.shared.switchToStream(targetStream)
        // Destination snapshot must land even when the chrome owner is nil. Chrome sync
        // still paints flags / needle / background when the owner exists, and may write
        // the same destination again (already-stamped skip when the home-widget gate is open).
        await manager.saveCombinedWidgetState(language: targetStream.languageCode)
        #if DEBUG
        print(
            "[WidgetIntentExecution] In-process stream switch syncing language chrome: " +
            "\(targetStream.languageCode) attaching=\(shouldResume)"
        )
        #endif
        await RadioPlayerCoordinator.syncInProcessLanguageChromeIfPresent(
            for: targetStream,
            isAttaching: shouldResume
        )
        SharedPlayerManager.persistLiveActivityLanguageMirror(targetStream.languageCode)
        await manager.refreshAllMediaSurfaces(liveActivity: .updateIfActive)
        if shouldResume {
            await manager.play()
        } else {
            await manager.clearSoftPauseMetadataStashForLanguageChange()
            await manager.clearStreamSwitchDestinationLanguageIfNotHolding()
        }
    }

    /// Home-widget optimistic session + live chrome without pendingAction / Darwin.
    ///
    /// - Parameters:
    ///   - visualState: Connecting (``.prePlay``) when leaving play; preserved pause otherwise.
    ///   - language: Destination stream language code.
    private static func persistHomeSwitchOptimisticChrome(
        visualState: PlayerVisualState,
        language: String
    ) {
        SharedPlayerManager.persistWidgetSnapshot(
            visualState: visualState,
            language: language,
            clearStreamMetadata: true,
            liveChromeStampReason: "optimisticSwitch"
        )
        SharedPlayerManager.writeInstantFeedback(language: language)
        SharedPlayerManager.bumpWidgetLivenessTimestamp(policy: .immediate)
    }
    #endif

    /// Resolves optimistic switch visual and pushes Live Activity language chrome.
    ///
    /// Prefer ActivityKit ContentState visual (matches the glyph the user sees), then the
    /// session snapshot. Destination language always warms the durable mirror even when no
    /// activity is visible in this process.
    ///
    /// On the main app, stamps ``streamSwitchConnectingLanguageCode`` **before** the
    /// optimistic ActivityKit push so ``liveActivityLanguageCodeForContentPush()`` already
    /// names dest when ``ensureAuthoritativeLanguageContentIfNeeded()`` runs. While request
    /// is ineligible and owned visual is already ``.playing``, keeps that glyph
    /// (language-only dest, clear ICY) instead of optimistic Connecting — same honesty as
    /// ``RadioLiveActivityManager/shouldPreserveOwnedVisualOnIneligibleLanguageMutation``.
    /// Eligible / presentable still uses Connecting via
    /// ``WidgetIntentCoordinators/optimisticLiveActivityVisualForStreamSwitch(from:)``.
    /// WidgetSurface stays eligibility-free. When playback intent is already active and
    /// owned visual is still ``.prePlay``, ``beginAttachingStreamSwitchPrePlayHold(languageCode:)``
    /// makes Connecting hold visible before this update returns, and an in-flight
    /// previous-station playing apply is waited out so Connecting is published after it.
    /// ``resetToPrePlayForNewStream`` still runs once in ``executeInProcessStreamSwitch``.
    /// A paused switch does not take the hold. An owned ``.playing`` card stays
    /// language-only. Does **not** write `pendingAction*` / Darwin. Does **not** invent `.playing`.
    ///
    /// - Parameter languageCode: Destination stream language code.
    /// - SeeAlso: ``SharedPlayerManager/stampStreamSwitchDestinationLanguage(_:)``,
    ///   ``SharedPlayerManager/beginAttachingStreamSwitchPrePlayHold(languageCode:)``,
    ///   ``SharedPlayerManager/liveActivityLanguageCodeForContentPush()``,
    ///   ``RadioLiveActivityManager/shouldBeginAttachingStreamSwitchPrePlayHold(isActivePlaybackIntent:ownedVisual:)``,
    ///   ``RadioLiveActivityManager/optimisticLiveActivityVisualForStreamSwitchContent(surfaceVisual:isRequestEligible:ownedVisual:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
    private static func publishOptimisticStreamSwitchLanguageChrome(languageCode: String) async {
        #if LUTHERAN_MAIN_APP
        await SharedPlayerManager.shared.stampStreamSwitchDestinationLanguage(languageCode)
        #endif
        let contentVisual = currentLiveActivityContentVisualState()
        let snapshotVisual = SharedPlayerManager.loadPersistedVisualStateDirect()
        let baseVisual = contentVisual ?? snapshotVisual
        let optimisticVisual: PlayerVisualState
        #if LUTHERAN_MAIN_APP
        let ownedVisual = contentVisual ?? snapshotVisual
        optimisticVisual = await MainActor.run {
            let requestEligible = RadioLiveActivityManager.shared
                .currentInteractiveLiveActivityRequestEligible()
            let visual = RadioLiveActivityManager.optimisticLiveActivityVisualForStreamSwitchContent(
                surfaceVisual: baseVisual,
                isRequestEligible: requestEligible,
                ownedVisual: ownedVisual
            )
            #if DEBUG
            if !requestEligible, ownedVisual == .playing, visual == .playing {
                print(
                    "[WidgetIntentExecution] Ineligible playing-chip stream switch keeps owned playing " +
                    "(language-only dest=\(languageCode); not optimistic Connecting)"
                )
            }
            #endif
            return visual
        }
        let playbackIntent = await SharedPlayerManager.shared.currentPlaybackIntent
        if RadioLiveActivityManager.shouldBeginAttachingStreamSwitchPrePlayHold(
            isActivePlaybackIntent: playbackIntent.isActivePlaybackIntent,
            ownedVisual: ownedVisual
        ) {
            await SharedPlayerManager.shared.beginAttachingStreamSwitchPrePlayHold(
                languageCode: languageCode
            )
            await RadioLiveActivityManager.shared.discardPreviousStationPlayingContentPushForAttachingSwitch()
            await RadioLiveActivityManager.shared.waitUntilInFlightContentPushApplyFinishes()
        }
        #else
        optimisticVisual = WidgetIntentCoordinators.optimisticLiveActivityVisualForStreamSwitch(
            from: baseVisual
        )
        #endif
        await pushOptimisticLiveActivityStreamSwitchContent(
            languageCode: languageCode,
            visualState: optimisticVisual
        )
    }

    /// Live Activity play/pause toggle via actor-isolated manager APIs.
    ///
    /// On the main app (``AudioPlaybackIntent`` / ``LiveActivityIntent`` host), engine work
    /// is enqueued on the same serial media-transport mailbox as system Now Playing /
    /// headset remotes (``SharedPlayerManager/submitMediaTransportCommandAndWait(_:)``)
    /// so interleaved lock-screen taps cannot invert direction. Do **not** also write
    /// `pendingAction*` + Darwin for that tap. The extension process keeps direct
    /// ``stop()`` / ``userRequestedPlay()`` so pending-action + Darwin
    /// ``radio.lutheran.widget.action`` remains the defense-in-depth path when the
    /// system still hosts `perform()` in the extension (app not resident).
    ///
    /// **Extension host latency:** optimistic ContentState + durable mirror are published
    /// before this method runs (``performLiveActivityToggle()``). Engine silence / first
    /// audio still requires main-app ``RadioPlayerCoordinator/checkForPendingWidgetActions()``
    /// after Darwin notify; the main app debounces only same-direction play/pause so a rapid
    /// opposite flip is not dropped, and drained play/pause share the media-transport mailbox
    /// for preemption.
    ///
    /// - Parameter plan: Direction from ``WidgetIntentCoordinators/planLiveActivityToggle(from:)``.
    /// - SeeAlso: ``MediaTransportCommand``, ``SharedPlayerManager/submitMediaTransportCommandAndWait(_:)``,
    ///   ``RadioPlayerCoordinator/checkForPendingWidgetActions()``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md
    static func executeLiveActivityToggle(plan: WidgetLiveActivityTogglePlan) async {
        let manager = SharedPlayerManager.shared
        #if LUTHERAN_MAIN_APP
        switch plan {
        case .pause:
            await manager.submitMediaTransportCommandAndWait(.pause)
        case .play:
            await manager.submitMediaTransportCommandAndWait(.play)
        case .refuse:
            break
        @unknown default:
            break
        }
        #else
        switch plan {
        case .pause:
            await manager.stop()
        case .play:
            await manager.userRequestedPlay()
        case .refuse:
            break
        @unknown default:
            break
        }
        #endif
    }
}

