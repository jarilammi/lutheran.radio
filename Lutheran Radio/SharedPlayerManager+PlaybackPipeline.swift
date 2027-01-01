//
//  SharedPlayerManager+PlaybackPipeline.swift
//  Lutheran Radio
//
//  Created by Jari Lammi on 23.7.2026.
//
//  SHARED: Cross-target membership-exception source (main app + extension +
//  LutheranRadioWidgetTests). Mechanical split of SharedPlayerManager — same actor.
//
//  Purpose: Playback intent checks, public play/stop/switch API, visual-state mutations, and private playback helpers.
//
//  `play()` is a sequential phase pipeline (entry surfaces → preflight early gates → security →
//  post-security surfaces → engine attach). Security failure branches on
//  ``SecurityValidationFacade/isPermanentlyInvalid()``: authoritative rejection locks;
//  an all-host transient DNS miss stays grey `.userPaused` and does not attach.
//  Pure decision tables live in ``PlaybackPlayDecision``;
//  sticky pause re-checks after each await that can interleave with user stop.
//
//  - SeeAlso: SharedPlayerManager.swift, ``PlaybackPlayDecision``,
//    CODING_AGENT.md (cross-target membership exceptions).
//

import Foundation
import Core
import WidgetSurface
#if LUTHERAN_MAIN_APP
import os
import WidgetKit
#endif

extension SharedPlayerManager {
    // MARK: - Intent-Driven Playback Execution

    /// Returns whether the player execution engine (or host recovery) may start, resume,
    /// or recover audible playback right now.
    ///
    /// This is the **live recovery admission gate** for:
    /// - engine-internal paths (early-window recreate, KVO audible kick, buffer/safety net)
    /// - host technical recovery before a permitted raw ``play()`` (network reconnect, route change)
    ///
    /// Driven exclusively by `currentPlaybackIntent` (mutated only via ``updatePlaybackIntent(to:)``).
    /// Prefer this over deriving decisions from `currentVisualState.shouldAutoPlayOrResume`.
    ///
    /// Sticky rules: `.userPaused`, `.securityLocked`, and `.cleared` (via `isStickyPauseOrLock`)
    /// permanently block until an explicit user play clears them. For `.cleared` the visual is
    /// the dedicated blue chrome in-session; cold launch (no snapshot) sees `.prePlay`.
    /// `.sleepTimer` permits execution only while visual is still `.playing` (active countdown)
    /// or stream-switch hold-prePlay is set; after the timer fires, explicit play is required.
    ///
    /// Process isolation: does **not** consult App Group termination liveness. Prior-process
    /// quit markers are presentation-only (widget passive chrome / LA mirror distrust).
    ///
    /// - Returns: `true` when sticky intent allows audible work under the rules above.
    /// - SeeAlso: ``currentPlaybackIntent``, ``play()``, ``userRequestedPlay()``,
    ///   ``restoreVisualStateRespectingUserIntent()``,
    ///   DirectStreamingPlayer early-window recovery / `recreatePlayerItem()`,
    ///   resurrection table on ``SharedPlayerManager``.
    func canProceedWithPlayback() async -> Bool {
        ensureVisualStateLoaded()
        if currentPlaybackIntent.isStickyPauseOrLock { return false }
        if currentPlaybackIntent == .sleepTimer {
            return currentVisualState == .playing || holdPrePlayVisualUntilPlayback
        }
        return currentPlaybackIntent == .shouldBePlaying
    }

    /// Single internal entry point for all playback intent transitions.
    ///
    /// This is the **only** place that mutates the private `playbackIntent` backing
    /// store. All explicit user actions and sticky state changes must flow through here.
    ///
    /// After the intent is updated, `emit(.playbackIntentChanged(intent))` is called
    /// so that the authoritative `PlayerEvent` is delivered to all observers.
    ///
    /// - Parameter intent: The new authoritative intent.
    ///
    /// - Postcondition: `currentPlaybackIntent` reflects the value (sticky rules
    ///   for userPaused/securityLocked/cleared are enforced by callers before calling).
    ///   A `playbackIntentChanged` event has been emitted when the value actually changed.
    ///
    /// - SeeAlso: ``currentPlaybackIntent``, ``canProceedWithPlayback()``, ``emit(_:)``,
    ///   ``events``, CODING_AGENT.md.
    ///
    /// Internal to the actor.
    internal func updatePlaybackIntent(to intent: PlaybackIntent) {
        if playbackIntent != intent {
            #if DEBUG
            print("[SharedPlayerManager] playbackIntent: \(playbackIntent) → \(intent)")
            #endif
            playbackIntent = intent
            // Emit because a change to the current playback intent is a significant
            // domain transition observed by widgets, Live Activities, and UI.
            emit(.playbackIntentChanged(intent))
        }
    }
    
}

extension SharedPlayerManager {
    // MARK: - Public Async API
    //
    // These are the primary methods called by the main app, DirectStreamingPlayer recovery logic,
    // user intent paths, and widget action handlers (after they have performed their optimistic updates).

    /// Safe, single entry point to change the visual state from anywhere.
    /// (Notification handlers, MainActor, background tasks, etc.)
    ///
    /// - Postcondition: `currentVisualState` updated (with special thermal handling);
    ///   `.visualStateDidChange` emitted.
    ///
    /// - SeeAlso: ``applyVisualState(_:)``, ``currentVisualState``, `PlayerEvent.visualStateDidChange`,
    ///   CODING_AGENT.md, docs/Event-Driven-Refactor-Roadmap.md.
    ///
    /// AGENT NOTE: All significant visual transitions should prefer this entry or the
    /// internal apply helper so that emission is centralized and never duplicated.
    func setVisualState(_ state: PlayerVisualState) async {
        #if LUTHERAN_MAIN_APP
        if state == .thermalPaused {
            await cancelSleepTimer()
        }
        #endif
        applyVisualState(state)
        #if LUTHERAN_MAIN_APP
        await reconcileBackgroundPlaybackWidgetLivenessRefresh()
        #endif
    }

    /// Internal helper that performs the visual state assignment and emits the change event.
    ///
    /// Centralizes Tier 1 emission for `visualStateDidChange`. Used by `setVisualState`
    /// and by direct transition sites inside the actor after their semantic mutation.
    ///
    /// - Postcondition: `currentVisualState` set; event yielded if continuation active.
    internal func applyVisualState(_ state: PlayerVisualState) {
        currentVisualState = state
        emit(.visualStateDidChange(state))
    }
    
    /// Public async entry point for playing / resuming (the execution engine).
    ///
    /// This is the central implementation of playback start. It is **not** the public
    /// entry for new explicit user requests — those must go through `userRequestedPlay()`.
    ///
    /// Phase pipeline (order matters for resurrection / one-shot / intent correctness):
    /// 1. **Entry surfaces** — visual load, Now Playing configure, sleep-timer policy, sticky clear
    /// 2. **Preflight** — pure ``PlaybackPlayDecision`` early gates + one-shot / UITest side effects
    /// 3. **Security** — ``SecurityValidationFacade`` `.beforeAttach` → sticky re-check →
    ///    ``.securityLocked`` when permanently invalid, or grey ``.userPaused`` without attach
    ///    when every host failed transiently
    /// 4. **Post-security surfaces** — connecting ``.prePlay`` chrome + widget optimistic branch
    /// 5. **Engine attach** — tuning wait, soft-pause resume, widget-language align, ``attachAndPlay``
    ///
    /// Sticky pause is re-checked after every `await` that can interleave with user stop
    /// (validation, tuning, soft-resume, model align). Authoritative ``setPlaying()`` still
    /// arrives only from the engine (soft-resume rate kick or readyToPlay first-play kick).
    ///
    /// UITestMode: pure early outcome `.enterUITestIsolation` short-circuits *before*
    /// security validation and never reaches attach. Visual transition to .playing is still
    /// performed for explicit userRequestedPlay taps. Auto cold-launch play is prevented earlier
    /// in ViewController.viewDidLoad.
    ///
    /// Direct calls are permitted only for the cases documented on `userRequestedPlay()`.
    ///
    /// - SeeAlso: ``userRequestedPlay()``, ``setUserIntentToPlay()``,
    ///   ``PlaybackPlayDecision``, ``shouldNoOpPlayWhileAlreadyAudible()``,
    ///   ``clearUserPausedLockIfNeeded()``, ``canProceedWithPlayback()``,
    ///   ``stop()``,
    ///   RadioPlayerCoordinator (canonical switch methods + shims),
    ///   ``isRunningInUITestMode``, ViewController.viewDidLoad factory hygiene,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md (user pause during connect),
    ///   CODING_AGENT.md (test isolation requirements), <doc:Architecture>, <doc:Security-Invariants>.
    ///
    /// AGENT NOTE (SSOT): Early-gate *ordering* and connecting-chrome policy live in
    /// ``PlaybackPlayDecision``. After any edit to pure tables or phase side effects here,
    /// re-verify:
    ///   1. widget resume after .userPaused reaches the engine when signaled
    ///   2. cold launch still allowed exactly once via the prePlay one-shot (`initialPlaybackHasRun`)
    ///   3. explicit .userPaused remains sticky (never bypassed for automatic play)
    ///   4. pause during validation / attach never leaves play proceeding to audible start
    ///   5. second play while already audible is always a no-op (engine-truth idempotency)
    ///   6. stream-switch hold-prePlay is retained until engine ``setPlaying()``
    /// Cross-update the resurrection table, userRequestedPlay doc, and
    /// coordinator architecture comment.
    func play() async {
        await preparePlayEntrySurfaces()

        // AGENT NOTE: Explicit user play requests must have already run setUserIntentToPlay()
        // (via `userRequestedPlay()` or by establishing an active playback intent before an
        // internal `play()` call). See the Precondition on `userRequestedPlay()`.

        guard let context = await runPlayPreflightPhase() else {
            return
        }

        switch await runPlaySecurityValidationPhase() {
        case .abortedSticky, .permanentlyLocked, .abortedTransient:
            return
        case .validated:
            break
        }

        switch await runPlayPostSecuritySurfacesPhase() {
        case .finished:
            return
        case .continueToAttach:
            break
        }

        await runPlayEngineAttachPhase(context: context)
    }

    // MARK: - Play pipeline phases
    //
    // `play()` is a thin sequential executor. Pure decision tables stay in
    // ``PlaybackPlayDecision``; each phase below owns the matching side effects only.

    /// Classification carried from preflight into the engine-attach phase.
    private struct PlayPipelineContext: Sendable, Equatable {
        let classification: PlaybackPlayClassification

        var isStreamSwitch: Bool { classification == .streamSwitch }
        var isResume: Bool { classification == .resume }
    }

    /// Outcome of ``runPlaySecurityValidationPhase()``.
    ///
    /// ``abortedTransient`` means ``beforeAttach`` returned false and Core is not
    /// permanently invalid. Playback does not attach. Intent is left unchanged.
    private enum PlaySecurityPhaseResult: Sendable {
        case validated
        case abortedSticky
        case permanentlyLocked
        /// All-host transient DNS failure. Grey pause, no security lock, no attach.
        case abortedTransient
    }

    /// Outcome of ``runPlayPostSecuritySurfacesPhase()``.
    private enum PlayPostSecuritySurfaceResult: Sendable {
        /// Main-app path: proceed to tuning / soft-resume / attach.
        case continueToAttach
        /// Terminal surface work finished (widget optimistic branch).
        case finished
    }

    /// Phase 1 — load visual SSOT, Now Playing controls, sleep-timer policy, sticky clear.
    ///
    /// Stream-switch with an active sleep-timer intent preserves the timer; all other
    /// play entries cancel it on the main app. Every entry then restores `AVPlayer`
    /// relative gain to `1` so a sleep-timer fade cannot leak into the next start.
    /// That restore is the single pipeline site for user play, resume, stream switch,
    /// widget / Live Activity / Siri intents, Control Center, and remote
    /// commands — they all reach ``play()``. Early ``userRequestedPlay()`` returns that
    /// never call ``play()`` use the same helper.
    private func preparePlayEntrySurfaces() async {
        ensureVisualStateLoaded()
        let preserveSleepTimerForStreamSwitch =
            holdPrePlayVisualUntilPlayback && currentPlaybackIntent == .sleepTimer
        #if LUTHERAN_MAIN_APP
        await configureNowPlayingControlsIfNeeded()
        if !preserveSleepTimerForStreamSwitch {
            await cancelSleepTimer()
        } else {
            #if DEBUG
            print("[SharedPlayerManager] play() — preserving active sleep timer during stream switch")
            #endif
        }
        // Unity even when no timer was armed, and on the preserve path (fade cancelled,
        // countdown kept). UITest isolation returns before engine attach, so this has
        // to live here rather than next to `player.play()`.
        await restoreUnityPlaybackGainForPlaybackStart()
        #endif

        // Always clear .userPaused / .cleared / elapsed-sleep-timer locks at the absolute top of play()
        // so widget play, Control Center, lock screen, and Siri share one entry hygiene path.
        await clearUserPausedLockIfNeeded()
    }

    /// Phase 2 — classify play entry, evaluate pure early gates, apply one-shot / pipeline flags.
    ///
    /// - Returns: ``PlayPipelineContext`` when production security + attach should continue;
    ///   `nil` when an early outcome already finished (block, skip, or UITest isolation).
    private func runPlayPreflightPhase() async -> PlayPipelineContext? {
        #if DEBUG
        print("[SharedPlayerManager] SharedPlayerManager.play() ENTERED – currentPlaybackIntent = \(currentPlaybackIntent), currentVisualState = \(currentVisualState)")
        #endif

        let playClassification = PlaybackPlayDecision.classify(
            holdPrePlayVisualUntilPlayback: holdPrePlayVisualUntilPlayback,
            hasCompletedTrueColdLaunchPlay: hasCompletedTrueColdLaunchPlay
        )
        let isTrueColdLaunchPlay = playClassification == .trueColdLaunch

        let alreadyAudible = await shouldNoOpPlayWhileAlreadyAudible()
        // Process isolation: early gates use only in-process sticky intent / pipeline / engine
        // truth. App Group termination liveness is never a play input (widget passive chrome only).
        // DEBUG: the play-security seam forces the production security outcome under the XCTest
        // host. ``isRunningInUITestMode`` itself stays true so engine attach remains a no-op.
        #if DEBUG
        let isUITestModeForPlayGates = Self.isRunningInUITestMode
            && !(unsafe Self._test_bypassUITestModeForPlaySecurityValidation)
        #else
        let isUITestModeForPlayGates = Self.isRunningInUITestMode
        #endif
        let earlyDecision = PlaybackPlayDecision.evaluateEarlyGates(
            PlaybackPlayDecisionInputs(
                isStickyPauseOrLock: currentPlaybackIntent.isStickyPauseOrLock,
                isPlaybackStartPipelineActive: isPlaybackStartPipelineActive,
                alreadyAudibleMatchingSelection: alreadyAudible,
                isPrePlayVisual: currentVisualState == .prePlay,
                initialPlaybackHasRun: initialPlaybackHasRun,
                isActivePlaybackIntent: currentPlaybackIntent.isActivePlaybackIntent,
                isTrueColdLaunchPlay: isTrueColdLaunchPlay,
                isUITestMode: isUITestModeForPlayGates
            )
        )

        if let setInitial = earlyDecision.setInitialPlaybackHasRun {
            initialPlaybackHasRun = setInitial
        }
        if earlyDecision.markTrueColdLaunchCompleted {
            hasCompletedTrueColdLaunchPlay = true
        }

        switch earlyDecision.outcome {
        case .blockStickyPauseOrLock:
            #if DEBUG
            print("[SharedPlayerManager] play() blocked — sticky \(currentPlaybackIntent) (explicit play required)")
            #endif
            clearPlaybackStartPipeline()
            return nil

        case .skipDuplicateStartPipeline:
            #if DEBUG
            print("[SharedPlayerManager] play() — start pipeline already active, skipping duplicate entry")
            #endif
            // Same-stream Connecting only. Orchestrated language switch must have cleared
            // this latch in ``resetToPrePlayForNewStream`` (or the skip-reset play
            // continuation) before calling ``play()`` again.
            return nil

        case .skipAlreadyAudible:
            #if DEBUG
            print("[SharedPlayerManager] SharedPlayerManager.play() — already audibly playing matching selection, skipping attachAndPlay (idempotent)")
            #endif
            return nil

        case .skipDuplicateAutomaticPrePlay:
            #if DEBUG
            print("SharedPlayerManager.play() – skipping duplicate automatic prePlay playback")
            #endif
            return nil

        case .enterUITestIsolation:
            isPlaybackStartPipelineActive = true
            #if DEBUG
            print("[SharedPlayerManager] play() UITestMode — skipping SecurityValidationFacade, attachAndPlay, and all widget/Live Activity work")
            #endif
            clearStreamSwitchPrePlayHold()
            // Only set minimal visual state for test assertions. Do NOT call setPlaying()
            // because it triggers Live Activities and Now Playing.
            if currentPlaybackIntent.isActivePlaybackIntent {
                currentVisualState = .playing
            }
            clearPlaybackStartPipeline()
            return nil

        case .proceedToSecurityValidation:
            isPlaybackStartPipelineActive = true
            #if DEBUG
            switch playClassification {
            case .streamSwitch:
                print("SharedPlayerManager.play() – stream-switch play, proceeding")
            case .trueColdLaunch:
                print("SharedPlayerManager.play() – cold-launch first play, proceeding")
            case .resume:
                print("SharedPlayerManager.play() – resume play, proceeding")
            }
            #endif
            return PlayPipelineContext(classification: playClassification)
        }
    }

    /// Phase 3 — Core security validation via ``SecurityValidationFacade`` before attach.
    ///
    /// ``validate(_:)`` with ``.beforeAttach`` returns false both when an authoritative
    /// TXT answer omits ``SecurityConfiguration/expectedSecurityModel`` and when every
    /// security-model host fails transiently. ``isPermanentlyInvalid()`` is the branch.
    /// Permanent invalidity locks ``.securityLocked`` (same path as pinning failure and
    /// streaming HTTP 403). An all-host transient timeout paints grey ``.userPaused``
    /// through ``markPlaybackStoppedByStreamFailure(_:)``, leaves
    /// ``PlaybackIntent/shouldBePlaying`` or ``PlaybackIntent/sleepTimer`` unchanged,
    /// and returns without attaching. It does not present the security-model alert
    /// (that alert follows ``.securityLocked`` only) and does not cancel the sleep timer.
    ///
    /// Sticky pause after each `await` wins, including the permanent-flag read, so a
    /// lock-screen / Live Activity / headset pause during validation is not overwritten
    /// and never optimistic-starts audio.
    ///
    /// - Returns: ``PlaySecurityPhaseResult/validated`` when attach may continue;
    ///   ``abortedSticky`` when pause or an existing lock won; ``permanentlyLocked``
    ///   after an authoritative failure; ``abortedTransient`` when validation failed
    ///   and Core is not permanently invalid.
    /// - Important: ``abortedTransient`` is not a successful validation. Attach stays
    ///   refused until a later ``validate(_:)`` returns true. The prePlay one-shot is
    ///   unchanged: grey ``.userPaused`` plus an active intent lets a later ``play()``
    ///   enter this phase again.
    /// - SeeAlso: ``SecurityValidationFacade/isPermanentlyInvalid()``,
    ///   ``markPlaybackStoppedByStreamFailure(_:)``, ``PlaybackIntent/securityLocked``,
    ///   ``play()``, ``<doc:Security-Invariants>``, CODING_AGENT.md.
    private func runPlaySecurityValidationPhase() async -> PlaySecurityPhaseResult {
        let isValid = await SecurityValidationFacade.validate(.beforeAttach)

        #if DEBUG
        print("🔐 SecurityValidationFacade.beforeAttach returned: \(isValid)")
        if !isValid {
            print("[SharedPlayerManager] Validation failed → bailing out of playback")
        } else {
            print("[SharedPlayerManager] Validation passed → proceeding with playback")
        }
        #endif

        // User may have paused during security validation. Sticky intent wins — do not attach.
        if abortPlayPipelineIfSticky(debugLabel: "after security validation") {
            return .abortedSticky
        }

        guard isValid else {
            // False covers authoritative rejection and all-host transient DNS.
            // The permanent flag is the same branch the engine uses for status chrome.
            let permanentlyInvalid = await SecurityValidationFacade.isPermanentlyInvalid()

            // Pause or lock during the flag read must not be overwritten.
            if abortPlayPipelineIfSticky(debugLabel: "after permanent-invalidity read") {
                return .abortedSticky
            }

            if permanentlyInvalid {
                #if DEBUG
                print("[SharedPlayerManager] Permanent security validation failure — locking UI to .securityLocked")
                #endif

                #if LUTHERAN_MAIN_APP
                await cancelSleepTimer(restorePlaybackIntent: false)
                #endif

                // Use apply so visualStateDidChange is emitted (Tier 1).
                applyVisualState(.securityLocked)

                updatePlaybackIntent(to: .securityLocked)
                clearPlaybackStartPipeline()

                await self.saveCurrentState()

                #if DEBUG
                print("[SharedPlayerManager] Security lock applied – currentVisualState is now .securityLocked")
                #endif
                return .permanentlyLocked
            }

            #if DEBUG
            print("[SharedPlayerManager] Transient security validation failure — grey .userPaused, intent unchanged, no attach")
            #endif
            // Grey pause, intent unchanged (.shouldBePlaying or .sleepTimer). No security alert.
            // Sleep timer stays armed. Pipeline must clear so a later play() can validate again.
            await markPlaybackStoppedByStreamFailure(.transientFailure)
            clearPlaybackStartPipeline()
            return .abortedTransient
        }

        return .validated
    }

    /// Phase 4 — connecting chrome + extension optimistic surfaces (no engine attach yet).
    ///
    /// Connecting ``.prePlay`` only (never ``setPlaying()``) until soft-resume or readyToPlay.
    /// Same-stream soft-pause resume skips Connecting (gapless audio would outrun yellow chrome).
    /// Stream-switch hold stays true so yellow ``.prePlay`` persists until engine ``setPlaying()``.
    /// Widget process finishes here with optimistic visual + pending action; main app continues.
    private func runPlayPostSecuritySurfacesPhase() async -> PlayPostSecuritySurfaceResult {
        let canSoftResume = await canSoftResumeSameStreamForPlayChrome()
        // One of the three mailbox-scoped skips. Leaving visual at `.userPaused`
        // here is what a later status save persists. The boolean is not still true
        // for that save; it is cleared when the mailbox returns.
        if !retainHomeWidgetPauseHoldUntilAudible,
           PlaybackPlayDecision.shouldApplyConnectingPrePlayChrome(
            visualState: currentVisualState,
            isActivePlaybackIntent: currentPlaybackIntent.isActivePlaybackIntent,
            canSoftResumeSameStream: canSoftResume
        ) {
            applyVisualState(.prePlay)
            #if DEBUG
            print("[SharedPlayerManager] play() — connecting chrome (.prePlay) before soft-resume / attach")
            #endif
        }
        #if DEBUG
        if canSoftResume {
            print("[SharedPlayerManager] play() — soft-resume eligible; retaining visual until authoritative playing")
        } else if holdPrePlayVisualUntilPlayback {
            print("[SharedPlayerManager] play() — stream-switch prePlay hold retained until engine setPlaying")
        } else {
            print("[SharedPlayerManager] play() — deferring setPlaying until soft-resume or readyToPlay kick")
        }
        #endif

        if isRunningInWidget() {
            handleWidgetPlay()
            // Extension does not own engine attach; main-app pipeline state is authoritative there.
            clearPlaybackStartPipeline()
            return .finished
        }

        return .continueToAttach
    }

    /// Phase 5 — main-app engine path: tuning wait, soft-pause resume, language align, attach.
    ///
    /// Pipeline stays active until engine ``setPlaying()`` or user ``stop()`` so Connecting
    /// toggles can still cancel attach. No ``saveCurrentState()`` here — observers own that.
    private func runPlayEngineAttachPhase(context: PlayPipelineContext) async {
        #if LUTHERAN_MAIN_APP
        await waitForTuningSoundIfActive()
        // Pause during tuning sound must not reach attachAndPlay / first-play kick.
        if abortPlayPipelineIfSticky(debugLabel: "after tuning wait") {
            return
        }

        var declinedSoftPauseForLanguageChange = false
        var freshAttachAfterHardTeardown = false
        if context.isResume {
            let resumed = await DirectStreamingPlayer.shared.resumeFromSoftPauseIfAvailable()
            if resumed {
                await rehydrateStreamMetadataFromStashIfNeeded()
                #if DEBUG
                print("[SharedPlayerManager] Resumed from soft pause — skipped attachAndPlay")
                #endif
                // Soft-resume publishes authoritative playing (clears pipeline in setPlaying).
                // It does not schedule the startup safety net and does not change host.
                return
            }
            // Soft-resume may await; re-check sticky pause before full reattach.
            if abortPlayPipelineIfSticky(debugLabel: "after soft-pause resume attempt") {
                return
            }
            declinedSoftPauseForLanguageChange = await DirectStreamingPlayer.shared.softPauseResumeRequiresStreamReattach()
            if declinedSoftPauseForLanguageChange {
                DirectStreamingPlayer.shared.resetInitialPlaybackCountersForNewStream()
            } else {
                // User pause and paused station switch hard-tear the item. Classification
                // stays `.resume` (cold launch already completed, hold is clear) but there
                // is nothing to gapless-resume. First-attach recovery must run. Do not set
                // stream-switch hold and do not clear ICY again.
                let attachState = await MainActor.run {
                    DirectStreamingPlayer.shared.currentPlaybackAttachState()
                }
                freshAttachAfterHardTeardown =
                    !attachState.isSoftPaused && attachState.attachedItemLanguageCode == nil
            }
        }

        let attachContext = PlaybackPlayDecision.attachContext(
            classification: context.classification,
            declinedSoftPauseForLanguageChange: declinedSoftPauseForLanguageChange,
            freshAttachAfterHardTeardown: freshAttachAfterHardTeardown
        )
        #if DEBUG
        if attachContext == .freshAttachAfterHardTeardown {
            print("[SharedPlayerManager] play() — fresh attach after hard teardown (first-attach recovery; not stream-switch hold)")
        }
        #endif
        #else
        let attachContext = PlaybackPlayDecision.attachContext(
            classification: context.classification,
            declinedSoftPauseForLanguageChange: false
        )
        #endif

        await alignSelectedStreamWithPersistedWidgetLanguageIfNeeded(
            isStreamSwitchPlay: context.isStreamSwitch
        )

        // Final sticky re-check immediately before engine attach (last await may have been
        // prepareStreamChoice(.modelOnly) or soft-pause helpers above).
        if abortPlayPipelineIfSticky(debugLabel: "before attachAndPlay") {
            return
        }

        let stream = DirectStreamingPlayer.shared.selectedStream
        #if DEBUG
        print("[SharedPlayerManager] Setting stream to: \(stream)")
        #endif

        await DirectStreamingPlayer.shared.attachAndPlay(to: stream, context: attachContext)
    }

    /// Aborts the active start pipeline when sticky pause/lock is set.
    ///
    /// - Parameter debugLabel: Human-readable site for DEBUG logs (e.g. `"after tuning wait"`).
    /// - Returns: `true` when the caller must return from the play pipeline.
    @discardableResult
    private func abortPlayPipelineIfSticky(debugLabel: String) -> Bool {
        guard currentPlaybackIntent.isStickyPauseOrLock else { return false }
        #if DEBUG
        print("[SharedPlayerManager] play() aborted \(debugLabel) — sticky \(currentPlaybackIntent)")
        #endif
        clearPlaybackStartPipeline()
        return true
    }

    /// Aligns `DirectStreamingPlayer.selectedStream` to a persisted widget snapshot language
    /// when this is **not** a stream-switch play.
    ///
    /// Defensive alignment for *widget switch* timing only (see Widget SwitchStreamIntent
    /// optimistic persist + Darwin). Conditioned on the *existence of a persisted snapshot*
    /// so we only override the Direct model when a widget wrote a fresh language choice.
    ///
    /// When no snapshot exists (post-clearAllLocalState, first-run, or privacy no-widgets
    /// paths) we must **not** clobber here. Those paths seed selectedStream via
    /// preferredMainAppInitialLanguageCode() → bestInitialLanguageCode(). Using
    /// preferredWidgetLanguage() would force the widget privacy hard-default "en".
    ///
    /// Stream-switch reconciliation: orchestrators call prepareStreamChoice(.switchPrep) /
    /// switchToStream before resetToPrePlayForNewStream + play(). Alignment must not
    /// re-apply a snapshot that still holds the old language.
    private func alignSelectedStreamWithPersistedWidgetLanguageIfNeeded(
        isStreamSwitchPlay: Bool
    ) async {
        guard !isStreamSwitchPlay else { return }
        guard let snapshot = Self.loadPersistedWidgetState() else { return }
        let preferredLang = snapshot.currentLanguage
        guard DirectStreamingPlayer.shared.selectedStream.languageCode != preferredLang else {
            return
        }
        let synced = Self.streamForLanguageCode(preferredLang)
        guard synced.languageCode == preferredLang else { return }
        #if DEBUG
        print("[SharedPlayerManager] Aligning selectedStream to persisted widget language \(preferredLang) (was \(DirectStreamingPlayer.shared.selectedStream.languageCode)) before attachAndPlay")
        #endif
        await DirectStreamingPlayer.shared.prepareStreamChoice(synced, preparation: .modelOnly)
    }
    
    /// Forces the visual state to `.securityLocked` (permanent failure) and persists it.
    ///
    /// Used for a stream HTTP 403 whose query is not the embedded security model, and
    /// for other callers that only need the visual lock. A 403 that already carries
    /// ``SecurityConfiguration/expectedSecurityModel`` does not call this for the first
    /// refused cluster. When every production cluster has refused, use
    /// ``lockPlaybackBecauseEveryProductionClusterRejectedEmbeddedSecurityModel()``,
    /// which also sets ``PlaybackIntent/securityLocked``.
    ///
    /// - SeeAlso: ``lockPlaybackBecauseEveryProductionClusterRejectedEmbeddedSecurityModel()``,
    ///   ``DirectStreamingPlayer/noteEmbeddedSecurityModelRejection(url:statusCode:)``
    func setSecurityLocked() async {
        #if LUTHERAN_MAIN_APP
        await cancelSleepTimer(restorePlaybackIntent: false)
        #endif
        applyVisualState(.securityLocked)
        await self.saveCurrentState()
        
        #if DEBUG
        print("[SharedPlayerManager] Security lock applied from server 403 response")
        #endif
    }

    /// Locks visual and intent when every production cluster has refused the embedded model.
    ///
    /// ``canProceedWithPlayback()`` stays false until an explicit play clears the sticky
    /// intent. That later play still does not open a refused cluster: attach sees the
    /// process set and calls this again. No stream URL is built here.
    ///
    /// - SeeAlso: ``setSecurityLocked()``,
    ///   ``DirectStreamingPlayer/finishBecauseEveryProductionClusterRejectedEmbeddedSecurityModel()``,
    ///   ``PlaybackIntent/securityLocked``
    func lockPlaybackBecauseEveryProductionClusterRejectedEmbeddedSecurityModel() async {
        #if LUTHERAN_MAIN_APP
        await cancelSleepTimer(restorePlaybackIntent: false)
        #endif
        applyVisualState(.securityLocked)
        updatePlaybackIntent(to: .securityLocked)
        await saveCurrentState()
        #if DEBUG
        print("[SharedPlayerManager] Security lock — every production cluster rejected the embedded model")
        #endif
    }
    
    /// Called whenever the *user* explicitly requests playback start or resume
    /// (in-app button, lock screen, Control Center, home widgets via pending, Live Activity,
    /// Siri/Shortcuts, CarPlay, security retry, and so on). The registered
    /// `lutheranradio://` link is not one of these callers.
    ///
    /// This is the **single authoritative explicit-play entry point**.
    ///
    /// Contract (in order):
    /// 1. Thermal refuse while device is still stressed (policy chrome stays).
    /// 2. Wait until in-flight stream-switch orchestrators finish, then abort if
    ///    pause arrived during that wait. A paused language switch must not overlap
    ///    Play attach.
    /// 3. Connecting: fresh connect (inside first-byte grace, no safety-net retry) is an
    ///    idempotent no-op so a 1 s connect does not stack ``attachAndPlay``. Stale Connecting
    ///    (attach older than first-byte grace, or safety net already retried) nudges
    ///    ``DirectStreamingPlayer/nudgeStaleConnectingPlay()`` on the **existing** item —
    ///    never a second attach.
    /// 4. Idempotent no-op while already audibly playing the selected language — **before**
    ///    ``setUserIntentToPlay()`` so chrome is never forced through Connecting and the
    ///    secured item is never rebuilt (engine-truth; no wall-clock bypass).
    /// 5. (Main-app only) `configureNowPlayingControlsIfNeeded()`
    /// 6. `setUserIntentToPlay()` — sticky pause/clear → Connecting ``.prePlay`` (skipped when
    ///    same-stream soft-pause resume is available), then
    ///    `updatePlaybackIntent(to: .shouldBePlaying)`, saves.
    /// 7. `play()` — the execution engine (defensive clear, classify cold/stream-switch/resume,
    ///    sticky/one-shot/security guards, connecting chrome, engine drive; ``setPlaying()`` only
    ///    after soft-resume or readyToPlay audible kick). Soft-paused same-language resume still
    ///    reaches ``DirectStreamingPlayer/resumeFromSoftPauseIfAvailable()`` (not step 4).
    ///    On the main app, this entry notes the engine first
    ///    (``noteExplicitUserPlayForBackgroundHold()``) and clears that note when `play()`
    ///    returns. Background ``startPlayback`` may then keep a finite `UIApplication` task
    ///    until the existing kick. The note does not call `play()`. Cold launch and recovery
    ///    call `play()` without it. Foreground does not begin the task.
    ///
    /// - Precondition: Must be used for every *explicit user* "start playing" surface.
    ///   Raw `play()` is reserved for:
    ///   1. cold-launch initial (after factory reset, active intent already established),
    ///   2. internal continuation when playback intent is already active (canonical switch
    ///      resume paths end of attach),
    ///   3. host technical recovery that has already passed ``canProceedWithPlayback()``
    ///      (network reconnect, route `newDeviceAvailable` — not engine-internal recreate),
    ///   4. the private widget branch inside `play()` itself.
    ///
    ///   Engine-internal stall / ICY / item-failure recovery does **not** call `play()`.
    ///   It re-checks ``canProceedWithPlayback()`` and uses secured
    ///   `recreatePlayerItem()` / rate kicks under the current attach generation.
    ///
    /// - Postcondition: `currentPlaybackIntent` is `.shouldBePlaying` (or derived) and
    ///   (if allowed) playback proceeds or is initiated. When already audibly playing
    ///   matching selection, state is unchanged (optional surface reaffirm only).
    ///
    /// - SeeAlso: ``play()``, ``setUserIntentToPlay()``, ``shouldNoOpPlayWhileAlreadyAudible()``,
    ///   ``clearUserPausedLockIfNeeded()``, ``currentPlaybackIntent``,
    ///   ``canProceedWithPlayback()``,
    ///   ``waitUntilStreamSwitchOrchestrationIdle()``,
    ///   ``DirectStreamingPlayer/nudgeStaleConnectingPlay()``,
    ///   ``DirectStreamingPlayer/isConnectingAttachStale()``,
    ///   ``DirectStreamingPlayer/explicitBackgroundPlayHoldDecision(signal:context:)``,
    ///   RadioPlayerCoordinator.completeStreamSwitch,
    ///   RadioPlayerCoordinator.switchToStreamFromWidget,
    ///   CODING_AGENT.md (Single Source of Truth Principles),
    ///   <doc:Architecture>, PlayerVisualState.swift (resurrection table cross-ref).
    ///
    /// AGENT NOTE: This method + `play()` are the SSOT for playback initiation semantics.
    /// Any new call site (new intent, CarPlay, etc.) must use `userRequestedPlay()` for
    /// explicit user play. Direct `play()` (without a preceding explicit play request)
    /// is only for the four permitted internal/recovery/cold cases listed in the
    /// Precondition. Update this doc, the resurrection table, and the architecture block
    /// in RadioPlayerCoordinator together.
    /// Never duplicate the set + play sequence.
    func userRequestedPlay() async {
        #if DEBUG
        print("SharedPlayerManager.userRequestedPlay() — setUserIntentToPlay + play() for explicit user intent")
        #endif

        // Thermal gate: while the device is still stressed, keep thermal chrome and do not
        // re-enter validation/attach. Cool-down auto-resume uses `shouldAutoResumeOnThermalRecovery`.
        // When cooled but visual still `.thermalPaused`, allow explicit play (sanitizes via intent path).
        if currentVisualState.blocksPlannedPlay && Self.isDeviceThermallyStressed() {
            #if DEBUG
            print("[SharedPlayerManager] userRequestedPlay() refused — thermal gate still active")
            #endif
            return
        }

        // A paused language switch silent-stops an overlapping Play attach and leaves
        // the start pipeline active. Wait until that orchestrator has finished engine
        // prep and the destination snapshot write. Internal attaching-switch ``play()``
        // does not enter here.
        let pauseEpochAtEntry = explicitUserPauseEpoch
        await waitUntilStreamSwitchOrchestrationIdle()
        if explicitUserPauseEpoch != pauseEpochAtEntry {
            #if DEBUG
            print("[SharedPlayerManager] userRequestedPlay() aborted — pause arrived while waiting for stream switch")
            #endif
            return
        }

        // Connecting: a second play plan must not re-run security validation or stack
        // another attach on a fresh start pipeline. After first-byte grace (or a safety-net
        // retry) the pipeline is stale — nudge the existing item instead of swallowing Play.
        if isConnectingPlayback {
            #if LUTHERAN_MAIN_APP
            let stale = await DirectStreamingPlayer.shared.isConnectingAttachStale()
            if stale {
                #if DEBUG
                print("[SharedPlayerManager] userRequestedPlay() — stale Connecting, nudging existing item (no second attach)")
                #endif
                if sleepTimerFadeTask != nil {
                    await cancelSleepTimer(restorePlaybackIntent: false)
                }
                await restoreUnityPlaybackGainForPlaybackStart()
                await DirectStreamingPlayer.shared.nudgeStaleConnectingPlay()
                return
            }
            #endif
            #if DEBUG
            print("[SharedPlayerManager] userRequestedPlay() no-op — playback start pipeline already active (Connecting)")
            #endif
            return
        }

        // Already audibly playing the selected language: do not force Connecting via
        // `setUserIntentToPlay` and do not rebuild the secured item. Soft-paused resume
        // does not hit this branch (engine rate is 0).
        if await shouldNoOpPlayWhileAlreadyAudible() {
            #if DEBUG
            print("[SharedPlayerManager] userRequestedPlay() no-op — already audibly playing matching selection")
            #endif
            #if LUTHERAN_MAIN_APP
            // Already audible, so this return never reaches ``play()``. A mid-fade Play
            // aborts the pending stop and restores unity; a quiet duplicate Play only
            // restores gain (an interruption may have left the ramp cancelled).
            if sleepTimerFadeTask != nil {
                await cancelSleepTimer()
            }
            await restoreUnityPlaybackGainForPlaybackStart()
            // Light surface reaffirm only — no visual/intent mutation, no attach.
            await refreshAllMediaSurfaces(liveActivity: .updateIfActive)
            #endif
            return
        }

        #if LUTHERAN_MAIN_APP
        await configureNowPlayingControlsIfNeeded()
        // Background lock-screen / Live Activity Play reaches startPlayback and returns
        // before the existing kick. Note the request so that path can keep the process
        // scheduled. Cold launch and recovery call play() without this note.
        // Foreground still does not begin the task. Cleared when play() returns.
        await MainActor.run {
            DirectStreamingPlayer.shared.noteExplicitUserPlayForBackgroundHold()
        }
        #endif
        await setUserIntentToPlay()
        await play()   // ← Fixed: no try/catch needed (play() is now non-throwing)
        #if LUTHERAN_MAIN_APP
        await MainActor.run {
            DirectStreamingPlayer.shared.clearUnconsumedExplicitUserPlayForBackgroundHold()
        }
        #endif
    }

    /// Whether a second play request must no-op because playback is already audible on the
    /// currently selected language (or UITest chrome already reports authoritative `.playing`).
    ///
    /// Production signal is engine-truth via ``DirectStreamingPlayer/isActuallyPlaying()`` plus
    /// same-language attach (``DirectStreamingPlayer/softPauseResumeRequiresStreamReattach()`` is
    /// false). Soft-paused same-stream resume is **not** a no-op: soft silence has rate 0, so
    /// `isActuallyPlaying` is false and the caller proceeds to soft-resume.
    ///
    /// **Invariant:** Engine-truth only — never gate on wall-clock “cold launch grace” or a
    /// resurrected prior-process snapshot. A redundant play must never tear down a live
    /// secured item.
    ///
    /// - Returns: `true` when the caller should return without `attachAndPlay` / intent thrash.
    /// - Precondition: Sticky pause/lock and stream-switch hold are handled separately
    ///   (`false` here so intentional switch attach and pause→play resume stay open).
    /// - SeeAlso: ``userRequestedPlay()``, ``play()``,
    ///   ``DirectStreamingPlayer/resumeFromSoftPauseIfAvailable()``,
    ///   ``DirectStreamingPlayer/isActuallyPlaying()``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   CODING_AGENT.md (Single Source of Truth Principles), <doc:Architecture>.
    ///
    /// AGENT NOTE: Single source of truth for play-while-already-playing idempotency.
    /// Both ``userRequestedPlay()`` (before ``setUserIntentToPlay()``) and ``play()`` must
    /// consult this helper. Do not re-introduce a visual-only skip or a process-age timer.
    internal func shouldNoOpPlayWhileAlreadyAudible() async -> Bool {
        if currentPlaybackIntent.isStickyPauseOrLock {
            return false
        }
        // Stream-switch hold means a new attach is intentional — never treat as already-playing.
        if holdPrePlayVisualUntilPlayback {
            return false
        }

        #if LUTHERAN_MAIN_APP
        // Engine-truth: already audible on the attached language matching `selectedStream`.
        if DirectStreamingPlayer.shared.isActuallyPlaying() {
            let needsLanguageReattach =
                await DirectStreamingPlayer.shared.softPauseResumeRequiresStreamReattach()
            if needsLanguageReattach {
                return false
            }
            return true
        }

        // UITestMode has no real AVPlayer rate. Authoritative chrome `.playing` with an active
        // playback intent is the stand-in so unit tests can prove idempotency without network audio.
        if Self.isRunningInUITestMode,
           currentVisualState == .playing,
           currentPlaybackIntent.isActivePlaybackIntent {
            return true
        }
        #endif

        return false
    }
    
    /// Explicitly records that the user performed a manual pause or stop.
    /// This locks `.userPaused` (sticky resurrection blocker) so that resurrection
    /// paths are blocked until the next explicit user play.
    ///
    /// Called from DirectStreamingPlayer user-action stop paths and certain
    /// coordinator surfaces. The visual + intent mutations here are the SSOT.
    ///
    /// - Postcondition: visual = .userPaused, intent = .userPaused,
    ///   persisted, and `streamDidPause` emitted.
    ///
    /// - SeeAlso: ``setUserPaused()``, ``stop()``, ``emit(_:)``, `PlayerEvent.streamDidPause`,
    ///   `DirectStreamingPlayer.stop(reason:)`, `DirectStreamingPlayer.markAsUserPaused()`,
    ///   ``testMarkAsUserPausedEmissionOrderMatchesCanonicalMutationSequence``,
    ///   docs/Event-Driven-Refactor-Roadmap.md (Tier 5 emission order),
    ///   CODING_AGENT.md (resurrection tables).
    ///
    /// - Note: Emission subsequence matches ``setUserPaused()`` (`visualStateDidChange` →
    ///   `playbackIntentChanged` → `streamDidPause` → `persistedWidgetStateDidUpdate`).
    ///   Both surfaces persist via ``saveCurrentState()`` after mutation; consumers observe
    ///   the same pause vocabulary regardless of which canonical entry was invoked.
    ///
    /// AGENT NOTE: Emission site for pause is after mutation. This method is called
    /// by the player; do not move pause decision logic here.
    func markAsUserPaused() async {
        ensureVisualStateLoaded()

        #if LUTHERAN_MAIN_APP
        await cancelSleepTimer(restorePlaybackIntent: false)
        #endif
        
        #if DEBUG
        print("[SharedPlayerManager] markAsUserPaused() called – forcing .userPaused to block resurrection")
        #endif
        
        // We are inside the actor, so mutation is allowed
        applyVisualState(.userPaused)
        
        updatePlaybackIntent(to: .userPaused)

        // Privacy-gated early sticky snapshot so home refresh sees .userPaused before
        // deferred save (same race as ``stop()``).
        persistEarlyStickyUserPausedSnapshotIfPrivacyAllows()
        
        // Emission after the state mutation (visual + intent). Authoritative for
        // streamDidPause. All save / notify paths remain exactly as before.
        emit(.streamDidPause)
        
        // Persist the locked state (may no-op when early sticky already wrote identical chrome)
        await saveCurrentState()
        
        #if LUTHERAN_MAIN_APP
        await refreshAllMediaSurfaces(liveActivity: .updateIfActive)
        await reconcileBackgroundPlaybackWidgetLivenessRefresh()
        #endif
        
        #if DEBUG
        print("[SharedPlayerManager] Visual state locked to .userPaused")
        #endif
    }

    /// Privacy-gated early sticky ``.userPaused`` session snapshot after memory lock.
    ///
    /// Home timeline refresh derives non-carried events (``streamDidStop``,
    /// ``playbackIntentChanged``, ``streamDidPause``) from ``loadPersistedWidgetState()``.
    /// Without this write, those events re-read lagging ``.playing`` while soft silence
    /// still runs and the authoritative ``saveCurrentState()`` has not yet landed —
    /// producing a brief home ``.playing`` flash after sticky pause is already locked.
    ///
    /// Also projects privacy-gated ``homeWidgetLiveChrome`` via ``savePersistedWidgetState``
    /// (``.userPaused`` + current language) so extension Providers can paint pause before soft
    /// silence completes — same honesty window as the early session snapshot.
    ///
    /// - Precondition: ``currentVisualState`` is already ``.userPaused`` (caller locked memory).
    /// - Postcondition: When ``hasActiveWidgets`` (or widget-process bypass) allows writes,
    ///   the in-process session snapshot visual is ``.userPaused``, live-chrome mirror matches
    ///   when the gate is open, and ``PlayerEvent/persistedWidgetStateDidUpdate`` may emit.
    ///   When the privacy gate is closed, no snapshot / mirror write occurs (write suppression
    ///   unchanged).
    /// - Note: Reuses ``savePersistedWidgetState(visualState:language:streamMetadata:hasError:)``
    ///   only — no parallel write path. Later ``saveCurrentState()`` may no-op via snapshot-
    ///   unchanged skip when chrome is already aligned.
    /// - SeeAlso: ``stop()``, ``setUserPaused()``, ``markAsUserPaused()``,
    ///   ``stampHomeWidgetLiveChromeFromSession(visualState:language:hasError:reason:)``,
    ///   ``WidgetRefreshManager/refreshWouldRegressPersistedSnapshot(executing:persisted:isImmediate:)``,
    ///   ``WidgetRefreshManager/deriveRefreshParameters(for:)``,
    ///   docs/Widget-Presentation-Dataflow.md (sticky pause home refresh authority),
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§5.2 sticky pause, §5.4).
    internal func persistEarlyStickyUserPausedSnapshotIfPrivacyAllows() {
        guard Self.hasActiveWidgets || Self.isWidgetProcess() else {
            #if DEBUG
            print("[SharedPlayerManager] Early sticky userPaused snapshot suppressed (no active widgets)")
            #endif
            return
        }
        let prior = Self.loadPersistedWidgetState()
        let language: String
        if let priorLanguage = prior?.currentLanguage, !priorLanguage.isEmpty {
            language = priorLanguage
        } else {
            language = Self.preferredWidgetLanguage()
        }
        let hasError = prior?.hasError ?? false
        // Session snapshot + live-chrome projection (``.userPaused``) before engine teardown.
        savePersistedWidgetState(
            visualState: .userPaused,
            language: language,
            hasError: hasError
        )
        #if DEBUG
        print("[SharedPlayerManager] Early sticky userPaused session snapshot written (home refresh authority)")
        #endif
    }
    
    /// Public async entry point for stopping playback.
    ///
    /// Immediately locks visual state to `.userPaused` (sticky resurrection protection) and persists it,
    /// then awaits engine hard teardown (main app path) or schedules the widget stop action.
    ///
    /// - Important: Sticky intent is locked **before** the engine stop so that any in-flight
    ///   attach still suspended on security validation / server selection / session activation
    ///   re-checks ``canProceedWithPlayback()`` and discards without audible start.
    ///   `DirectStreamingPlayer.stop` also advances its attach generation so post-await start
    ///   paths cannot complete against a paused chrome surface.
    ///
    /// - Important: User pause tears down Icecast. The live body is loaded via
    ///   a custom ``AVAssetResourceLoader`` + ``StreamingSessionDelegate`` keep-alive
    ///   `URLSession`. `AVPlayer.pause()` does not cancel that task, so a retained item would
    ///   keep receiving MP3 while chrome shows paused. Engine-complete means loaders
    ///   cancelled, item niled, ``isSoftPaused == false``, then ``deactivateAudioSessionAsync()``.
    ///   Apple’s `canUseNetworkResourcesForLiveStreamingWhilePaused` does not apply (not HLS).
    ///   Play after pause is ``userRequestedPlay()`` → full ``attachAndPlay`` (Connecting chrome).
    ///
    /// - Important: Media surfaces for **engine-complete** Now Playing and a second
    ///   Live Activity reconcile are refreshed **after** hard teardown + session deactivation.
    ///   Sticky visual lock + `streamDidStop` remain immediate; the engine is told
    ///   `applyUserPauseVisualLock: false` so it does not re-enter ``setUserPaused()`` /
    ///   ``markAsUserPaused()`` (no second surface storm, no `streamDidPause` after `streamDidStop`).
    ///   `silent: true` skips nested engine persist / status; this method owns the snapshot write.
    ///
    /// - Important: **Pause honesty (Live Activity):** at sticky lock time this path always
    ///   warms the durable LA toggle mirror to ``.userPaused`` (not gated by home widgets) and,
    ///   on the main app, publishes optimistic ActivityKit ContentState via
    ///   ``WidgetIntentExecution/pushOptimisticLiveActivityToggleContent(visualState:)`` **before**
    ///   hard teardown completes. That replaces a stale system-held Connecting (``.prePlay``)
    ///   glyph without requiring owned visual to have been ``.playing`` first, and preserves
    ///   language chrome. Post-teardown ``refreshAllMediaSurfaces`` remains the engine-complete
    ///   ownership path (suppresses when optimistic content already matches).
    ///
    /// - Postcondition: visual + intent forced to `.userPaused` (sticky barrier for recovery),
    ///   privacy-gated early sticky session snapshot written when widgets are active,
    ///   durable LA toggle mirror = `.userPaused`, main-app optimistic LA ContentState pushed,
    ///   engine item gone and audio session deactivated (main), authoritative ``saveCurrentState()``
    ///   performed (privacy-gated; may no-op when early sticky already matched), surfaces
    ///   notified once after teardown, and `streamDidStop` emitted.
    ///   On the main app, an in-app Crowded or Resource word is cleared
    ///   (``RadioPlayerCoordinator/clearStationTerminalStatusForExplicitPause()``).
    ///   The engine stop is silent and emits no status key, so that word would otherwise
    ///   stay on the already-applied pause pill.
    ///   Listener pause also hides the informational service-status line
    ///   (``RadioPlayerCoordinator/clearServiceStatusLineOnRecovery()``).
    ///   Path loss uses ``stopForNetworkPathLoss()`` so that line stays while the
    ///   no-internet failure is still the visible chrome. Failure teardown uses
    ///   ``markPlaybackStoppedByStreamFailure(_:)`` and does not enter this method.
    ///   Do not hide the line from ``PlayerVisualState/userPaused`` or
    ///   ``PlayerEvent/streamDidStop`` alone: those also appear while a failure
    ///   is still on screen.
    ///   Does **not** run ``performSessionAndWidgetTeardown`` (paused Live Activity stays until
    ///   resign-active / terminate).
    ///
    /// - SeeAlso: ``stopForNetworkPathLoss()``, ``setUserPaused()``, ``markAsUserPaused()``, ``emit(_:)``,
    ///   ``persistEarlyStickyUserPausedSnapshotIfPrivacyAllows()``,
    ///   `PlayerEvent.streamDidStop`,
    ///   `DirectStreamingPlayer.stopAndWait(reason:silent:applyUserPauseVisualLock:)`,
    ///   `DirectStreamingPlayer.deactivateAudioSessionAsync()`,
    ///   ``persistLiveActivityToggleVisualStateMirror(_:)``,
    ///   ``WidgetIntentExecution/pushOptimisticLiveActivityToggleContent(visualState:)``,
    ///   ``userRequestedPlay()``, ``canProceedWithPlayback()``,
    ///   ``RadioPlayerCoordinator/clearServiceStatusLineOnRecovery()``,
    ///   CODING_AGENT.md (resurrection protection, SSOT stop path),
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   docs/Widget-Presentation-Dataflow.md (Cleanup Invariant, sticky pause home refresh),
    ///   docs/Service-Status-TXT.md.
    ///
    /// AGENT NOTE: `.streamDidStop` is emitted here after the immediate mutation
    /// because `stop()` is the public authoritative stop entry. Widget vs main paths
    /// preserved; engine stop is awaited so chrome cannot lead audio.
    public func stop() async {
        await performStickyStop(hidingInformationalServiceStatusLine: true)
    }

    /// Sticky pause after the network path drops.
    ///
    /// Same resurrection barrier as ``stop()``: visual and intent lock to
    /// `.userPaused`, and the listener must play again after the path returns.
    /// The informational service-status line stays, because path loss still
    /// shows the no-internet failure. Listener pause, Siri, widget, Control,
    /// Live Activity, and media-transport pause use ``stop()``, which hides
    /// that line.
    ///
    /// - Postcondition: Same sticky pause as ``stop()``. On the main app, a
    ///   shown service-status line is left in place.
    /// - SeeAlso: ``stop()``,
    ///   ``RadioPlayerCoordinator/stopPlaybackForNetworkPathLoss()``,
    ///   docs/Service-Status-TXT.md
    func stopForNetworkPathLoss() async {
        await performStickyStop(hidingInformationalServiceStatusLine: false)
    }

    /// Sticky pause shared by listener ``stop()`` and path-loss stop.
    ///
    /// - Parameter hidingInformationalServiceStatusLine: Listener pause hides
    ///   the extra line. Path loss leaves it, because the no-internet failure
    ///   is still on screen.
    private func performStickyStop(hidingInformationalServiceStatusLine: Bool) async {
        ensureVisualStateLoaded()

        #if LUTHERAN_MAIN_APP
        await cancelSleepTimer(restorePlaybackIntent: false)
        #endif
        
        #if DEBUG
        print("[SharedPlayerManager] SharedPlayerManager.stop() ENTERED – currentVisualState = \(currentVisualState)")
        #endif

        // Cancel Connecting as well as audible play — pipeline must not outlive sticky pause.
        clearPlaybackStartPipeline()
        explicitUserPauseEpoch &+= 1

        // Note: Lock .userPaused IMMEDIATELY at the very top
        // This closes the race window that causes resurrection after pause.
        applyVisualState(.userPaused)

        updatePlaybackIntent(to: .userPaused)

        // Early sticky session snapshot (privacy-gated) so home refresh derivation and
        // regress checks see .userPaused before engine teardown / deferred saveCurrentState.
        // Without this, non-carried streamDidStop / playbackIntentChanged re-read lagging
        // .playing and can execute a home playing flash after sticky pause is locked.
        persistEarlyStickyUserPausedSnapshotIfPrivacyAllows()

        // Emission of streamDidStop after the core mutation (visual + intent + early snapshot).
        // Distinguishes terminal stop from transient pause for future observers.
        // Additive only.
        emit(.streamDidStop)

        // The engine stop below is silent, so no status key arrives to clear Crowded
        // or Resource. The pill is already `.userPaused` after a capacity failure, and
        // ``updateUI(for:)`` returns before it would clear. Do not clear on that visual
        // alone: the failure uses it to show the word.
        // Listener pause also hides the informational service-status line here.
        // Path loss keeps that line: the no-internet failure is still on screen,
        // and `status_paused` is not emitted by this silent stop.
        #if LUTHERAN_MAIN_APP
        await MainActor.run {
            let owner = RadioPlayerCoordinator.inProcessLanguageChromeOwner
            owner?.clearStationTerminalStatusForExplicitPause()
            if hidingInformationalServiceStatusLine {
                owner?.clearServiceStatusLineOnRecovery()
            }
        }
        #endif

        // Durable LA planning signal at sticky lock — not gated by home-widget write
        // suppression — so extension multi-source resolve prefers userPaused over a
        // system-held Connecting freeze even before soft silence / ActivityKit acceptance.
        Self.persistLiveActivityToggleVisualStateMirror(.userPaused)

        #if DEBUG
        print("[SharedPlayerManager] userPaused locked immediately in stop() (resurrection protection active)")
        #endif

        if isRunningInWidget() {
            handleWidgetStop()
            return
        }

        // Optimistic LA ContentState before hard teardown so lock-screen pause glyph tracks
        // even when owned content was still Connecting (stale stream-switch freeze).
        // Engine-complete refreshAllMediaSurfaces below remains the post-teardown reconcile.
        #if LUTHERAN_MAIN_APP
        await WidgetIntentExecution.pushOptimisticLiveActivityToggleContent(visualState: .userPaused)
        #endif

        // Main app path — await Icecast teardown so Now Playing / Live Activity cannot flip
        // while the keep-alive data task is still running. silent: true skips nested persist
        // and status (this method already emitted streamDidStop and will save once).
        // applyUserPauseVisualLock: false — sticky lock already applied above.
        await DirectStreamingPlayer.shared.stopAndWait(
            reason: .userAction,
            silent: true,
            applyUserPauseVisualLock: false
        )

        // Keep parsed metadata in the snapshot so widgets can show a subdued last-known
        // program line while paused. Next Play is a full attach (new ICY), not soft-resume.

        // Always save after engine teardown
        await saveCurrentState()
        
        notifyMainApp(action: "pause")
        
        #if LUTHERAN_MAIN_APP
        // Item is gone; holding AVAudioSession would keep the process audio-active until
        // a later lock-cycle teardown. Surfaces refresh after deactivation.
        _ = await DirectStreamingPlayer.shared.deactivateAudioSessionAsync()
        await refreshAllMediaSurfaces(liveActivity: .updateIfActive)
        await performPostStopWidgetHygiene()
        await reconcileBackgroundPlaybackWidgetLivenessRefresh()
        #endif
        
        #if DEBUG
        print("[SharedPlayerManager] stop() completed – visualState locked to .userPaused, Icecast torn down, audio session deactivated, surfaces refreshed")
        #endif
    }
    
    /// Nonisolated entry point for stream switching (signaling + dispatch).
    ///
    /// - **Extension / cold widget host:** immediately schedule optimistic state +
    ///   pending action via App Group + Darwin. The authoritative main-app drain is
    ///   `RadioPlayerCoordinator.handleWidgetSwitchToLanguage` →
    ///   `switchToStreamFromWidget(to:index:actionId:)`.
    /// - **Presentable main-app Live Activity / home chips:** do **not** use this
    ///   façade. ``WidgetIntentExecution/executeInProcessStreamSwitch`` calls
    ///   ``DirectStreamingPlayer/switchToStream(_:)`` and paints chrome via
    ///   ``RadioPlayerCoordinator/syncLanguageChromeFromChosenStream`` — no
    ///   `pendingAction*` and no Darwin ``radio.lutheran.widget.action``.
    /// - **Main-app forwarding (Siri, shortcuts, some legacy):** forwards directly to
    ///   `DirectStreamingPlayer.switchToStream` (the engine prep SSOT).
    ///
    /// **Full UI stream choice from flag taps in the main app** must go through
    /// `RadioPlayerCoordinator.completeStreamSwitch` (via `handleLanguageSelection`)
    /// so that main-app-only tuning sound, needle animation, prePlay hold coordination,
    /// and precise `resetToPrePlayForNewStream` + `play()` timing stay owned in one place.
    ///
    /// - SeeAlso: `DirectStreamingPlayer.switchToStream`,
    ///   `RadioPlayerCoordinator.completeStreamSwitch`,
    ///   `RadioPlayerCoordinator.switchToStreamFromWidget(to:index:actionId:)`,
    ///   `RadioPlayerCoordinator.handleWidgetSwitchToLanguage`,
    ///   `RadioPlayerCoordinator.handleLanguageSelection`,
    ///   ``WidgetIntentExecution/executeInProcessStreamSwitch(targetStream:)``,
    ///   CODING_AGENT.md (Single Source of Truth Principles + "Cross-target shared source files").
    nonisolated func switchToStream(_ stream: DirectStreamingPlayer.Stream) async {
        if isRunningInWidget() {
            // Widget path must stay nonisolated and synchronous/fast
            handleWidgetSwitch(to: stream)
            return
        }
        
        // Main app path
        await DirectStreamingPlayer.shared.switchToStream(stream)
    }
    
    // MARK: - Visual State Management (User Intent)
    //
    // These methods are the canonical ways to record explicit user intent and to
    // restore state while always respecting the sticky .userPaused / .securityLocked rules.

    /// Reset to `.prePlay` (and clear the cold-launch one-shot guard) so that
    /// a real language/stream switch behaves **exactly** like the initial
    /// cold-launch playback path.
    ///
    /// Establishes Connecting chrome for an active-intent stream/language switch.
    ///
    /// Called from stream-switch paths (`handleLanguageSelection`, `completeStreamSwitch`,
    /// `switchToStreamFromWidget`, Siri intents, widget/shortcut). Enables the cold-launch-like
    /// first-play path after a switch while preserving sticky pause / security protection on
    /// non-resume paths.
    ///
    /// **Switch timing contract (chrome before teardown):**
    /// For an *active* playback intent, call this **before** the engine silent `.streamSwitch`
    /// stop and **with** the destination language when known. That order guarantees Live Activity
    /// / Now Playing never advertise `.playing` mid teardown, and never show Connecting with the
    /// **prior** stream’s language chrome for a frame while the engine model still points at the
    /// old stream. Engine prep (`DirectStreamingPlayer.switchToStream`) may update the stream
    /// model after this hold is active; `saveCurrentState` / `play()` prefer the Direct model
    /// under the hold. Home-widget session language snapshot writes remain the caller’s job via
    /// awaited `updateUserDefaultsLanguage` → `saveCombinedWidgetState` after model prep.
    ///
    /// - Parameters:
    ///   - preserveActiveSleepTimer: When true, the sleep timer (if any) is left running
    ///     across the switch (rare; normally false).
    ///   - connectingLanguageCode: Destination stream language for LA / durable language mirror
    ///     on the immediate Connecting surface refresh. Pass the target code whenever the
    ///     caller knows it (widget switch, flag tap, Siri). When `nil`, language chrome follows
    ///     ``mainAppLiveActivityLanguageCode()`` (may still be the prior stream until engine prep).
    ///
    /// - Postcondition: `currentVisualState == .prePlay`, `holdPrePlayVisualUntilPlayback == true`,
    ///   `initialPlaybackHasRun == false`, ``isPlaybackStartPipelineActive == false``, soft-pause
    ///   ICY stash cleared (no stale program title across languages). When `connectingLanguageCode`
    ///   is non-empty, durable LA language mirror and ``liveActivityLanguageCodeForContentPush()``
    ///   report that code for the hold duration. Privacy-gated ``homeWidgetLiveChrome`` projects
    ///   ``.prePlay`` + destination language (never mid-hold ``.playing``) when the home-widget
    ///   write gate is open. Main-app media surfaces refreshed so lock-screen chrome shows
    ///   Connecting + target language. The follow-on ``play()`` is a **new** start — not a
    ///   duplicate of a superseded Connecting attach.
    ///
    /// - Important: Clearing the start-pipeline latch here does **not** arm a new one. Resign-active
    ///   still preserves this yellow window via ``isStreamSwitchPrePlayHoldActive``. Do not set
    ///   ``isPlaybackStartPipelineActive`` before ``play()``.
    ///
    /// - SeeAlso: ``liveActivityLanguageCodeForContentPush()``, ``play()``, ``saveCurrentState()``,
    ///   ``clearPlaybackStartPipeline()``,
    ///   ``stampHomeWidgetLiveChromeFromSession(visualState:language:hasError:reason:)``,
    ///   ``clearSoftPauseMetadataStashForLanguageChange()``,
    ///   ``refreshAllMediaSurfaces(liveActivity:widgetRefresh:widgetRefreshImmediate:)``,
    ///   `RadioPlayerCoordinator.completeStreamSwitch`, `RadioPlayerCoordinator.switchToStreamFromWidget`,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§5.2 switch hold, §9),
    ///   docs/cold-launch-streamplay-regression-checklist.md (§6),
    ///   CODING_AGENT.md (Single Source of Truth Principles).
    func resetToPrePlayForNewStream(
        preserveActiveSleepTimer: Bool = false,
        connectingLanguageCode: String? = nil
    ) async {
        #if LUTHERAN_MAIN_APP
        if !preserveActiveSleepTimer {
            await cancelSleepTimer(restorePlaybackIntent: false)
        } else {
            // Keep the deadline. Drop an in-progress ramp and restore unity now so the
            // switch does not keep playing at the faded gain.
            await restoreUnityPlaybackGainForPlaybackStart()
        }
        #endif
        // Note: Always clear .userPaused / .cleared lock for widget pure-play actions
        // This makes widget play/pause 100% reliable (was missing in pure-play path)
        await clearUserPausedLockIfNeeded()

        // A new stream choice supersedes any in-flight ``play()`` start. Silent `.streamSwitch`
        // stop advances attach generation, so the previous attach cannot ``setPlaying()`` to
        // clear this latch. Leave it set and the orchestrator’s follow-on ``play()`` no-ops
        // (`skipDuplicateStartPipeline`) — yellow Connecting, no audio.
        #if DEBUG
        if isPlaybackStartPipelineActive {
            print("[SharedPlayerManager] resetToPrePlayForNewStream — clearing superseded start pipeline")
        }
        #endif
        clearPlaybackStartPipeline()

        applyVisualState(.prePlay)
        #if LUTHERAN_MAIN_APP
        await reconcileBackgroundPlaybackWidgetLivenessRefresh()
        #endif
        holdPrePlayVisualUntilPlayback = true
        initialPlaybackHasRun = false
        // Destination language for the hold-time surface push (before selectedStream updates).
        if let connectingLanguageCode, !connectingLanguageCode.isEmpty {
            streamSwitchConnectingLanguageCode = connectingLanguageCode
            Self.persistLiveActivityLanguageMirror(connectingLanguageCode)
        } else {
            streamSwitchConnectingLanguageCode = nil
        }
        // Drop prior-language program title before any language mirror / LA push so ContentState
        // cannot show "playing + old title + new language" during silent engine teardown.
        _clearIcyMetadataStash()
        await saveCurrentState()

        #if LUTHERAN_MAIN_APP
        // Push Connecting chrome immediately with target language when provided (do not wait
        // for setPlaying or a later post-switch language write).
        await refreshAllMediaSurfaces(liveActivity: .updateIfActive)
        #endif

        // NOTE: Home-widget session language snapshot is still authored by callers via
        // awaited updateUserDefaultsLanguage() → saveCombinedWidgetState() after engine model prep.
        
        #if DEBUG
        let languageNote = connectingLanguageCode.map { " language=\($0)" } ?? ""
        print("[SharedPlayerManager] resetToPrePlayForNewStream() — state reset to .prePlay for atomic stream switch\(languageNote)")
        #endif
    }

    /// Internal helper **only** for the privacy "clear local state" path.
    /// Performs a clean reset of visual/intent/metadata/guards to .cleared visual ("Cleared" blue pill + clear_local_state_done)
    /// + .cleared intent. **without** any persistence side-effects (no saveCurrentState, no persistWidgetSnapshot, no liveness bump).
    /// The .cleared intent (in the current process) is the hard blocker (canProceedWithPlayback, play() top guard,
    /// recovery, startPlayback etc.). Visual .cleared gives explicit post-reset confirmation in the current session
    /// (distinct from yellow connecting). A subsequent cold launch sees .prePlay because removeAllLocalPlaybackKeys
    /// + hasActiveWidgets=false + no snapshot. Home timeline wakes must not publish leftover
    /// Connecting ``.prePlay`` + last-stream language (snapshot-absent metadata is ``.cleared``
    /// while the privacy-clear hold is closed). This prevents grey .userPaused mixing or
    /// Connecting chrome after clear.
    /// On next launch the no-snapshot path in ensureVisualStateLoaded allows the normal cold-launch flow.
    /// SECURITY: This touches only in-memory actor state for the current process.
    func resetStateToClearedForPrivacy() {
        Self.clearInMemorySessionSnapshot()
        applyVisualState(.cleared)
        clearStreamSwitchPrePlayHold()
        initialPlaybackHasRun = false
        updatePlaybackIntent(to: .cleared)
        // Use the canonical clear helper (which now also emits .metadataDidUpdate(nil)).
        // Distinct from language-change: no NowPlayingInfo or widget persist here.
        _clearIcyMetadataStash()

        #if DEBUG
        print("[SharedPlayerManager] resetStateToClearedForPrivacy — in-memory SSOT reset to .cleared (blue) + .cleared intent (no persist; .cleared blocks recovery until explicit play)")
        #endif
    }
    
    /// Called only when the user taps the play button (or widget play action).
    /// Clears the .userPaused lock so resume is allowed.
    /// Clears `.userPaused` so `play()` can proceed via explicit `.shouldBePlaying` intent.
    /// Also moves thermal / security recovery chrome to Connecting (``.prePlay``) before
    /// validation so control surfaces do not keep policy-error glyphs while a recovery play runs.
    ///
    /// Same-stream soft-pause resume is an exception: Connecting is skipped and sticky visual
    /// is retained until engine ``setPlaying()`` so home widgets do not paint post-audible
    /// Connecting chrome on the gapless path. Home-widget fresh attach is a second skip,
    /// ``retainHomeWidgetPauseHoldUntilAudible``, and only while that mailbox is in flight.
    /// The boolean is already false when a background ``play()`` returns before the item
    /// is ready. Do not add another Connecting stamp on the assumption that the boolean
    /// still covers the wait until ``setPlaying()``.
    ///
    /// - SeeAlso: ``play()``, ``canSoftResumeSameStreamForPlayChrome()``,
    ///   ``retainHomeWidgetPauseHoldUntilAudible``,
    ///   ``PlaybackPlayDecision/shouldApplyConnectingPrePlayChrome(visualState:isActivePlaybackIntent:canSoftResumeSameStream:)``,
    ///   docs/Widget-Presentation-Dataflow.md (home soft-resume refresh authority).
    func setUserIntentToPlay() async {
        ensureVisualStateLoaded()

        #if LUTHERAN_MAIN_APP
        await cancelSleepTimer(restorePlaybackIntent: false)
        #endif
        
        #if DEBUG
        print("[SharedPlayerManager] setUserIntentToPlay() called – clearing sticky / policy chrome for explicit play")
        #endif

        let canSoftResume = await canSoftResumeSameStreamForPlayChrome()
        
        if currentVisualState == .userPaused
            || currentPlaybackIntent == .cleared
            || currentVisualState == .cleared
            || currentVisualState == .thermalPaused
            || currentVisualState == .securityLocked {
            // Mailbox-scoped. This is not a hold that lasts until `setPlaying()`.
            if !retainHomeWidgetPauseHoldUntilAudible,
               PlaybackPlayDecision.shouldApplyConnectingPrePlayChrome(
                visualState: currentVisualState,
                isActivePlaybackIntent: true,
                canSoftResumeSameStream: canSoftResume
            ) {
                applyVisualState(.prePlay)
                #if DEBUG
                print("[SharedPlayerManager] setUserIntentToPlay() → .prePlay with .shouldBePlaying (resume/clear/recovery path)")
                #endif
            } else {
                #if DEBUG
                print("[SharedPlayerManager] setUserIntentToPlay() — retaining \(currentVisualState) until authoritative playing")
                #endif
            }
        }
        
        updatePlaybackIntent(to: .shouldBePlaying)
        
        // Widget language selection while paused relies on optimistic PersistedWidgetState.
        // Explicitly align Direct's model here (before saveCurrentState) so that:
        // - the snapshot written by this resume path carries the user-chosen language, and
        // - attachAndPlay later in play() sees the correct stream even if the switch
        //   reconciliation was debounced or a prior model value lingered.
        // This upholds the "switch while paused + follow-on play uses preferred-lang alignment"
        // contract documented in handleWidgetSwitch + signalWidgetSwitchAction.
        if let snapshot = Self.loadPersistedWidgetState() {
            let preferredLang = snapshot.currentLanguage
            if !preferredLang.isEmpty,
               DirectStreamingPlayer.shared.selectedStream.languageCode != preferredLang {
                let synced = Self.streamForLanguageCode(preferredLang)
                if synced.languageCode == preferredLang {
                    #if DEBUG
                    print("[SharedPlayerManager] setUserIntentToPlay alignment: using persisted lang \(preferredLang) (was \(DirectStreamingPlayer.shared.selectedStream.languageCode))")
                    #endif
                    await DirectStreamingPlayer.shared.prepareStreamChoice(synced, preparation: .modelOnly)
                }
            }
        }
        
        await saveCurrentState()
    }
    
    /// Records that playback stopped due to stream failure (decode/network), not explicit user pause.
    ///
    /// Grey `.userPaused` visual supports error UI; `playbackIntent` stays unchanged (typically
    /// `.shouldBePlaying`) so language switches can auto-resume without an extra play tap.
    /// Does not set sticky ``PlaybackIntent/userPaused`` — stream failure is not an explicit user pause.
    ///
    /// Emission of the classified `streamDidFail` occurs here after the mutation. This is the
    /// existing surface that DirectStreamingPlayer calls (passing the value it classified via
    /// `StreamErrorType.from(error:)`) for terminal failures.
    ///
    /// - Parameter errorType: The classified failure owned and computed by the player.
    ///   Default preserves behavior for coordinator/test call sites.
    ///
    /// - Postcondition: `currentVisualState == .userPaused`; `playbackIntent` unchanged;
    ///   snapshot saved; `.streamDidFail(errorType)` emitted via the authoritative emitter.
    ///   All classification, early-window retry, recreate, and stop decisions remain in
    ///   `DirectStreamingPlayer`.
    ///
    /// - SeeAlso: ``emit(_:)``, ``events``, `PlayerEvent.streamDidFail`,
    ///   ``setPlaying()``, ``stop()``, ``setUserPaused()``, ``markAsUserPaused()``,
    ///   `StreamErrorType`, `DirectStreamingPlayer` (early-window recovery + `recreatePlayerItem`),
    ///   `RadioPlayerCoordinator.completeStreamSwitch` / `switchToStreamFromWidget` (auto-resume
    ///   when intent remains active),
    ///   docs/cold-launch-streamplay-regression-checklist.md (§6.12),
    ///   docs/Event-Driven-Refactor-Roadmap.md, CODING_AGENT.md.
    ///
    /// AGENT NOTE: Single source of truth for stream-failure visual mutation. Emission after
    /// mutation. Classification stays in DirectStreamingPlayer. Intent is intentionally left
    /// unchanged so language switches can auto-resume after a recoverable failure.
    func markPlaybackStoppedByStreamFailure(_ errorType: StreamErrorType = .permanentFailure) async {
        ensureVisualStateLoaded()

        #if DEBUG
        print("[SharedPlayerManager] markPlaybackStoppedByStreamFailure() — visual .userPaused, intent unchanged (\(playbackIntent))")
        #endif

        applyVisualState(.userPaused)

        // Emission *after* the state mutation (visual). This is the required location.
        // The payload carries the exact classified value from the player.
        emit(.streamDidFail(errorType))

        await saveCurrentState()
        #if LUTHERAN_MAIN_APP
        await refreshAllMediaSurfaces(liveActivity: .updateIfActive)
        await reconcileBackgroundPlaybackWidgetLivenessRefresh()
        #endif
    }
    
    /// Sets the visual state to `.userPaused` (sticky) and the playback intent
    /// to `.userPaused`, persists the snapshot, and notifies surfaces.
    ///
    /// This is the canonical surface for recording an explicit user-initiated pause
    /// (from DirectStreamingPlayer mark paths, remote commands, etc.). Sticky
    /// ``PlaybackIntent/userPaused`` is the recovery barrier (not a wall-clock pause stamp).
    ///
    /// - Postcondition: visual = .userPaused, intent = .userPaused,
    ///   snapshot written, and `streamDidPause` emitted.
    ///
    /// - SeeAlso: ``markAsUserPaused()``, ``stop()``, ``emit(_:)``,
    ///   `PlayerEvent.streamDidPause`, `DirectStreamingPlayer.markAsUserPaused()`,
    ///   CODING_AGENT.md.
    ///
    /// AGENT NOTE: `.streamDidPause` is emitted after the mutation here. Callers
    /// (including Direct) continue to invoke `setUserPaused()` unchanged.
    func setUserPaused() async {
        ensureVisualStateLoaded()
        explicitUserPauseEpoch &+= 1

        #if LUTHERAN_MAIN_APP
        await cancelSleepTimer(restorePlaybackIntent: false)
        #endif
        applyVisualState(.userPaused)
        
        updatePlaybackIntent(to: .userPaused)

        // Privacy-gated early sticky snapshot so home refresh sees .userPaused before
        // deferred save (same race as ``stop()``).
        persistEarlyStickyUserPausedSnapshotIfPrivacyAllows()
        
        // Emission after state mutation. Authoritative emitter site for pause.
        // Additive: saveCurrentState + NowPlaying + LA paths are unaltered.
        emit(.streamDidPause)
        
        await saveCurrentState()
        #if LUTHERAN_MAIN_APP
        await refreshAllMediaSurfaces(liveActivity: .updateIfActive)
        await reconcileBackgroundPlaybackWidgetLivenessRefresh()
        #endif
    }
    
    /// Whether an audible item may clear the attaching Connecting hold.
    ///
    /// The body lives here because the widget extension compiles this file and does not
    /// compile ``DirectStreamingPlayer``’s engine. ``setPlaying(audibleAttachedLanguage:enforceAttachingDestination:)``
    /// calls it in the same actor turn, before the hold is cleared.
    /// ``DirectStreamingPlayer/shouldPublishAuthoritativePlayingForAudibleItem(canProceedWithPlayback:isStreamSwitchPrePlayHoldActive:attachedItemLanguageCode:destinationLanguageCode:attachGenerationSnapshot:currentAttachGeneration:)``
    /// forwards here.
    ///
    /// ``canProceedWithPlayback`` is not enough. While the attaching hold is active,
    /// ``attachedItemLanguageCode`` must equal ``destinationLanguageCode``
    /// (``streamSwitchConnectingLanguageCode``). A caller snapshot that differs from
    /// ``currentAttachGeneration`` does not publish and does not clear the hold.
    /// When the hold is inactive, language is not consulted (cold start, soft-pause
    /// resume, and fresh attach stay on the existing path).
    ///
    /// - Parameters:
    ///   - canProceedWithPlayback: ``canProceedWithPlayback()``.
    ///   - isStreamSwitchPrePlayHoldActive: ``isStreamSwitchPrePlayHoldActive``.
    ///   - attachedItemLanguageCode: Language bound to the current item.
    ///   - destinationLanguageCode: ``streamSwitchConnectingLanguageCode``.
    ///   - attachGenerationSnapshot: Generation the caller captured, when it has one.
    ///     Pass `nil` from this actor: ``playbackAttachGeneration`` is not actor state.
    ///   - currentAttachGeneration: ``playbackAttachGeneration`` at the decision.
    ///     Pass `0` from this actor when the snapshot is `nil`.
    /// - Returns: `true` when ``setPlaying`` may clear the hold for this item.
    /// - SeeAlso: ``setPlaying(audibleAttachedLanguage:enforceAttachingDestination:)``,
    ///   ``DirectStreamingPlayer/publishAuthoritativePlayingIfNeeded(attachGenerationSnapshot:)``,
    ///   ``beginAttachingStreamSwitchPrePlayHold(languageCode:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
    /// - Note: Pure decision. No actor state.
    nonisolated static func shouldPublishAuthoritativePlayingForAudibleItem(
        canProceedWithPlayback: Bool,
        isStreamSwitchPrePlayHoldActive: Bool,
        attachedItemLanguageCode: String?,
        destinationLanguageCode: String?,
        attachGenerationSnapshot: UInt64?,
        currentAttachGeneration: UInt64
    ) -> Bool {
        guard canProceedWithPlayback else { return false }
        if let attachGenerationSnapshot, attachGenerationSnapshot != currentAttachGeneration {
            return false
        }
        guard isStreamSwitchPrePlayHoldActive else { return true }
        guard let attachedItemLanguageCode, !attachedItemLanguageCode.isEmpty,
              let destinationLanguageCode, !destinationLanguageCode.isEmpty,
              attachedItemLanguageCode == destinationLanguageCode else {
            return false
        }
        return true
    }

    /// Sets the visual state to `.playing` (and the intent to `.shouldBePlaying`
    /// unless a sleep timer is active) and persists the authoritative snapshot.
    ///
    /// Call only when the engine has started or resumed **audible** output (or UITestMode
    /// asserts that transition without real audio). Production call sites:
    /// soft-pause resume after rate kick, readyToPlay first-play kick / KVO playing via
    /// ``DirectStreamingPlayer`` `publishAuthoritativePlayingIfNeeded`, interruption resume.
    /// While an attaching Connecting hold is active, that publish helper calls this only
    /// when ``attachedItemLanguageCode`` matches ``streamSwitchConnectingLanguageCode``.
    /// A previous item that is still audible must not clear the hold.
    ///
    /// - Important: Do **not** call from the start of ``play()`` or from `startPlayback` while
    ///   still awaiting `.readyToPlay`. Connecting chrome must stay `.prePlay` (rate 0, play
    ///   affordance) until this method runs. ``publishAuthoritativePlayingIfNeeded(attachGenerationSnapshot:)``
    ///   passes `enforceAttachingDestination: true` so a previous item cannot clear a hold
    ///   that is already visible. The hold check and ``clearStreamSwitchPrePlayHold()``
    ///   run in this actor turn, before any await.
    ///
    /// - Parameters:
    ///   - audibleAttachedLanguage: ``DirectStreamingPlayer/attachedItemLanguageCode`` when
    ///     the engine is enforcing the attaching-destination gate. Ignored when
    ///     `enforceAttachingDestination` is false.
    ///   - enforceAttachingDestination: When `true`, return without clearing the hold
    ///     unless ``shouldPublishAuthoritativePlayingForAudibleItem`` allows this item.
    ///     Default `false` keeps direct callers (tests, already-decided audible start) unchanged.
    /// - Postcondition: When the attaching-destination gate refuses, visual and hold are unchanged.
    ///   Otherwise `currentVisualState == .playing`, intent updated if appropriate,
    ///   stream-switch hold cleared, snapshot saved (when the privacy gate allows) with
    ///   privacy-gated ``homeWidgetLiveChrome`` projected as ``.playing`` + current language,
    ///   Now Playing / Live Activity surfaces notified via
    ///   ``refreshAllMediaSurfaces(liveActivity: .startOrUpdate)`` (main app, skipped in UITestMode),
    ///   and `streamDidStart` emitted after the visual + intent mutations.
    ///
    /// - SeeAlso: ``emit(_:)``, ``refreshAllMediaSurfaces(liveActivity:widgetRefresh:widgetRefreshImmediate:)``,
    ///   ``stampHomeWidgetLiveChromeFromSession(visualState:language:hasError:reason:)``,
    ///   `DirectStreamingPlayer.startPlayback(context:)`, ``play()``, ``markPlaybackStoppedByStreamFailure(_:)``,
    ///   `PlayerEvent.streamDidStart`, docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§5.2 setPlaying),
    ///   CODING_AGENT.md (SSOT for visual/intent, additive event emission).
    ///
    /// AGENT NOTE: Emission of `.streamDidStart` occurs here (after visual + intent
    /// mutation) because `setPlaying` is the canonical surface for "underlying streaming
    /// became active." Engine helpers must call it only after audible start (or soft-resume
    /// rate kick). Do not re-introduce optimistic setPlaying in ``play()``.
    func setPlaying(
        audibleAttachedLanguage: String? = nil,
        enforceAttachingDestination: Bool = false
    ) async {
        if enforceAttachingDestination {
            let canProceed: Bool = {
                if currentPlaybackIntent.isStickyPauseOrLock { return false }
                if currentPlaybackIntent == .sleepTimer {
                    return currentVisualState == .playing || holdPrePlayVisualUntilPlayback
                }
                return currentPlaybackIntent == .shouldBePlaying
            }()
            guard Self.shouldPublishAuthoritativePlayingForAudibleItem(
                canProceedWithPlayback: canProceed,
                isStreamSwitchPrePlayHoldActive: isStreamSwitchPrePlayHoldActive,
                attachedItemLanguageCode: audibleAttachedLanguage,
                destinationLanguageCode: streamSwitchConnectingLanguageCode,
                attachGenerationSnapshot: nil,
                currentAttachGeneration: 0
            ) else {
                return
            }
        }
        // UI Test isolation (SSOT): perform the canonical visual + intent + event mutations
        // and persist the snapshot (when the privacy gate allows) so unit tests can assert
        // emission order on the DEBUG notification seam. Skip Live Activity and Now Playing
        // IPC — the expensive surfaces that previously caused multi-minute test stalls.
        if Self.isRunningInUITestMode {
            ensureVisualStateLoaded()
            clearStreamSwitchPrePlayHold()
            clearPlaybackStartPipeline()
            applyVisualState(.playing)

            if playbackIntent != .sleepTimer {
                updatePlaybackIntent(to: .shouldBePlaying)
            }

            emit(.streamDidStart)

            await saveCurrentState()
            #if LUTHERAN_MAIN_APP
            await reconcileBackgroundPlaybackWidgetLivenessRefresh()
            #endif
            return
        }

        ensureVisualStateLoaded()
        clearStreamSwitchPrePlayHold()
        clearPlaybackStartPipeline()
        applyVisualState(.playing)
        
        if playbackIntent != .sleepTimer {
            updatePlaybackIntent(to: .shouldBePlaying)
        }
        
        // Emission after the core state mutation (visual + intent). This is the
        // authoritative site for "underlying streaming state became active".
        // Additive only: all prior save/NowPlaying/LA logic continues exactly.
        emit(.streamDidStart)
        
        await saveCurrentState()
        #if LUTHERAN_MAIN_APP
        await refreshAllMediaSurfaces(liveActivity: .startOrUpdate)
        // Stream-switch optimistic Connecting + concurrent LA samplers can leave
        // lastPushedContent / ActivityKit on `.prePlay` after this method has already
        // cleared the hold. Soft language ensure often exhausts during the attach storm and
        // enters quiet for the destination — status-driven language pushes then defer for
        // the rest of a lock stretch. Settled language acceptance re-arms a **full** soft
        // language-ensure budget after hold clear (quiet cleared once per destination while
        // ineligible; bounded delayed soft ensure continues if owned language still lags).
        // Soft-resume / post-attach audible can leave owned visual on `.prePlay` while the
        // actor is already `.playing`. Settled playing acceptance is the peer: one dual-axis
        // push with playing-quiet bypass once per play cycle while ineligible (consume-once
        // stops soft-resume thrash). Soft playing ensure remains a secondary soft budget when
        // quiet is not engaged; hold/connect still block inventing `.playing`. No end+request.
        // Dual-axis settle first when owned visual is still Connecting (``.prePlay``) after
        // stream attach — co-pushes destination language + playing so sequential single-axis
        // short budgets cannot re-quiet without a dual payload. Soft-resume from ``.userPaused``
        // still uses single-axis settled playing. Never invents `.playing` during hold/connect.
        await RadioLiveActivityManager.shared.pushSettledDualAxisAcceptanceContentIfNeeded()
        await RadioLiveActivityManager.shared.pushSettledLanguageAcceptanceContentIfNeeded()
        await RadioLiveActivityManager.shared.pushSettledPlayingAcceptanceContentIfNeeded()
        await RadioLiveActivityManager.shared.ensureAuthoritativePlayingContentIfNeeded()
        await reconcileBackgroundPlaybackWidgetLivenessRefresh()
        #endif
    }
    
    /// Safe restoration – ALWAYS respects .userPaused and blocks resurrection.
    /// Call this on:
    /// - App/scene foreground
    /// - AVAudioSession interruption .shouldResume
    /// - Widget timeline reload
    /// - Any other system resume signal
    ///
    /// Primary signal is `currentPlaybackIntent` (this process only). Prior-process
    /// termination liveness is never a blocker here — cold launch factory-resets play
    /// status; App Group sentinel remains widget passive chrome only.
    ///
    /// Does **not** start audio. Callers that resume the engine (e.g. interruption
    /// `.ended(.shouldResume)`) must re-check visual / intent after this returns.
    ///
    /// - SeeAlso: ``currentPlaybackIntent``, ``canProceedWithPlayback()``,
    ///   ``hasExplicitTerminationSentinel()`` (widget / mirror distrust only).
    func restoreVisualStateRespectingUserIntent() async {
        ensureVisualStateLoaded()
        
        // Sticky / this-process intent only. Foreground and interruption.ended must not
        // resurrect after user pause / security lock / privacy clear / sleep-timer pause.
        if currentPlaybackIntent.isStickyPauseOrLock
            || (currentPlaybackIntent == .sleepTimer && currentVisualState != .playing) {
            #if DEBUG
            print("[SharedPlayerManager] restoreVisualStateRespectingUserIntent BLOCKED by playbackIntent")
            #endif
            return
        }
        
        // If we already loaded something sticky from JSON, keep it; otherwise do the normal restore logic.
        if !hasLoadedVisualStateFromPersistence {
            let loaded = loadVisualState()
            if loaded.mustSuppressResurrection {
                currentVisualState = .userPaused
            } else {
                currentVisualState = loaded
            }
        }
        
        await saveCurrentState()
        
        if currentVisualState.mustSuppressResurrection {
            #if DEBUG
            print("[SharedPlayerManager] Resurrection suppressed — userPaused is sticky")
            #endif
        } else if currentVisualState.shouldAutoPlayOrResume {
            #if DEBUG
            print("[SharedPlayerManager] ▶ Allowed to resume playback")
            #endif
        }
    }
    
    // MARK: - Private Visual State Loading Guard
    
    /// Applies the factory-default visual load path once per process (or after explicit reset).
    ///
    /// **Memory-only policy:** Never restores visual state from UserDefaults. Cold launches always
    /// start at `.prePlay` (set by ``resetToFactoryDefaultsOnLaunch()`` / `init()`). During the
    /// active session, an in-memory snapshot may exist for widget refresh derivation; actor-owned
    /// `currentVisualState` remains authoritative for playback decisions.
    ///
    /// Actor ``currentVisualState`` is for playback / coordination, not Provider paint.
    /// Happy-path Providers use ``WidgetProviderSnapshotResolver/resolveFromSnapshot()``.
    /// Callers that need actor visual (main cold launch, Control App Group–nil) reset via
    /// ``refreshVisualStateFromPersistence()`` / ``syncVisualStateFromPersistence()``.
    ///
    /// - SeeAlso: ``refreshVisualStateFromPersistence()``,
    ///   ``WidgetProviderSnapshotResolver/resolveFromSnapshot()``.
    internal func ensureVisualStateLoaded() {
        // Upgrade hygiene: remove retired App Group visual/language keys if present.
        Self.clearPersistedVisualStateKeysFromDisk()

        guard !hasLoadedVisualStateFromPersistence else { return }

        let hadStickyUserPause = currentVisualState == .userPaused

        if let combined = Self.loadPersistedWidgetState() {
            // In-session only: memory snapshot present after first authoritative write this process.
            var loadedVisual = Self.sanitizedVisualStateForCrossProcessRestore(combined.visualState)
            if hadStickyUserPause && loadedVisual == .prePlay {
                loadedVisual = .userPaused
            }
            currentVisualState = loadedVisual
            if currentVisualState == .userPaused {
                updatePlaybackIntent(to: .userPaused)
            } else if currentVisualState == .securityLocked {
                updatePlaybackIntent(to: .securityLocked)
            }
        } else if hadStickyUserPause {
            currentVisualState = .userPaused
        } else {
            currentVisualState = .prePlay
        }

        hasLoadedVisualStateFromPersistence = true
        
        #if DEBUG
        if isRunningInWidget() {
            print("[SharedPlayerManager] [Widget] ensureVisualStateLoaded → currentVisualState = \(currentVisualState)")
        }
        #endif
    }
    
    // MARK: - Private Helpers for Playback Control
    
    /// Clears sticky pause/clear resurrection locks (.userPaused or .cleared) when an
    /// explicit user play action (widget, button, Siri, etc.) requests playback.
    /// Also handles sleepTimer special case. Called from play() and widget play paths.
    ///
    /// Same-stream soft-pause resume retains sticky visual until engine ``setPlaying()``
    /// (no intermediate Connecting stamp) so home chrome stays honest on gapless resume.
    /// Home-widget fresh attach uses ``retainHomeWidgetPauseHoldUntilAudible`` for the
    /// same skip, and only for the mailbox that set it.
    ///
    /// - SeeAlso: ``setUserIntentToPlay()``, ``canSoftResumeSameStreamForPlayChrome()``,
    ///   ``retainHomeWidgetPauseHoldUntilAudible``,
    ///   ``PlaybackPlayDecision/shouldApplyConnectingPrePlayChrome(visualState:isActivePlaybackIntent:canSoftResumeSameStream:)``.
    public func clearUserPausedLockIfNeeded() async {
        ensureVisualStateLoaded()

        // Keep .sleepTimer through stream-switch prePlay (yellow) and active playback.
        if currentPlaybackIntent == .sleepTimer {
            if currentVisualState == .playing || holdPrePlayVisualUntilPlayback {
                return
            }
        }

        guard currentVisualState == .userPaused
            || currentPlaybackIntent == .cleared
            || currentPlaybackIntent == .sleepTimer else { return }

        #if DEBUG
        print("[SharedPlayerManager] Cleared sticky lock for explicit play (visual=\(currentVisualState), intent=\(currentPlaybackIntent))")
        #endif

        let canSoftResume = await canSoftResumeSameStreamForPlayChrome()
        if currentVisualState == .userPaused || currentPlaybackIntent == .cleared || currentVisualState == .cleared {
            // Mailbox-scoped home-widget fresh-attach skip. After `play()` returns the
            // boolean is false. Other callers still project Connecting.
            if !retainHomeWidgetPauseHoldUntilAudible,
               PlaybackPlayDecision.shouldApplyConnectingPrePlayChrome(
                visualState: currentVisualState,
                isActivePlaybackIntent: true,
                canSoftResumeSameStream: canSoftResume
            ) {
                applyVisualState(.prePlay)
            }
        }

        updatePlaybackIntent(to: .shouldBePlaying)
    }

    /// Whether the engine holds a soft-paused secured item for the selected language
    /// (gapless same-stream resume candidate).
    ///
    /// Used for Connecting-chrome decisions and for the Live Activity optimistic play
    /// visual. Widget extension and UITest without an attached item always report `false`,
    /// so those surfaces stay on Connecting instead of a pause glyph.
    ///
    /// - Returns: ``DirectStreamingPlayer/PlaybackAttachState/canSoftResumeSameStream``.
    /// - SeeAlso: ``setUserIntentToPlay()``, ``clearUserPausedLockIfNeeded()``,
    ///   ``runPlayPostSecuritySurfacesPhase()``,
    ///   ``PlayerVisualState/optimisticLiveActivityVisualAfterPlayPlan(canSoftResumeSameStream:)``.
    func canSoftResumeSameStreamForPlayChrome() async -> Bool {
        #if LUTHERAN_MAIN_APP
        await MainActor.run {
            DirectStreamingPlayer.shared.currentPlaybackAttachState().canSoftResumeSameStream
        }
        #else
        false
        #endif
    }
    
    #if LUTHERAN_MAIN_APP
    /// Waits for an active tuning clip to finish (delegate-driven) before main stream attach.
    /// No-op when ViewController already awaited the same clip (e.g. stream switch after `playTuningSound`).
    internal func waitForTuningSoundIfActive() async {
        await TuningSoundCoordinator.shared.waitForActivePlaybackToFinishIfNeeded()
    }
    #endif
    
    internal func handleWidgetPlay() {
        ensureVisualStateLoadedForWidget()
        
        // Instant visual feedback: freshness-settled session / live chrome so play of a
        // settled stream does not restamp leftover session or a lagging Live Activity
        // language into the 15 s window.
        let optimisticLanguage = Self.languageForLiveActivityOrWidgetOptimistic()
        Self.writeInstantFeedback(language: optimisticLanguage)
        
        // Important: Optimistic SSOT update (same pattern we already use in stop)
        applyVisualState(.playing)
        
        updatePlaybackIntent(to: .shouldBePlaying)
        
        scheduleWidgetAction(action: "play")
        notifyMainApp(action: "play")
        
        // Imperative **extensionOptimistic** path: widget process has no PlayerEvent
        // stream; delayed refresh reloads timelines after optimistic snapshot write.
        Task {
            try? await Task.sleep(for: .seconds(0.5))
            
            await WidgetRefreshManager.shared.refreshIfNeeded(
                visualState: .playing,
                currentLanguage: optimisticLanguage,
                hasError: false,
                immediate: true,
                trigger: .extensionOptimistic
            )
            
            saveFireAndForget()
        }
    }
    
    internal func handleWidgetStop() {
        ensureVisualStateLoadedForWidget()
        
        // Instant visual feedback: freshness-settled session / live chrome so pause of a
        // settled stream does not restamp leftover session or a lagging Live Activity
        // language into the 15 s window.
        let optimisticLanguage = Self.languageForLiveActivityOrWidgetOptimistic()
        Self.writeInstantFeedback(language: optimisticLanguage)
        
        // Important: Set the paused state synchronously for widget path
        applyVisualState(.userPaused)
        
        updatePlaybackIntent(to: .userPaused)

        scheduleWidgetAction(action: "pause")
        notifyMainApp(action: "pause")
        
        // Imperative **extensionOptimistic** path (no PlayerEvent emission in extension).
        Task {
            try? await Task.sleep(for: .seconds(0.5))
            
            await WidgetRefreshManager.shared.refreshIfNeeded(
                visualState: currentVisualState,   // already .userPaused
                currentLanguage: optimisticLanguage,
                hasError: false,
                immediate: true,
                trigger: .extensionOptimistic
            )
        }
    }
    
    // This helper must be nonisolated because it's called from the nonisolated switchToStream
    nonisolated private func handleWidgetSwitch(to stream: DirectStreamingPlayer.Stream) {
        // Extension / cold-host only (``switchToStream`` returns here when
        // ``isRunningInWidget()``). Presentable in-process chips never enter this
        // helper — they use ``DirectStreamingPlayer/switchToStream`` + chrome sync.
        // Optimistic home-widget (and extension LA co-path) snapshot for stream switch.
        // Snapshot-derived only — retired App Group `isPlaying` is never consulted.
        //
        // Sticky pause and other non-playing chrome are preserved so a paused switch carries
        // `.userPaused` + destination language. Active play maps to Connecting (``.prePlay``)
        // via the shared pure rule so the first home timeline paint does not claim audible
        // playback on a stream that has not attached yet (main-app hold honesty).
        //
        // Also stamps privacy-gated ``homeWidgetLiveChrome`` (reason `"optimisticSwitch"`) so
        // extension cold wakes after main drain still see dest language + hold visual until
        // setPlaying. Session-first Provider resolve prefers this process’s optimistic RAM.
        //
        // - SeeAlso: ``WidgetIntentCoordinators/optimisticLiveActivityVisualForStreamSwitch(from:)``,
        //   ``WidgetIntentExecution/executeHomeWidgetStreamSwitch(languageCode:)``,
        //   ``signalWidgetSwitchAction(visualState:language:)``,
        //   ``WidgetProviderSnapshotResolver/resolveFromSnapshot()``,
        //   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§5.3, §9),
        //   docs/Widget-Presentation-Dataflow.md.
        let snapshotVisual = Self.loadPersistedVisualStateDirect()
        let visualForSwitch = WidgetIntentCoordinators.optimisticLiveActivityVisualForStreamSwitch(
            from: snapshotVisual
        )
        signalWidgetSwitchAction(visualState: visualForSwitch, language: stream.languageCode)

        #if DEBUG
        print("[SharedPlayerManager] Widget stream switch scheduled: \(stream.languageCode) visual=\(visualForSwitch)")
        #endif
    }
    
}

