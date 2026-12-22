//
//  DirectStreamingPlayer+PlaybackAttach.swift
//  Lutheran Radio
//
//  Created by Jari Lammi on 24.7.2026.
//
//  Playback attach domain (generation, soft-pause, silence-after-discard, prepareStreamChoice / attachAndPlay, startPlayback,
//  Icecast audible-kick policy). Live attach keeps ``automaticallyWaitsToMinimizeStalling`` and does not
//  `playImmediately` before ``isPlaybackLikelyToKeepUp``. Same-stream hard-resume
//  (``PlaybackAttachContext/resume``) forwards ``allowSameStreamWarmReuse`` into
//  ``urlWithOptimalServer``; stream switch and cold launch do not. Deferred KVO / head-start /
//  recreate kicks pass a bind-time ``playbackAttachGeneration`` into
//  ``shouldAllowAudiblePlaybackKick(startedAt:)`` (same token as ``shouldContinueInFlightAttach(startedAt:)``;
//  not ``isCurrentlyAttemptingPlayback``).
//
//  Explicit background Play (``userRequestedPlay()`` while the scene is not foreground)
//  may begin one finite `UIApplication` background task after the item is attached and
//  the first kick is still deferred. ``audiblePlaybackKickTiming`` still refuses `play()`
//  until `.readyToPlay`. The task ends when that existing kick calls `play()`, on discard,
//  on user pause, or in the system expiration handler. Expiration does not call `play()`
//  and does not publish `.playing`. Foreground cold launch does not begin the task.
//  UITestMode does not call `beginBackgroundTask`.
//
//  Same-generation callers of ``publishAuthoritativePlayingIfNeeded(attachGenerationSnapshot:)``
//  share one in-flight ``setPlaying``. A newer ``playbackAttachGeneration`` replaces that
//  claim. The older ticket’s release does not clear the replacement. A stale snapshot
//  does not take the claim.
//
//  Behavior-preserving domain split from DirectStreamingPlayer.swift.
//  DirectStreamingPlayer remains the public façade; this file owns one domain.
//
//  AGENT NOTE: Members used across files are `internal` (Swift `private` is
//  file-scoped). Prefer this domain file over re-implementing attach / recovery
//  / catalog logic in call sites.
//
//  - SeeAlso: DirectStreamingPlayer.swift, PlaybackAttachState, SharedPlayerManager.play(),
//    DirectStreamingPlayer+SecuredPlayerItem.swift, DirectStreamingPlayer+PlayerItemRecovery.swift,
//    DirectStreamingPlayer+ServerSelection.swift, CODING_AGENT.md (Single Source of Truth Principles).
//

import Foundation
import Core
import UIKit
import WidgetSurface
@unsafe @preconcurrency import AVFoundation

/// Identifier holder for one finite explicit-background-Play assertion.
///
/// The expiration handler and ``endExplicitBackgroundPlayHold()`` both clear
/// ``identifier`` on the main actor before `endBackgroundTask`, so the task ends once.
/// The handler does not call `play()`.
///
/// - SeeAlso: ``DirectStreamingPlayer/explicitBackgroundPlayHoldDecision(signal:context:)``.
// SAFETY: `identifier` is written only on the main actor (begin, end, and the
// expiration hop). The expiration closure must capture the token, so the type is
// Sendable. A lock would not match that single main-actor mutation rule.
final class ExplicitBackgroundPlayHoldToken: @unchecked Sendable {
    /// `UIBackgroundTaskIdentifier` for the assertion. `.invalid` after it is ended.
    var identifier: UIBackgroundTaskIdentifier = .invalid
}

extension DirectStreamingPlayer {
    // MARK: - PlaybackAttachController domain
    //
    // Preferred end-state name for this domain (generation, soft-pause, silence-after-discard,
    // prepareStreamChoice / attachAndPlay / startPlayback). Behavior stays on the façade type
    // so public API (`PlaybackAttachState`, `attachAndPlay`, test seams) is unchanged; this
    // file is the single owner for attach-control methods.

    // MARK: - Playback attach state (soft-pause / generation / language binding)

    /// Read-only snapshot of soft-pause, attach generation, and attached-vs-selected language.
    ///
    /// SharedPlayerManager and media-surface observers **read** this surface; they must not
    /// reimplement soft-pause / generation rules. Mutation stays inside DirectStreamingPlayer
    /// stop / attach / resume paths.
    ///
    /// | Field | Meaning |
    /// |-------|---------|
    /// | `generation` | Monotonic attach generation; advanced on every stop |
    /// | `isInFlight` | Attach/start path suspended across `await` |
    /// | `isSoftPaused` | Secured item retained at rate 0 (same-stream resume eligible) |
    /// | `attachedItemLanguageCode` | Language bound to the current/soft-paused item |
    /// | `selectedStreamLanguageCode` | Current model selection |
    /// | `requiresStreamReattach` | Attached language ≠ selected → full attach required |
    ///
    /// - SeeAlso: ``currentPlaybackAttachState()``, ``softPauseResumeRequiresStreamReattach()``,
    ///   ``resumeFromSoftPauseIfAvailable()``, ``PlaybackPlayDecision``, SharedPlayerManager.play().
    struct PlaybackAttachState: Sendable, Equatable {
        let generation: UInt64
        let isInFlight: Bool
        let isSoftPaused: Bool
        let attachedItemLanguageCode: String?
        let selectedStreamLanguageCode: String

        /// True when a soft-paused or attached item targets a different language than the model.
        var requiresStreamReattach: Bool {
            guard let attached = attachedItemLanguageCode else { return false }
            return attached != selectedStreamLanguageCode
        }

        /// Soft-pause holds an item whose language matches selection (gapless resume candidate).
        var canSoftResumeSameStream: Bool {
            isSoftPaused && !requiresStreamReattach && attachedItemLanguageCode != nil
        }
    }

    /// Captures the current attach / soft-pause surface for observers (MainActor).
    ///
    /// - Returns: Immutable ``PlaybackAttachState`` snapshot.
    /// - SeeAlso: ``softPauseResumeRequiresStreamReattach()``, SharedPlayerManager.play().
    @MainActor
    func currentPlaybackAttachState() -> PlaybackAttachState {
        PlaybackAttachState(
            generation: playbackAttachGeneration,
            isInFlight: isCurrentlyAttemptingPlayback,
            isSoftPaused: isSoftPaused,
            attachedItemLanguageCode: attachedItemLanguageCode,
            selectedStreamLanguageCode: selectedStream.languageCode
        )
    }

    // MARK: - Stream choice + attach (canonical)

    /// Prepares a stream choice without starting audible attach.
    ///
    /// Canonical engine entry for model-only seed and orchestrated language-switch prep.
    /// Prefer this over the legacy wrappers when writing new call sites.
    ///
    /// - Parameters:
    ///   - stream: Target stream model (language / URL template).
    ///   - preparation: ``StreamChoicePreparation/modelOnly`` or ``StreamChoicePreparation/switchPrep``.
    /// - SeeAlso: ``StreamChoicePreparation``, ``attachAndPlay(to:context:)``,
    ///   ``switchToStream(_:)``, ``setSelectedStreamModelOnly(to:)``,
    ///   SharedPlayerManager.play(), RadioPlayerCoordinator stream-switch paths.
    ///
    /// AGENT NOTE: This is the only place model-only update and switch-prep (silent stop +
    /// counter reset) are allowed. Callers must not reimplement setModel + stop + counterReset.
    @MainActor
    func prepareStreamChoice(_ stream: Stream, preparation: StreamChoicePreparation) async {
        switch preparation {
        case .modelOnly:
            // Under test we still allow the pure model update (no network, no AV work).
            lastEmittedStatus = nil
            lastObservedTimeControl = nil
            lastObservedItemStatus = nil
            selectedStream = stream
            // Kick EU/US RTT pings during the tuning clip so first attach is not serialized
            // behind the ping pair. ``urlWithOptimalServer`` does not wait; attach uses
            // default/last-good. Isolation: never start pings under UITestMode.
            if !isTesting {
                beginBackgroundServerSelectionIfNeeded()
            }
            #if DEBUG
            print("[DirectStreamingPlayer] prepareStreamChoice(.modelOnly) for \(stream.language)")
            #endif

        case .switchPrep:
            let previousLanguage = selectedStream.languageCode
            let newLanguage = stream.languageCode
            let isLanguageChange = previousLanguage != newLanguage

            await prepareStreamChoice(stream, preparation: .modelOnly)
            resetTransientErrors()

            if isLanguageChange {
                #if DEBUG
                print("[DirectStreamingPlayer] prepareStreamChoice(.switchPrep) — silent .streamSwitch stop (\(previousLanguage) → \(newLanguage))")
                #endif
                await withCheckedContinuation { continuation in
                    stop(
                        reason: .streamSwitch,
                        completion: { continuation.resume() },
                        silent: true
                    )
                }
            }

            resetInitialPlaybackCountersForNewStream()

            #if DEBUG
            print("[DirectStreamingPlayer] prepareStreamChoice(.switchPrep) complete for \(newLanguage)")
            #endif
        }
    }

    /// Full atomic "prepare secured item + start playing" — primary attach entry for ``SharedPlayerManager/play()``.
    ///
    /// Prepares `stream` and starts attach under the same in-flight generation as recovery ``play()``.
    /// User pause while this method is suspended advances ``playbackAttachGeneration``; post-await
    /// re-checks discard the attach so sticky `.userPaused` cannot race a late first-play kick.
    ///
    /// - Parameters:
    ///   - stream: Target stream model (language / URL template).
    ///   - context: Cold launch, stream switch, or same-stream resume attach semantics.
    ///     ``PlaybackAttachContext/resume`` allows warm cluster reuse in
    ///     ``urlWithOptimalServer(for:allowSameStreamWarmReuse:)``; stream switch and cold launch
    ///     start pings in the background and attach on default/last-good without waiting.
    ///     User pause remains Icecast hard-tear (``isSoftPaused`` stays false).
    /// - SeeAlso: ``prepareStreamChoice(_:preparation:)``, ``startPlayback(context:attachGeneration:)``,
    ///   ``shouldContinueInFlightAttach(startedAt:)``, ``PlaybackAttachState``,
    ///   ``urlWithOptimalServer(for:allowSameStreamWarmReuse:)``,
    ///   ``SharedPlayerManager/play()``.
    ///
    /// - Note: MainActor-isolated with ``play()`` so attach generation begin/end and silence
    ///   enforcement are same-isolation (no redundant `await` on synchronous MainActor helpers).
    @MainActor
    func attachAndPlay(to stream: Stream, context: PlaybackAttachContext = .coldLaunch) async {
        // UI Test isolation: never attach real items or start playback from the engine.
        // SharedPlayerManager.play() already short-circuits before reaching here for
        // explicit test taps; this guard protects any direct callers or future paths.
        guard !isTesting else {
            #if DEBUG
            print("[DirectStreamingPlayer] attachAndPlay — isTesting, no-op (no network, no AVPlayer work)")
            #endif
            return
        }

        guard hasEligibleProductionCluster() else {
            await finishBecauseEveryProductionClusterRejectedEmbeddedSecurityModel()
            return
        }

        // Cover the primary attach path (not only recovery `play()`) so stop during
        // connect/first-play can invalidate generation and soft-silence consistently.
        let attachGeneration = beginInFlightPlaybackAttach()
        await prepareSecuredPlayerItem(
            for: stream,
            allowSameStreamWarmReuse: context.allowsSameStreamWarmClusterReuse
        )

        guard await shouldContinueInFlightAttach(startedAt: attachGeneration) else {
            enforceSilenceAfterDiscardedAttach()
            endInFlightPlaybackAttach()
            return
        }

        await startPlayback(context: context, attachGeneration: attachGeneration)
        endInFlightPlaybackAttach()
    }

    /// Legacy name for ``prepareStreamChoice(_:preparation:)`` with ``StreamChoicePreparation/switchPrep``.
    ///
    /// - SeeAlso: ``prepareStreamChoice(_:preparation:)``, RadioPlayerCoordinator stream-switch paths.
    @MainActor
    func switchToStream(_ stream: Stream) async {
        #if DEBUG
        print("[DirectStreamingPlayer] switchToStream → prepareStreamChoice(.switchPrep)")
        #endif
        await prepareStreamChoice(stream, preparation: .switchPrep)
    }

    /// Legacy name for ``prepareStreamChoice(_:preparation:)`` with ``StreamChoicePreparation/modelOnly``.
    /// Used on cold launch before tuning so the secured item is created once in ``attachAndPlay``.
    func setSelectedStreamModelOnly(to stream: Stream) async {
        #if DEBUG
        print("[DirectStreamingPlayer] setSelectedStreamModelOnly → prepareStreamChoice(.modelOnly)")
        #endif
        await prepareStreamChoice(stream, preparation: .modelOnly)
    }

    /// Model update + optional clean stop + secured `AVPlayerItem` prepare (no audible kick).
    ///
    /// - Parameters:
    ///   - stream: Target stream model (language / URL template).
    ///   - allowSameStreamWarmReuse: Forwarded to ``urlWithOptimalServer(for:allowSameStreamWarmReuse:)``.
    ///     `true` only for ``PlaybackAttachContext/resume`` (same-stream hard-resume after user
    ///     pause). Stream switch and ``attachAndPlay`` (non-resume) keep the default `false` so
    ///     language change still starts a background ping when the 10 s throttle has expired
    ///     — attach itself does not wait. Does not set ``isSoftPaused``.
    /// - SeeAlso: ``urlWithOptimalServer(for:allowSameStreamWarmReuse:)``,
    ///   ``DirectStreamingPlayer/shouldReuseCachedServerSelection(lastSelectionAge:allowSameStreamWarmReuse:)``
    @MainActor
    func prepareSecuredPlayerItem(for stream: Stream, allowSameStreamWarmReuse: Bool = false) async {
        // UI Test isolation: prevent even model-only prepares from triggering
        // urlWithOptimalServer (which may start a background ping) or AVURLAsset/resourceLoader work.
        guard !isTesting else {
            selectedStream = stream
            #if DEBUG
            print("[DirectStreamingPlayer] prepareSecuredPlayerItem — isTesting, model updated but no network/asset work")
            #endif
            return
        }

        guard hasEligibleProductionCluster() else {
            await finishBecauseEveryProductionClusterRejectedEmbeddedSecurityModel()
            return
        }

        let modelLanguage = selectedStream.languageCode
        let attachedLanguage = attachedItemLanguageCode
        let newLanguage = stream.languageCode
        let attachedMismatch = attachedLanguage.map { $0 != newLanguage } ?? false
        let modelChanged = modelLanguage != newLanguage
        let needsCleanStop = attachedMismatch || modelChanged

        #if DEBUG
        let fromLanguage = attachedLanguage ?? modelLanguage
        print("ATOMIC STREAM SWITCH: \(fromLanguage) → \(newLanguage)")
        #endif

        if needsCleanStop {
            #if DEBUG
            if attachedMismatch {
                print("[DirectStreamingPlayer] Attached item language mismatch — performing clean stop")
            } else {
                print("[DirectStreamingPlayer] Real stream switch detected – performing clean stop")
            }
            #endif

            isSwitchingStream = true
            defer { isSwitchingStream = false }

            isSoftPaused = false

            if playerItem != nil || attachedLanguage != nil {
                stop(reason: .streamSwitch, silent: true)
            }
        } else {
            #if DEBUG
            print("[DirectStreamingPlayer] Same stream or initial playback (\(newLanguage)) – skipping stop()")
            #endif
        }

        lastEmittedStatus = nil
        lastObservedTimeControl = nil
        lastObservedItemStatus = nil

        selectedStream = stream

        let url = await urlWithOptimalServer(
            for: stream,
            allowSameStreamWarmReuse: allowSameStreamWarmReuse
        )
        await preparePlayerItem(for: url)

        #if DEBUG
        print("[DirectStreamingPlayer] Stream model updated and secured AVPlayerItem prepared for \(stream.language)")
        #endif
    }

    /// Cancels any pending startup safety-net recreate (e.g. before sleep-timer scheduling).
    func cancelPendingStartupRecovery() {
        Task { @MainActor [weak self] in
            self?.cancelStartupSafetyNet()
        }
    }

    /// True when a soft-paused or attached item targets a different language than `selectedStream`.
    ///
    /// Delegates to ``currentPlaybackAttachState()`` so SPM does not reimplement language binding.
    @MainActor
    func softPauseResumeRequiresStreamReattach() -> Bool {
        currentPlaybackAttachState().requiresStreamReattach
    }

    @MainActor
    func bindAttachedItemToSelectedStream() {
        attachedItemLanguageCode = selectedStream.languageCode
    }

    @MainActor
    func clearAttachedItemBinding() {
        attachedItemLanguageCode = nil
    }

    /// Resumes a same-stream pause without recreating the secured `AVPlayerItem`.
    @MainActor
    func resumeFromSoftPauseIfAvailable() async -> Bool {
        // UI Test isolation: never resume real audio from soft-pause under test.
        guard !isTesting else { return false }

        guard isSoftPaused, playerItem != nil, player?.currentItem != nil else { return false }
        guard !softPauseResumeRequiresStreamReattach() else {
            isSoftPaused = false
            #if DEBUG
            print("[DirectStreamingPlayer] Soft-pause resume declined — attached item language (\(attachedItemLanguageCode ?? "nil")) != selected stream (\(selectedStream.languageCode))")
            #endif
            return false
        }
        guard await SharedPlayerManager.shared.canProceedWithPlayback() else { return false }

        isSoftPaused = false
        cancelStartupSafetyNet()
        // Retained item stays on the host that already secured it. Do not leave the cluster.
        currentAttachInheritedClusterWithoutFirstByte = false

        guard let player else { return false }
        // Same-stream soft-resume: the secured item is already buffered. Immediate kick is
        // intentional — do not wait for a cold live ``isPlaybackLikelyToKeepUp`` window.
        // Reused players keep `AVPlayer.volume`. Full gain before the kick so a prior
        // sleep-timer fade cannot resume quietly. System volume is untouched.
        restoreUnityPlaybackGain()
        player.play()
        player.rate = 1.0
        player.playImmediately(atRate: 1.0)
        safeOnStatusChange(isPlaying: true, reasonKey: "status_playing")
        hasStartedPlaying = true
        // Authoritative chrome only after the rate kick — never from SharedPlayerManager.play()
        // before soft-resume returns (Connecting must not claim rate 1 / pause glyph while silent).
        await publishAuthoritativePlayingIfNeeded()

        #if DEBUG
        print("[DirectStreamingPlayer] Resumed from soft pause — skipped item recreation")
        #endif
        return true
    }

    #if DEBUG
    func debugAttachContextLabel(_ context: PlaybackAttachContext) -> String {
        switch context {
        case .coldLaunch: return "cold launch"
        case .streamSwitch: return "stream switch"
        case .resume: return "resume"
        case .freshAttachAfterHardTeardown: return "fresh attach after hard teardown"
        @unknown default: return "attach"
        }
    }
    #endif

    func ensurePlayerExists() {
        if self.player == nil {
            #if DEBUG
            print("[DirectStreamingPlayer] Creating new AVPlayer instance")
            #endif
            
            let newPlayer = AVPlayer()
            newPlayer.automaticallyWaitsToMinimizeStalling = true
            // A brand-new player must not inherit a sleep-timer fade. Unity is the
            // default; ``restoreUnityPlaybackGain()`` is what keeps a reused player honest.
            newPlayer.volume = 1
            self.player = newPlayer
        }
    }

    /// Private: Actually starts the player + handles session under a live attach generation.
    ///
    /// - Parameters:
    ///   - context: Cold launch, stream switch, or resume attach semantics.
    ///   - attachGeneration: Snapshot from ``beginInFlightPlaybackAttach()``; discarded after
    ///     user pause via ``invalidateInFlightPlaybackAttach()``.
    /// - SeeAlso: ``shouldContinueInFlightAttach(startedAt:)``, ``shouldAllowAudiblePlaybackKick(startedAt:)``,
    ///   ``audiblePlaybackKickTiming(itemIsReadyToPlay:isPlaybackLikelyToKeepUp:isSoftPauseSameStreamResume:)``,
    ///   ``applyLiveAttachAudibleKickIfReady(itemIsReadyToPlay:isPlaybackLikelyToKeepUp:startedAt:)``,
    ///   ``explicitBackgroundPlayHoldDecision(signal:context:)``.
    /// - Important: After the item is attached and the first kick is deferred, an explicit
    ///   background Play may begin a finite `UIApplication` task. That decision does not call
    ///   `play()`. The first `play()` remains the existing ready-to-play kick.
    func startPlayback(context: PlaybackAttachContext = .coldLaunch, attachGeneration: UInt64) async {
        // UI Test isolation (defense-in-depth).
        guard !isTesting else {
            #if DEBUG
            print("[DirectStreamingPlayer] startPlayback — isTesting, early return (no audio session activation, no player.play)")
            #endif
            return
        }

        // ──────────────────────────────────────────────────────────────
        // Generation + intent: user pause during prepareSecuredPlayerItem / prior await must discard attach.
        // Sticky .userPaused / .securityLocked / .cleared (privacy clear) behavior preserved exactly.
        guard await shouldContinueInFlightAttach(startedAt: attachGeneration) else {
            #if DEBUG
            print("[DirectStreamingPlayer] startPlayback: discarded — generation or playbackIntent")
            #endif
            await enforceSilenceAfterDiscardedAttach()
            return
        }
        // ──────────────────────────────────────────────────────────────

        // Fresh playback attempt — clear dedup state so the first status we emit
        // (e.g. "status_connecting" or "status_playing") is never incorrectly suppressed.
        lastEmittedStatus = nil
        lastObservedTimeControl = nil
        lastObservedItemStatus = nil

        // Pre-compute the optimal URL (ensures server, bakes the host into the URL value).
        // We do this here (outside MainActor.run) so the run closure stays synchronous,
        // matching every other MainActor.run site in the file and avoiding overload resolution
        // issues under the widget extension's compilation context.
        let streamURL = await urlWithOptimalServer(
            for: selectedStream,
            allowSameStreamWarmReuse: context.allowsSameStreamWarmClusterReuse
        )
        // Capture before the MainActor item bind. A prior stamp means this URL is an
        // earlier mount’s cluster (throttle, warm window, or last-good while a ping
        // runs). Fresh attach may leave it only after first-byte grace, and only if
        // this mount never produced a first byte. Do not wait for the ping pair here.
        let inheritedCluster = Self.attachInheritedClusterFromEarlierMount(
            context: context,
            hadPriorServerSelection: lastServerSelectionTime != nil
        )
        guard await shouldContinueInFlightAttach(startedAt: attachGeneration) else {
            await enforceSilenceAfterDiscardedAttach()
            return
        }

        // Configure session using the reusable async helper (SSOT) before AVPlayer work.
        // (Eliminates prior direct top-level synchronous setActive calls from hot paths.)
        _ = await configureAudioSessionAsync()
        guard await shouldContinueInFlightAttach(startedAt: attachGeneration) else {
            await enforceSilenceAfterDiscardedAttach()
            return
        }

        await MainActor.run {
            self.currentAttachInheritedClusterWithoutFirstByte = inheritedCluster
            ensurePlayerExists()
            
            guard let player = self.player else {
                #if DEBUG
                print("[DirectStreamingPlayer] No AVPlayer instance available")
                #endif
                return
            }
            
            // Item should already exist from prepareSecuredPlayerItem. Attach only as fallback.
            if player.currentItem == nil {
                #if DEBUG
                print("[DirectStreamingPlayer] \(debugAttachContextLabel(context)): no currentItem after AVPlayer init → attaching fresh item")
                #endif
                
                let newItem = self.makeSecuredPlayerItem(for: streamURL)
                player.replaceCurrentItem(with: newItem)
                self.playerItem = newItem
                self.bindAttachedItemToSelectedStream()
                self.clearPlaybackTeardownGuard()
                self.setupPlaybackObservers()
                self.addObservers()
                
                #if DEBUG
                print("[DirectStreamingPlayer] attached fresh AVPlayerItem (\(debugAttachContextLabel(context)))")
                #endif
            } else {
                #if DEBUG
                print("[DirectStreamingPlayer] reusing secured AVPlayerItem from prepareSecuredPlayerItem")
                #endif
                // preparePlayerItem already ran setupPlaybackObservers; only attach item-level observers.
                self.addObservers()
            }
            
            // Icecast MP3: keep stall-wait on so `play()` can fill a live buffer. Never force
            // `automaticallyWaitsToMinimizeStalling = false` here — that plus `playImmediately`
            // at `.readyToPlay` starts mid-frame. ``preferredLiveForwardBufferDuration`` is a
            // buffer preference, not a kick delay.
            player.automaticallyWaitsToMinimizeStalling = true
            // Defer the first chrome-publishing kick until a healthy live buffer
            // (`.readyToPlay` and `isPlaybackLikelyToKeepUp`). Do not call play() here —
            // AVPlayer loads the attached item; addObservers applies ``audiblePlaybackKickTiming``.
            // That kick re-checks shouldAllowAudiblePlaybackKick(startedAt:) so user pause during connect wins.
            self.isDeferringFirstPlayKick = true
            self.hasReceivedLiveStreamMetadata = false
            self.cancelEarlyICYDropRecreate()
            // Loading grace clock for early-window stall patience (stream-switch + cold launch).
            self.currentAttachBeganAt = Date()
            self.safeOnStatusChange(isPlaying: false, reasonKey: "status_connecting")
            
            #if DEBUG
            print("[DirectStreamingPlayer] startPlayback: awaiting likelyToKeepUp before first play kick (item.status: \(player.currentItem?.status.rawValue ?? -1))")
            #endif
        }

        // Explicit background Play: keep this process scheduled until the existing kick.
        // Unknown items stay on `.waitForReadyToPlay` — this does not call play().
        let intentAllowsAudio = await shouldContinueInFlightAttach(startedAt: attachGeneration)
        await MainActor.run {
            self.syncExplicitBackgroundPlayHold(
                signal: .deferredFirstKick,
                itemAttached: self.player?.currentItem != nil,
                playbackIntentAllowsAudio: intentAllowsAudio
            )
        }
        
        // Optional ICY head-start retry — cold launch, stream switch, and fresh attach
        // after hard teardown. Same-stream ``.resume`` (retained secured item path) skips it.
        if context.schedulesFirstAttachRecovery {
            try? await Task.sleep(for: .milliseconds(400))
            
            let headStartGeneration = attachGeneration
            Task { @MainActor in
                guard let player = self.player else { return }
                
                // Generation must still match (stop during the 400 ms sleep invalidates attach).
                guard await self.shouldContinueInFlightAttach(startedAt: headStartGeneration) else {
                    #if DEBUG
                    print("[DirectStreamingPlayer] post-head-start: discarded — generation or playbackIntent")
                    #endif
                    self.enforceSilenceAfterDiscardedAttach()
                    return
                }

                let alreadyPlaying = self.hasStartedPlaying || player.rate > 0.1
                guard !alreadyPlaying else {
                    #if DEBUG
                    print("[DirectStreamingPlayer] post-head-start: skipped — playback already active (hasStartedPlaying=\(self.hasStartedPlaying), rate=\(player.rate))")
                    #endif
                    return
                }

                await self.applyLiveAttachAudibleKickIfReady(
                    itemIsReadyToPlay: player.currentItem?.status == .readyToPlay,
                    isPlaybackLikelyToKeepUp: player.currentItem?.isPlaybackLikelyToKeepUp ?? false,
                    startedAt: headStartGeneration
                )
                #if DEBUG
                print("[DirectStreamingPlayer] post-head-start kick policy applied (item.status: \(player.currentItem?.status.rawValue ?? -1), likelyToKeepUp: \(player.currentItem?.isPlaybackLikelyToKeepUp ?? false), hasStartedPlaying=\(self.hasStartedPlaying))")
                #endif
            }
        }
        
        // Only the single lightweight safety net (below) remains as true last resort
        // (first-byte grace for unknown items — not a 5 s recreate).
        
        // Startup safety net: cold launch, stream switch, and fresh attach after hard
        // teardown. ``.resume`` and soft-pause resume must not schedule a stale recreate.
        if context.schedulesFirstAttachRecovery && initialPlaybackRetryCount == 0 {
            Task { @MainActor in
                #if DEBUG
                print("[DirectStreamingPlayer] scheduling startup safety net (single last resort)")
                #endif
                self.scheduleStartupSafetyNet()
            }
        }
        
        // Do not publish `.playing` here. Item is still loading (`isDeferringFirstPlayKick`);
        // status is `status_connecting`. Authoritative chrome is published from the
        // likely-to-keep-up first-play kick (or soft-resume) via ``publishAuthoritativePlayingIfNeeded()``.
        #if DEBUG
        print("[DirectStreamingPlayer] startPlayback: deferred setPlaying until likelyToKeepUp audible kick")
        #endif
    }

    // MARK: - In-flight attach generation (user pause completeness)

    /// Marks the start of an attach attempt and returns the generation to re-check after each `await`.
    ///
    /// - Returns: The current ``playbackAttachGeneration`` snapshot for this attempt.
    /// - Postcondition: ``isCurrentlyAttemptingPlayback`` is `true` until ``endInFlightPlaybackAttach()``.
    /// - SeeAlso: ``shouldContinueInFlightAttach(startedAt:)``, ``invalidateInFlightPlaybackAttach()``.
    @MainActor
    func beginInFlightPlaybackAttach() -> UInt64 {
        isCurrentlyAttemptingPlayback = true
        // Same generation keeps answers already recorded. A stop advanced the
        // generation first, so this opens a fresh one-region budget.
        adoptStationCapacityGeneration(playbackAttachGeneration, acceptingResponses: true)
        return playbackAttachGeneration
    }

    /// Clears the in-flight attach flag. Call from `defer` at the end of ``play()`` / ``attachAndPlay(to:context:)``.
    @MainActor
    func endInFlightPlaybackAttach() {
        isCurrentlyAttemptingPlayback = false
    }

    /// Advances ``playbackAttachGeneration`` so any in-flight attach discards after its next re-check.
    ///
    /// Called from every ``stop(reason:completion:silent:)`` entry — including soft pause — so sticky
    /// `.userPaused` cannot race a late `play()` / `playImmediately` after security validation or
    /// item attach. Safe from any thread (hops to MainActor when needed).
    ///
    /// - SeeAlso: ``shouldContinueInFlightAttach(startedAt:)``, ``enforceSilenceAfterDiscardedAttach()``.
    func invalidateInFlightPlaybackAttach() {
        let bump: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.playbackAttachGeneration &+= 1
            self.adoptStationCapacityGeneration(self.playbackAttachGeneration, acceptingResponses: false)
            self.syncExplicitBackgroundPlayHold(
                signal: .attachDiscarded,
                itemAttached: self.player?.currentItem != nil,
                playbackIntentAllowsAudio: false
            )
            #if DEBUG
            print("[DirectStreamingPlayer] playbackAttachGeneration advanced → \(self.playbackAttachGeneration) (in-flight attach invalidated)")
            #endif
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(bump)
        } else {
            DispatchQueue.main.sync { MainActor.assumeIsolated(bump) }
        }
    }

    /// Returns whether an attach attempt started at `generation` may still proceed to audible output.
    ///
    /// - Parameters:
    ///   - generation: Snapshot from ``beginInFlightPlaybackAttach()`` (or an equivalent capture).
    /// - Returns: `true` only when the generation is still current **and**
    ///   ``SharedPlayerManager/canProceedWithPlayback()`` allows audio (not sticky pause/lock).
    /// - Important: Call after every significant `await` on the start path (security validation,
    ///   server selection, audio-session activation, stream model mutation). Fail closed: pause
    ///   chrome + silent engine is correct; "paused chrome + audible stream" is not.
    /// - SeeAlso: ``canProceedWithPlayback()``, ``invalidateInFlightPlaybackAttach()``,
    ///   ``shouldAllowAudiblePlaybackKick(startedAt:)``.
    @MainActor
    func shouldContinueInFlightAttach(startedAt generation: UInt64) async -> Bool {
        guard generation == playbackAttachGeneration else {
            #if DEBUG
            print("[DirectStreamingPlayer] in-flight attach discarded — generation advanced (stop/user pause raced attach)")
            #endif
            return false
        }
        guard await SharedPlayerManager.shared.canProceedWithPlayback() else {
            #if DEBUG
            print("[DirectStreamingPlayer] in-flight attach discarded — playbackIntent blocks (sticky pause/lock)")
            #endif
            return false
        }
        return true
    }

    /// Soft-silences the engine after an attach attempt is discarded mid-flight.
    ///
    /// Keeps a secured item when present (``isSoftPaused``) so same-stream resume remains available,
    /// clears deferred first-play kick and startup recovery, and never starts audio.
    ///
    /// - Postcondition: `player.rate == 0`, deferred kick cleared, soft-pause flag set when an item exists.
    /// - SeeAlso: ``performActualStop(reason:completion:silent:)``, soft-pause resume path.
    @MainActor
    func enforceSilenceAfterDiscardedAttach() {
        cancelStartupSafetyNet()
        cancelEarlyICYDropRecreate()
        isDeferringFirstPlayKick = false
        hasStartedPlaying = false
        player?.pause()
        player?.rate = 0.0
        if playerItem != nil {
            isSoftPaused = true
        }
        lastEmittedStatus = nil
        lastObservedTimeControl = nil
        lastObservedItemStatus = nil
        safeOnStatusChange(isPlaying: false, reasonKey: "status_stopped")
        syncExplicitBackgroundPlayHold(
            signal: .attachDiscarded,
            itemAttached: player?.currentItem != nil,
            playbackIntentAllowsAudio: false
        )
        #if DEBUG
        print("[DirectStreamingPlayer] enforceSilenceAfterDiscardedAttach — rate 0, soft-paused=\(isSoftPaused)")
        #endif
    }

    /// Icecast first-play / stream-switch kick timing (pure; tests stay off `AVPlayer`).
    ///
    /// `AVPlayerItem.status == .readyToPlay` is not a healthy live MP3 buffer. `playImmediately`
    /// at that moment starts mid-frame. Soft-pause same-stream resume may kick immediately
    /// because the item is already buffered.
    ///
    /// - SeeAlso: ``audiblePlaybackKickTiming(itemIsReadyToPlay:isPlaybackLikelyToKeepUp:isSoftPauseSameStreamResume:)``,
    ///   ``shouldAllowAudiblePlaybackKick(startedAt:)``, ``startPlayback(context:attachGeneration:)``,
    ///   ``makeSecuredPlayerItem(for:)``.
    enum AudiblePlaybackKickTiming: Equatable, Sendable {
        /// Item is not `.readyToPlay` — do not call `play()` or `playImmediately`.
        case waitForReadyToPlay
        /// Icecast `.readyToPlay` is not a healthy live buffer. Stall-wait until keep-up.
        case waitForLikelyToKeepUp
        /// Kick now. `usePlayImmediately` is only for already-buffered same-stream soft-resume.
        case kickNow(usePlayImmediately: Bool)
    }

    /// Pure policy for the first audible Icecast kick.
    ///
    /// - Parameters:
    ///   - itemIsReadyToPlay: `AVPlayerItem.status == .readyToPlay`.
    ///   - isPlaybackLikelyToKeepUp: `AVPlayerItem.isPlaybackLikelyToKeepUp`.
    ///   - isSoftPauseSameStreamResume: Same-stream resume of a retained buffered item.
    /// - Returns: Wait vs kick, and whether `playImmediately` is allowed.
    /// - Important: Live attach (cold launch / stream switch / recreate) must not
    ///   `playImmediately` before `isPlaybackLikelyToKeepUp`. Do not treat
    ///   ``preferredLiveForwardBufferDuration`` as a kick delay.
    /// - SeeAlso: ``shouldAllowAudiblePlaybackKick(startedAt:)``,
    ///   ``applyLiveAttachAudibleKickIfReady(itemIsReadyToPlay:isPlaybackLikelyToKeepUp:startedAt:)``,
    ///   ``resumeFromSoftPauseIfAvailable()``, ``makeSecuredPlayerItem(for:)``,
    ///   CODING_AGENT.md.
    static func audiblePlaybackKickTiming(
        itemIsReadyToPlay: Bool,
        isPlaybackLikelyToKeepUp: Bool,
        isSoftPauseSameStreamResume: Bool
    ) -> AudiblePlaybackKickTiming {
        if isSoftPauseSameStreamResume {
            return .kickNow(usePlayImmediately: true)
        }
        guard itemIsReadyToPlay else {
            return .waitForReadyToPlay
        }
        guard isPlaybackLikelyToKeepUp else {
            return .waitForLikelyToKeepUp
        }
        return .kickNow(usePlayImmediately: false)
    }

    /// Why the explicit-background-Play hold is being considered.
    ///
    /// End signals always end the task. ``deferredFirstKick`` is the only signal that can begin it.
    ///
    /// - SeeAlso: ``explicitBackgroundPlayHoldDecision(signal:context:)``.
    enum ExplicitBackgroundPlayHoldSignal: Equatable, Sendable {
        /// ``startPlayback`` attached an item and deferred the first kick.
        case deferredFirstKick
        /// The existing kick called `play()` (ready-to-play stall-wait or keep-up).
        case audibleKickRan
        /// ``enforceSilenceAfterDiscardedAttach()`` or a generation advance.
        case attachDiscarded
        /// User pause.
        case userPaused
        /// System ended the finite background time.
        case systemExpired
    }

    /// Facts for ``explicitBackgroundPlayHoldDecision(signal:context:)``.
    ///
    /// Tests build this value directly. Production reads it from the engine and the scene.
    ///
    /// - SeeAlso: ``explicitBackgroundPlayHoldDecision(signal:context:)``,
    ///   ``audiblePlaybackKickTiming(itemIsReadyToPlay:isPlaybackLikelyToKeepUp:isSoftPauseSameStreamResume:)``.
    struct ExplicitBackgroundPlayHoldContext: Equatable, Sendable {
        /// ``userRequestedPlay()`` is still inside ``play()``. Cold launch and recovery stay false.
        var explicitUserPlay: Bool
        /// A player item is attached.
        var itemAttached: Bool
        /// First kick is still deferred. Unknown items remain in this state.
        var isDeferringFirstPlayKick: Bool
        /// ``canProceedWithPlayback()`` still allows audio.
        var playbackIntentAllowsAudio: Bool
        /// Scene is foreground (`UIApplication.applicationState == .active`).
        var sceneIsForeground: Bool
        /// UITestMode / engine `isTesting`. Must not call `beginBackgroundTask`.
        var isTesting: Bool
    }

    /// What to do with the finite background task. No case calls `play()` or publishes `.playing`.
    ///
    /// - SeeAlso: ``explicitBackgroundPlayHoldDecision(signal:context:)``.
    enum ExplicitBackgroundPlayHoldDecision: Equatable, Sendable {
        /// Do not begin a task.
        case leaveUnarmed
        /// Begin one finite background task. Do not call `play()`.
        case armWithoutPlay
        /// End the task. Do not call `play()`, publish `.playing`, or change visual state.
        case endWithoutPlay
    }

    /// Pure arm / end decision for an explicit Play that reached Connecting in the background.
    ///
    /// An unknown item (`isDeferringFirstPlayKick`, not yet `.readyToPlay`) can arm the task.
    /// Playback still waits on ``audiblePlaybackKickTiming`` (`.waitForReadyToPlay` does not
    /// call `play()`). Foreground cold launch, a Play nobody requested, and UITestMode do not arm.
    ///
    /// - Parameters:
    ///   - signal: Why the hold is being considered.
    ///   - context: Explicit Play, attach, intent, scene, and test flags.
    /// - Returns: Arm, end, or leave unarmed. Never a `play()` instruction.
    /// - Important: System expiration returns ``endWithoutPlay``. The handler must not call `play()`.
    /// - SeeAlso: ``audiblePlaybackKickTiming(itemIsReadyToPlay:isPlaybackLikelyToKeepUp:isSoftPauseSameStreamResume:)``,
    ///   ``startPlayback(context:attachGeneration:)``,
    ///   ``enforceSilenceAfterDiscardedAttach()``,
    ///   ``SharedPlayerManager/userRequestedPlay()``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   CODING_AGENT.md.
    static func explicitBackgroundPlayHoldDecision(
        signal: ExplicitBackgroundPlayHoldSignal,
        context: ExplicitBackgroundPlayHoldContext
    ) -> ExplicitBackgroundPlayHoldDecision {
        switch signal {
        case .audibleKickRan, .attachDiscarded, .userPaused, .systemExpired:
            return .endWithoutPlay
        case .deferredFirstKick:
            guard context.explicitUserPlay,
                  context.itemAttached,
                  context.isDeferringFirstPlayKick,
                  context.playbackIntentAllowsAudio,
                  !context.sceneIsForeground,
                  !context.isTesting
            else {
                return .leaveUnarmed
            }
            return .armWithoutPlay
        }
    }

    /// Counts one in-flight ``userRequestedPlay()`` so background ``startPlayback`` can arm.
    ///
    /// - Postcondition: ``explicitUserPlayBackgroundHoldRequests`` increased by one.
    /// - SeeAlso: ``clearUnconsumedExplicitUserPlayForBackgroundHold()``,
    ///   ``explicitBackgroundPlayHoldDecision(signal:context:)``.
    @MainActor
    func noteExplicitUserPlayForBackgroundHold() {
        explicitUserPlayBackgroundHoldRequests += 1
    }

    /// Drops one ``userRequestedPlay()`` count after ``play()`` returns.
    ///
    /// Safe when the count is already zero (early return before ``noteExplicitUserPlayForBackgroundHold()``).
    ///
    /// - SeeAlso: ``noteExplicitUserPlayForBackgroundHold()``.
    @MainActor
    func clearUnconsumedExplicitUserPlayForBackgroundHold() {
        if explicitUserPlayBackgroundHoldRequests > 0 {
            explicitUserPlayBackgroundHoldRequests -= 1
        }
    }

    /// Scene foreground for the hold. UITestMode reports foreground so tests do not arm.
    ///
    /// Production uses `UIApplication.shared.applicationState == .active`, the same
    /// foreground reading as other main-app media surfaces.
    ///
    /// - Returns: `true` when the scene is foreground, or when `isTesting` is true.
    /// - SeeAlso: ``explicitBackgroundPlayHoldDecision(signal:context:)``.
    @MainActor
    func sceneIsForegroundForExplicitBackgroundPlayHold() -> Bool {
        if isTesting { return true }
        return UIApplication.shared.applicationState == .active
    }

    /// Builds the production context for ``explicitBackgroundPlayHoldDecision(signal:context:)``.
    ///
    /// - Parameters:
    ///   - itemAttached: Whether an item is on the player.
    ///   - playbackIntentAllowsAudio: Result of the generation + intent re-check.
    /// - Returns: Context for one hold decision.
    /// - SeeAlso: ``syncExplicitBackgroundPlayHold(signal:itemAttached:playbackIntentAllowsAudio:)``.
    @MainActor
    func explicitBackgroundPlayHoldContext(
        itemAttached: Bool,
        playbackIntentAllowsAudio: Bool
    ) -> ExplicitBackgroundPlayHoldContext {
        ExplicitBackgroundPlayHoldContext(
            explicitUserPlay: explicitUserPlayBackgroundHoldRequests > 0,
            itemAttached: itemAttached,
            isDeferringFirstPlayKick: isDeferringFirstPlayKick,
            playbackIntentAllowsAudio: playbackIntentAllowsAudio,
            sceneIsForeground: sceneIsForegroundForExplicitBackgroundPlayHold(),
            isTesting: isTesting
        )
    }

    /// Applies ``explicitBackgroundPlayHoldDecision(signal:context:)`` without calling `play()`.
    ///
    /// - Parameters:
    ///   - signal: Arm site or end site.
    ///   - itemAttached: Whether an item is on the player.
    ///   - playbackIntentAllowsAudio: Generation + intent still allow audio.
    /// - SeeAlso: ``beginExplicitBackgroundPlayHold()``, ``endExplicitBackgroundPlayHold()``.
    @MainActor
    func syncExplicitBackgroundPlayHold(
        signal: ExplicitBackgroundPlayHoldSignal,
        itemAttached: Bool,
        playbackIntentAllowsAudio: Bool
    ) {
        let decision = Self.explicitBackgroundPlayHoldDecision(
            signal: signal,
            context: explicitBackgroundPlayHoldContext(
                itemAttached: itemAttached,
                playbackIntentAllowsAudio: playbackIntentAllowsAudio
            )
        )
        switch decision {
        case .leaveUnarmed:
            break
        case .armWithoutPlay:
            beginExplicitBackgroundPlayHold()
        case .endWithoutPlay:
            endExplicitBackgroundPlayHold()
        }
    }

    /// Begins one finite background task. Does not call `play()`.
    ///
    /// No-op under UITestMode and when a task is already outstanding.
    /// A very slow connect can still outlive the assertion; expiration only ends it.
    ///
    /// - SeeAlso: ``explicitBackgroundPlayHoldDecision(signal:context:)``,
    ///   ``endExplicitBackgroundPlayHold()``.
    @MainActor
    func beginExplicitBackgroundPlayHold() {
        guard !isTesting else { return }
        guard explicitBackgroundPlayHoldToken == nil else { return }
        let token = ExplicitBackgroundPlayHoldToken()
        let task = UIApplication.shared.beginBackgroundTask(
            withName: "LutheranRadio.explicitBackgroundPlayConnecting"
        ) { [weak self, token] in
            let finish: @MainActor () -> Void = {
                let context: ExplicitBackgroundPlayHoldContext
                if let self {
                    context = self.explicitBackgroundPlayHoldContext(
                        itemAttached: self.player?.currentItem != nil,
                        playbackIntentAllowsAudio: false
                    )
                } else {
                    context = ExplicitBackgroundPlayHoldContext(
                        explicitUserPlay: false,
                        itemAttached: false,
                        isDeferringFirstPlayKick: false,
                        playbackIntentAllowsAudio: false,
                        sceneIsForeground: false,
                        isTesting: false
                    )
                }
                let decision = Self.explicitBackgroundPlayHoldDecision(
                    signal: .systemExpired,
                    context: context
                )
                // Expiration ends the task and returns. No case calls play() or publishes .playing.
                switch decision {
                case .endWithoutPlay, .leaveUnarmed, .armWithoutPlay:
                    let id = token.identifier
                    token.identifier = .invalid
                    self?.explicitBackgroundPlayHoldToken = nil
                    guard id != .invalid else { return }
                    UIApplication.shared.endBackgroundTask(id)
                    #if DEBUG
                    print("[DirectStreamingPlayer] explicit background Play hold ended — system expiration")
                    #endif
                }
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(finish)
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated(finish)
                }
            }
        }
        guard task != .invalid else { return }
        token.identifier = task
        explicitBackgroundPlayHoldToken = token
        #if DEBUG
        print("[DirectStreamingPlayer] explicit background Play hold armed — waiting for the existing ready-to-play kick")
        #endif
    }

    /// Ends the finite background task when one is outstanding. Does not call `play()`.
    ///
    /// - SeeAlso: ``beginExplicitBackgroundPlayHold()``,
    ///   ``explicitBackgroundPlayHoldDecision(signal:context:)``.
    @MainActor
    func endExplicitBackgroundPlayHold() {
        guard let token = explicitBackgroundPlayHoldToken else { return }
        explicitBackgroundPlayHoldToken = nil
        let id = token.identifier
        token.identifier = .invalid
        guard id != .invalid, !isTesting else { return }
        UIApplication.shared.endBackgroundTask(id)
        #if DEBUG
        print("[DirectStreamingPlayer] explicit background Play hold ended")
        #endif
    }

    /// Applies the live-attach audible kick when policy and ``shouldAllowAudiblePlaybackKick(startedAt:)`` allow.
    ///
    /// Cold launch, stream switch, head-start fallback, and recreate share this helper so the
    /// first chrome-publishing kick waits for a healthy Icecast buffer. Soft-pause same-stream
    /// resume stays on ``resumeFromSoftPauseIfAvailable()``.
    ///
    /// While waiting for keep-up, `player.play()` engages stall-wait (`automaticallyWaitsToMinimizeStalling`)
    /// without publishing `.playing`. `playImmediately` is not used on this path.
    ///
    /// - Parameters:
    ///   - itemIsReadyToPlay: Current item `.readyToPlay`.
    ///   - isPlaybackLikelyToKeepUp: Current item keep-up flag.
    ///   - generation: Bind/attach snapshot — **not** fire-time ``playbackAttachGeneration``.
    ///     Same token as ``shouldContinueInFlightAttach(startedAt:)``. Do not use
    ///     ``isCurrentlyAttemptingPlayback``; first keep-up often fires after attach returns.
    /// - Returns: `true` when this generation's chrome-publishing kick ran, including
    ///   when publish joined an in-flight ``setPlaying`` (``nudgeStaleConnectingPlay()``
    ///   uses `true` to skip a second `play()`). `false` when the kick waits, is
    ///   discarded, or publish skips.
    /// - Postcondition: Connecting chrome remains until a kick; user pause / teardown / stale
    ///   generation still wins. A rejected kick does not set ``isSoftPaused`` (user pause is
    ///   Icecast hard teardown).
    /// - SeeAlso: ``audiblePlaybackKickTiming(itemIsReadyToPlay:isPlaybackLikelyToKeepUp:isSoftPauseSameStreamResume:)``,
    ///   ``shouldAllowAudiblePlaybackKick(startedAt:)``,
    ///   ``shouldPublishAuthoritativePlayingForAudibleItem(canProceedWithPlayback:isStreamSwitchPrePlayHoldActive:attachedItemLanguageCode:destinationLanguageCode:attachGenerationSnapshot:currentAttachGeneration:)``,
    ///   ``publishAuthoritativePlayingIfNeeded(attachGenerationSnapshot:)``,
    ///   ``makeSecuredPlayerItem(for:)``, CODING_AGENT.md.
    @MainActor
    @discardableResult
    func applyLiveAttachAudibleKickIfReady(
        itemIsReadyToPlay: Bool,
        isPlaybackLikelyToKeepUp: Bool,
        startedAt generation: UInt64
    ) async -> Bool {
        guard await shouldAllowAudiblePlaybackKick(startedAt: generation) else {
            isDeferringFirstPlayKick = false
            player?.pause()
            player?.rate = 0.0
            syncExplicitBackgroundPlayHold(
                signal: .attachDiscarded,
                itemAttached: player?.currentItem != nil,
                playbackIntentAllowsAudio: false
            )
            #if DEBUG
            print("[DirectStreamingPlayer] live-attach kick suppressed — user pause / soft-pause / teardown / generation")
            #endif
            return false
        }

        switch Self.audiblePlaybackKickTiming(
            itemIsReadyToPlay: itemIsReadyToPlay,
            isPlaybackLikelyToKeepUp: isPlaybackLikelyToKeepUp,
            isSoftPauseSameStreamResume: false
        ) {
        case .waitForReadyToPlay:
            isDeferringFirstPlayKick = true
            return false
        case .waitForLikelyToKeepUp:
            isDeferringFirstPlayKick = true
            if (player?.rate ?? 0) < 0.1 {
                player?.play()
            }
            syncExplicitBackgroundPlayHold(
                signal: .audibleKickRan,
                itemAttached: player?.currentItem != nil,
                playbackIntentAllowsAudio: true
            )
            #if DEBUG
            print("[DirectStreamingPlayer] live-attach stall-wait play() — readyToPlay but not likelyToKeepUp")
            #endif
            return false
        case .kickNow(_):
            // Re-check immediately before publish. The check after publish cannot
            // restore a Connecting hold ``setPlaying()`` already cleared. A previous
            // item that is still audible is not the destination of an attaching hold.
            let holdActive = await SharedPlayerManager.shared.isStreamSwitchPrePlayHoldActive
            let destination = await SharedPlayerManager.shared.streamSwitchConnectingLanguageCode
            guard Self.shouldPublishAuthoritativePlayingForAudibleItem(
                canProceedWithPlayback: true,
                isStreamSwitchPrePlayHoldActive: holdActive,
                attachedItemLanguageCode: attachedItemLanguageCode,
                destinationLanguageCode: destination,
                attachGenerationSnapshot: generation,
                currentAttachGeneration: playbackAttachGeneration
            ) else {
                if generation != playbackAttachGeneration {
                    player?.pause()
                    player?.rate = 0.0
                    #if DEBUG
                    print("[DirectStreamingPlayer] live-attach audible kick discarded before publish — generation advanced")
                    #endif
                } else {
                    #if DEBUG
                    print("[DirectStreamingPlayer] live-attach audible kick skipped — item is not the attaching destination")
                    #endif
                }
                return false
            }
            isDeferringFirstPlayKick = false
            initialPlaybackRetryCount = 0
            cancelEarlyICYDropRecreate()
            currentAttachInheritedClusterWithoutFirstByte = false
            if (player?.rate ?? 0) < 0.1 {
                player?.play()
            }
            syncExplicitBackgroundPlayHold(
                signal: .audibleKickRan,
                itemAttached: player?.currentItem != nil,
                playbackIntentAllowsAudio: true
            )
            safeOnStatusChange(isPlaying: true, reasonKey: "status_playing")
            stopBufferingTimer()
            hasStartedPlaying = true
            let publishResult = await publishAuthoritativePlayingIfNeeded(
                attachGenerationSnapshot: generation
            )
            // Stop can hop onto MainActor during publish. Fail closed: do not leave a stale
            // attach's play() as the success result, and do not treat this as soft-pause.
            guard generation == playbackAttachGeneration else {
                player?.pause()
                player?.rate = 0.0
                #if DEBUG
                print("[DirectStreamingPlayer] live-attach audible kick discarded after publish — generation advanced")
                #endif
                return false
            }
            switch publishResult {
            case .published, .alreadyPlaying:
                #if DEBUG
                print("[DirectStreamingPlayer] live-attach audible kick — play(), timeControlStatus: \(player?.timeControlStatus.rawValue ?? -1), rate: \(player?.rate ?? -1)")
                #endif
                return true
            case .joinedInFlight:
                #if DEBUG
                print("[DirectStreamingPlayer] live-attach audible kick joined in-flight publish")
                #endif
                return true
            case .skipped:
                return false
            }
        }
    }

    /// Whether the current attach is a **stale** Connecting (past first-byte grace, or the
    /// safety net already retried). Fresh connect stays a Play no-op.
    ///
    /// - SeeAlso: ``isConnectingAttachStale(remainingFirstByteGraceSeconds:initialPlaybackRetryCount:)``,
    ///   ``nudgeStaleConnectingPlay()``, ``SharedPlayerManager/userRequestedPlay()``
    @MainActor
    func isConnectingAttachStale() -> Bool {
        Self.isConnectingAttachStale(
            remainingFirstByteGraceSeconds: remainingEarlyAttachFirstByteGraceSeconds(),
            initialPlaybackRetryCount: initialPlaybackRetryCount
        )
    }

    /// User Play while Connecting has gone stale: kick the **existing** item, never a second
    /// ``attachAndPlay``. Kick policy still waits for `.readyToPlay` on the automatic path;
    /// this explicit nudge then calls `player.play()` so AVPlayer continues the in-flight load.
    ///
    /// - Important: Does not recreate (``scheduleStartupSafetyNet`` owns last-resort recreate)
    ///   and does not stack attach. Generation-aware: a user pause that advanced attach
    ///   generation still wins via ``applyLiveAttachAudibleKickIfReady``.
    /// - SeeAlso: ``applyLiveAttachAudibleKickIfReady(itemIsReadyToPlay:isPlaybackLikelyToKeepUp:startedAt:)``,
    ///   ``SharedPlayerManager/userRequestedPlay()``
    @MainActor
    func nudgeStaleConnectingPlay() async {
        #if DEBUG
        test_staleConnectingPlayNudgeCount += 1
        #endif
        guard !isTesting else { return }
        // Explicit Play on a stale connect is a playback start. Full relative gain first.
        restoreUnityPlaybackGain()
        guard let player else { return }
        let generation = playbackAttachGeneration
        let item = playerItem ?? player.currentItem
        let kicked = await applyLiveAttachAudibleKickIfReady(
            itemIsReadyToPlay: item?.status == .readyToPlay,
            isPlaybackLikelyToKeepUp: item?.isPlaybackLikelyToKeepUp ?? false,
            startedAt: generation
        )
        if kicked { return }
        // Explicit Play after first-byte patience: stall-wait on the existing item.
        if player.rate < 0.1 {
            player.play()
        }
        #if DEBUG
        print("[DirectStreamingPlayer] stale Connecting Play nudge — play() on existing item (status=\(item?.status.rawValue ?? -1))")
        #endif
    }

    /// Shared gate for any path that would make the stream audible (readyToPlay / keep-up kick, head-start,
    /// recreate restart). Blocks when the captured attach generation is stale, soft-paused, teardown is
    /// active, or sticky intent forbids play.
    ///
    /// - Parameter generation: Snapshot from ``beginInFlightPlaybackAttach()`` or item-observer bind
    ///   (``addObservers()``). Fire-time ``playbackAttachGeneration`` is already post-stop and cannot
    ///   detect a stale item.
    /// - Returns: `true` when an audible kick is allowed.
    /// - Important: Generation is complementary to intent / teardown / soft-pause (AND, not OR).
    ///   Re-check after the intent `await` — ``stop(reason:completion:silent:)`` advances generation
    ///   first, then teardown / sticky pause. Do not substitute ``isCurrentlyAttemptingPlayback``.
    /// - SeeAlso: ``shouldContinueInFlightAttach(startedAt:)``, ``canProceedWithPlayback()``,
    ///   ``audiblePlaybackKickTiming(itemIsReadyToPlay:isPlaybackLikelyToKeepUp:isSoftPauseSameStreamResume:)``.
    @MainActor
    func shouldAllowAudiblePlaybackKick(startedAt generation: UInt64) async -> Bool {
        guard generation == playbackAttachGeneration else {
            #if DEBUG
            print("[DirectStreamingPlayer] audible kick suppressed — attach generation advanced")
            #endif
            return false
        }
        guard !isSoftPaused else {
            #if DEBUG
            print("[DirectStreamingPlayer] audible kick suppressed — soft-paused")
            #endif
            return false
        }
        guard !isPlaybackTeardownActive else {
            #if DEBUG
            print("[DirectStreamingPlayer] audible kick suppressed — playback teardown active")
            #endif
            return false
        }
        guard await SharedPlayerManager.shared.canProceedWithPlayback() else {
            #if DEBUG
            print("[DirectStreamingPlayer] audible kick suppressed — playbackIntent blocks")
            #endif
            return false
        }
        guard generation == playbackAttachGeneration else {
            #if DEBUG
            print("[DirectStreamingPlayer] audible kick suppressed — attach generation advanced during intent check")
            #endif
            return false
        }
        return true
    }

    /// Engine-facing name for the attaching-hold audible gate.
    ///
    /// The body is ``SharedPlayerManager/shouldPublishAuthoritativePlayingForAudibleItem(canProceedWithPlayback:isStreamSwitchPrePlayHoldActive:attachedItemLanguageCode:destinationLanguageCode:attachGenerationSnapshot:currentAttachGeneration:)``.
    /// It lives on the actor because the widget extension compiles ``setPlaying`` and
    /// does not compile this file. Callers on the main actor pass the snapshots they
    /// already sampled. ``canProceedWithPlayback()`` is not enough while the hold is active.
    ///
    /// - SeeAlso: ``publishAuthoritativePlayingIfNeeded(attachGenerationSnapshot:)``,
    ///   ``applyLiveAttachAudibleKickIfReady(itemIsReadyToPlay:isPlaybackLikelyToKeepUp:startedAt:)``,
    ///   ``SharedPlayerManager/setPlaying(audibleAttachedLanguage:enforceAttachingDestination:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
    static func shouldPublishAuthoritativePlayingForAudibleItem(
        canProceedWithPlayback: Bool,
        isStreamSwitchPrePlayHoldActive: Bool,
        attachedItemLanguageCode: String?,
        destinationLanguageCode: String?,
        attachGenerationSnapshot: UInt64?,
        currentAttachGeneration: UInt64
    ) -> Bool {
        SharedPlayerManager.shouldPublishAuthoritativePlayingForAudibleItem(
            canProceedWithPlayback: canProceedWithPlayback,
            isStreamSwitchPrePlayHoldActive: isStreamSwitchPrePlayHoldActive,
            attachedItemLanguageCode: attachedItemLanguageCode,
            destinationLanguageCode: destinationLanguageCode,
            attachGenerationSnapshot: attachGenerationSnapshot,
            currentAttachGeneration: currentAttachGeneration
        )
    }

    /// One admitted call inside ``publishAuthoritativePlayingIfNeeded(attachGenerationSnapshot:)``.
    ///
    /// `ticketID` is the only value ``releaseAuthoritativePlayingPublish(inFlight:ticketID:)``
    /// may clear. `generation` is the ``playbackAttachGeneration`` that owned ``setPlaying``.
    ///
    /// - SeeAlso: ``admitAuthoritativePlayingPublish(inFlight:generation:currentGeneration:nextTicketID:)``,
    ///   ``publishAuthoritativePlayingIfNeeded(attachGenerationSnapshot:)``.
    struct AuthoritativePlayingPublishClaim: Equatable, Sendable {
        /// Identity of this admission. An older call’s release must not match a replacement.
        var ticketID: UInt64
        /// ``playbackAttachGeneration`` captured when this claim was stored.
        var generation: UInt64
    }

    /// Pure decision for one authoritative-playing publish attempt.
    ///
    /// - SeeAlso: ``admitAuthoritativePlayingPublish(inFlight:generation:currentGeneration:nextTicketID:)``.
    enum AuthoritativePlayingPublishAdmission: Equatable {
        /// This call owns ``setPlaying`` for `claim`.
        case begin(AuthoritativePlayingPublishClaim)
        /// Same generation is already inside publish. Do not call ``setPlaying``.
        case joinInFlight(AuthoritativePlayingPublishClaim)
        /// Snapshot is not ``playbackAttachGeneration``. Leave the stored claim unchanged.
        case refuseStaleGeneration
    }

    /// What ``publishAuthoritativePlayingIfNeeded(attachGenerationSnapshot:)`` did.
    ///
    /// ``applyLiveAttachAudibleKickIfReady(itemIsReadyToPlay:isPlaybackLikelyToKeepUp:startedAt:)``
    /// prints the audible-kick success line for ``published`` and ``alreadyPlaying``,
    /// prints a join line for ``joinedInFlight``, and returns `false` for ``skipped``.
    ///
    /// - SeeAlso: ``publishAuthoritativePlayingIfNeeded(attachGenerationSnapshot:)``,
    ///   ``applyLiveAttachAudibleKickIfReady(itemIsReadyToPlay:isPlaybackLikelyToKeepUp:startedAt:)``.
    enum AuthoritativePlayingPublishResult: Equatable, Sendable {
        /// This call ran ``setPlaying``.
        case published
        /// Visual was already `.playing`. Sequential no-op, including Live Activity reconcile.
        case alreadyPlaying
        /// A same-generation publish is already inside the function. ``setPlaying`` was not called.
        case joinedInFlight
        /// Sticky pause, attaching-item refusal, or a stale generation. ``setPlaying`` was not called.
        case skipped
    }

    /// Decides whether this call may run ``setPlaying`` for `generation`.
    ///
    /// Pure: no actor, no `AVPlayer`, no `UserDefaults`. The caller stores `inFlight`
    /// and advances its ticket serial only on ``AuthoritativePlayingPublishAdmission/begin``.
    ///
    /// - Parameters:
    ///   - inFlight: Claim already stored, or `nil`.
    ///   - generation: Snapshot the caller is publishing, or the current generation when it has none.
    ///   - currentGeneration: Synchronous ``playbackAttachGeneration``.
    ///   - nextTicketID: Ticket to store if this call begins. Ignored on join and stale refusal.
    /// - Returns: The admission and the claim storage after the decision. Stale refusal and
    ///   join leave storage unchanged. Begin replaces it, including when `currentGeneration`
    ///   is newer than the stored claim.
    /// - SeeAlso: ``releaseAuthoritativePlayingPublish(inFlight:ticketID:)``,
    ///   ``publishAuthoritativePlayingIfNeeded(attachGenerationSnapshot:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
    static func admitAuthoritativePlayingPublish(
        inFlight: AuthoritativePlayingPublishClaim?,
        generation: UInt64,
        currentGeneration: UInt64,
        nextTicketID: UInt64
    ) -> (admission: AuthoritativePlayingPublishAdmission, inFlight: AuthoritativePlayingPublishClaim?) {
        guard generation == currentGeneration else {
            return (.refuseStaleGeneration, inFlight)
        }
        if let inFlight, inFlight.generation == generation {
            return (.joinInFlight(inFlight), inFlight)
        }
        let claim = AuthoritativePlayingPublishClaim(ticketID: nextTicketID, generation: generation)
        return (.begin(claim), claim)
    }

    /// Clears an in-flight publish claim only when `ticketID` is still the stored one.
    ///
    /// An older call’s `defer` passes its own ticket. If a newer generation already
    /// replaced the claim, that newer claim is returned unchanged.
    ///
    /// - Parameters:
    ///   - inFlight: Claim currently stored, or `nil`.
    ///   - ticketID: Ticket the finishing call was admitted with.
    /// - Returns: `nil` when `inFlight?.ticketID` equals `ticketID` (or nothing is stored).
    ///   Otherwise the existing claim.
    /// - SeeAlso: ``admitAuthoritativePlayingPublish(inFlight:generation:currentGeneration:nextTicketID:)``.
    static func releaseAuthoritativePlayingPublish(
        inFlight: AuthoritativePlayingPublishClaim?,
        ticketID: UInt64
    ) -> AuthoritativePlayingPublishClaim? {
        guard let inFlight, inFlight.ticketID == ticketID else {
            return inFlight
        }
        return nil
    }

    /// Publishes authoritative `.playing` chrome after the engine has started or resumed audible output.
    ///
    /// One in-flight call per ``playbackAttachGeneration`` owns ``setPlaying``.
    /// Admission runs on the main actor before ``canProceedWithPlayback()``, so
    /// ready-to-play and keep-up observers cannot both pass the visual read and
    /// both emit `streamDidStart`. A same-generation overlap joins: it does not
    /// call ``setPlaying``, does not run the settled Live Activity pushes, and
    /// does not mark `authoritativePlayingPublished`. A newer
    /// ``playbackAttachGeneration`` replaces the claim. The older call’s release
    /// clears storage only when its ticket id still matches. A snapshot that is
    /// not the current generation refuses without replacing the claim
    /// (`reason=staleGeneration`).
    ///
    /// Call only after a rate kick / soft-resume `playImmediately` (or equivalent KVO observation of
    /// live play). Live attach must have passed ``audiblePlaybackKickTiming`` (keep-up, not bare
    /// `.readyToPlay`). Skips when sticky pause/lock already won. When visual is already `.playing`,
    /// returns ``AuthoritativePlayingPublishResult/alreadyPlaying`` and skips actor mutation /
    /// `streamDidStart` re-emit so a sequential second call cannot thrash surfaces — but still
    /// reconciles Live Activity owned language via
    /// ``RadioLiveActivityManager/pushSettledLanguageAcceptanceContentIfNeeded()`` and owned
    /// visual via ``RadioLiveActivityManager/pushSettledPlayingAcceptanceContentIfNeeded()``
    /// (plus soft playing ensure when quiet is not engaged) so soft-resume (or a no-op publish
    /// after an earlier setPlaying) cannot leave the lock-screen card on a prior stream language
    /// or Connecting while audio is live. While the first ``.playing`` apply is unconfirmed,
    /// or a committed observation closed it and the spaced retry has not yet pushed,
    /// and owned visual is still ``.prePlay``, that reconcile is skipped. In-app chrome
    /// stays green. The skip leaves the spaced long-horizon playing retry scheduled.
    /// That retry is the next Live Activity visual push. The in-flight claim covers
    /// only the window while the first call is still inside this function. The
    /// already-playing no-op is the sequential second call.
    ///
    /// While an attaching Connecting hold is active, this returns without
    /// ``SharedPlayerManager/setPlaying(audibleAttachedLanguage:enforceAttachingDestination:)``
    /// unless ``attachedItemLanguageCode`` equals
    /// ``streamSwitchConnectingLanguageCode``. ``canProceedWithPlayback()`` is not
    /// enough: the previous item can still be audible until
    /// ``resetToPrePlayForNewStream``. A caller that already holds an attach-generation
    /// snapshot passes it here; a mismatch does not publish and does not clear the hold.
    /// That generation is read again immediately before ``setPlaying``, because sampling
    /// visual can suspend long enough for a new attach to advance it. ``setPlaying``
    /// then re-checks the hold in the same actor turn, before the hold is cleared.
    /// ``SharedPlayerManager`` cannot read ``playbackAttachGeneration``.
    ///
    /// - Parameter attachGenerationSnapshot: Bind/attach generation from a caller that
    ///   already captured one (live-attach kick, KVO). `nil` reads the current
    ///   ``playbackAttachGeneration`` synchronously for admission.
    /// - Returns: ``AuthoritativePlayingPublishResult/published`` when this call ran
    ///   ``setPlaying``. ``alreadyPlaying`` when visual was already `.playing`.
    ///   ``joinedInFlight`` when a same-generation publish was already inside this
    ///   function. ``skipped`` for sticky pause, a non-destination attaching item,
    ///   or a stale generation.
    /// - Important: Never call from the start of ``SharedPlayerManager/play()`` or from
    ///   ``startPlayback(context:attachGeneration:)`` while still awaiting `isPlaybackLikelyToKeepUp`.
    /// - SeeAlso: ``admitAuthoritativePlayingPublish(inFlight:generation:currentGeneration:nextTicketID:)``,
    ///   ``releaseAuthoritativePlayingPublish(inFlight:ticketID:)``,
    ///   ``shouldPublishAuthoritativePlayingForAudibleItem(canProceedWithPlayback:isStreamSwitchPrePlayHoldActive:attachedItemLanguageCode:destinationLanguageCode:attachGenerationSnapshot:currentAttachGeneration:)``,
    ///   ``SharedPlayerManager/setPlaying(audibleAttachedLanguage:enforceAttachingDestination:)``,
    ///   ``shouldAllowAudiblePlaybackKick(startedAt:)``,
    ///   ``RadioLiveActivityManager/pushSettledLanguageAcceptanceContentIfNeeded()``,
    ///   ``RadioLiveActivityManager/pushSettledPlayingAcceptanceContentIfNeeded()``,
    ///   ``RadioLiveActivityManager/ensureAuthoritativePlayingContentIfNeeded()``,
    ///   ``RadioLiveActivityManager/shouldSuppressDuplicateAuthoritativePlayingLiveActivityPush(inFlightVisual:ownedVisual:)``,
    ///   ``RadioLiveActivityManager/leaveSpacedPlayingRetryArmedForClosedConnectingApply()``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md (connecting chrome vs audible start),
    ///   ``MediaTransportLatencyTimeline`` (DEBUG first-audio milestone).
    @MainActor
    @discardableResult
    func publishAuthoritativePlayingIfNeeded(
        attachGenerationSnapshot: UInt64? = nil
    ) async -> AuthoritativePlayingPublishResult {
        let generation = attachGenerationSnapshot ?? playbackAttachGeneration
        let nextTicketID = authoritativePlayingPublishTicketSerial &+ 1
        let decision = Self.admitAuthoritativePlayingPublish(
            inFlight: authoritativePlayingPublishInFlight,
            generation: generation,
            currentGeneration: playbackAttachGeneration,
            nextTicketID: nextTicketID
        )
        let ownedTicketID: UInt64
        switch decision.admission {
        case .joinInFlight:
            #if DEBUG
            print("[DirectStreamingPlayer] publishAuthoritativePlayingIfNeeded joined in-flight publish")
            MediaTransportLatencyTimeline.mark(
                .authoritativePlayingSkipped,
                detail: "reason=inFlightPublish"
            )
            #endif
            return .joinedInFlight
        case .refuseStaleGeneration:
            #if DEBUG
            print(
                "[DirectStreamingPlayer] publishAuthoritativePlayingIfNeeded skipped — " +
                "attach generation snapshot is not playbackAttachGeneration"
            )
            MediaTransportLatencyTimeline.mark(
                .authoritativePlayingSkipped,
                detail: "reason=staleGeneration"
            )
            #endif
            return .skipped
        case .begin(let claim):
            authoritativePlayingPublishTicketSerial = claim.ticketID
            authoritativePlayingPublishInFlight = decision.inFlight
            ownedTicketID = claim.ticketID
        }
        defer {
            authoritativePlayingPublishInFlight = Self.releaseAuthoritativePlayingPublish(
                inFlight: authoritativePlayingPublishInFlight,
                ticketID: ownedTicketID
            )
        }

        let canProceed = await SharedPlayerManager.shared.canProceedWithPlayback()
        guard canProceed else {
            #if DEBUG
            print("[DirectStreamingPlayer] publishAuthoritativePlayingIfNeeded skipped — sticky pause/lock")
            MediaTransportLatencyTimeline.mark(
                .authoritativePlayingSkipped,
                detail: "reason=stickyPauseOrLock"
            )
            #endif
            return .skipped
        }
        let holdActive = await SharedPlayerManager.shared.isStreamSwitchPrePlayHoldActive
        let destination = await SharedPlayerManager.shared.streamSwitchConnectingLanguageCode
        guard Self.shouldPublishAuthoritativePlayingForAudibleItem(
            canProceedWithPlayback: true,
            isStreamSwitchPrePlayHoldActive: holdActive,
            attachedItemLanguageCode: attachedItemLanguageCode,
            destinationLanguageCode: destination,
            attachGenerationSnapshot: attachGenerationSnapshot,
            currentAttachGeneration: playbackAttachGeneration
        ) else {
            #if DEBUG
            print(
                "[DirectStreamingPlayer] publishAuthoritativePlayingIfNeeded skipped — " +
                "attaching hold item is not the destination or attach generation advanced"
            )
            MediaTransportLatencyTimeline.mark(
                .authoritativePlayingSkipped,
                detail: "reason=staleAttachingItem"
            )
            #endif
            return .skipped
        }
        let visual = await SharedPlayerManager.shared.currentVisualState
        guard visual != .playing else {
            // In-app chrome is already green. Do not publish a second Live Activity
            // visual push while the first .playing apply is unconfirmed, or while a
            // committed Connecting observation is waiting for the spaced retry.
            // The spaced long-horizon retry is that next push.
            if RadioLiveActivityManager.shared.shouldSuppressDuplicateAuthoritativePlayingLiveActivityPush() {
                // In-app chrome is already green. Leave the spaced playing retry
                // scheduled; this skip is not a substitute for that retry.
                RadioLiveActivityManager.shared.leaveSpacedPlayingRetryArmedForClosedConnectingApply()
                #if DEBUG
                print(
                    "[DirectStreamingPlayer] publishAuthoritativePlayingIfNeeded skipped " +
                    "duplicate Live Activity playing push — unconfirmed Connecting apply"
                )
                MediaTransportLatencyTimeline.mark(
                    .authoritativePlayingSkipped,
                    detail: "reason=unconfirmedPlayingApply"
                )
                #endif
                return .alreadyPlaying
            }
            #if DEBUG
            print("[DirectStreamingPlayer] publishAuthoritativePlayingIfNeeded no-op — already .playing")
            MediaTransportLatencyTimeline.mark(
                .authoritativePlayingSkipped,
                detail: "reason=alreadyPlaying"
            )
            #endif
            // Actor chrome already playing (soft-resume after setPlaying, or KVO re-entry).
            // Settled language soft-ensure re-arm + playing acceptance (quiet cleared after
            // hold clear; consume-once while ineligible; delayed language soft ensure if still
            // lagging) so owned ContentState language/visual cannot stick on a prior stream /
            // `.prePlay` while audio continues — without end+request or soft-resume thrash.
            // Skipped above while the first playing apply is still unconfirmed.
            await RadioLiveActivityManager.shared.pushSettledLanguageAcceptanceContentIfNeeded()
            await RadioLiveActivityManager.shared.pushSettledPlayingAcceptanceContentIfNeeded()
            await RadioLiveActivityManager.shared.ensureAuthoritativePlayingContentIfNeeded()
            return .alreadyPlaying
        }
        // `playbackAttachGeneration` lives on this type. Re-read it on this turn,
        // immediately before the actor hop. The visual sample above can suspend, and
        // ``setPlaying(audibleAttachedLanguage:enforceAttachingDestination:)`` cannot
        // see the counter. A mismatch must not clear a hold the new station just set.
        if let attachGenerationSnapshot, attachGenerationSnapshot != playbackAttachGeneration {
            #if DEBUG
            print(
                "[DirectStreamingPlayer] publishAuthoritativePlayingIfNeeded skipped — " +
                "attach generation advanced before setPlaying"
            )
            MediaTransportLatencyTimeline.mark(
                .authoritativePlayingSkipped,
                detail: "reason=staleAttachingItem"
            )
            #endif
            return .skipped
        }
        let audibleLanguage = attachedItemLanguageCode
        await SharedPlayerManager.shared.setPlaying(
            audibleAttachedLanguage: audibleLanguage,
            enforceAttachingDestination: true
        )
        #if DEBUG
        print("[DirectStreamingPlayer] publishAuthoritativePlayingIfNeeded → setPlaying after audible start")
        MediaTransportLatencyTimeline.mark(.authoritativePlayingPublished)
        #endif
        return .published
    }

    #if DEBUG
    /// Test seam: begin an in-flight attach and return the generation snapshot.
    @MainActor
    func test_beginInFlightPlaybackAttach() -> UInt64 {
        beginInFlightPlaybackAttach()
    }

    /// Test seam: clear the in-flight attach flag.
    @MainActor
    func test_endInFlightPlaybackAttach() {
        endInFlightPlaybackAttach()
    }

    /// Test seam: generation + intent re-check used after awaits on the start path.
    @MainActor
    func test_shouldContinueInFlightAttach(startedAt generation: UInt64) async -> Bool {
        await shouldContinueInFlightAttach(startedAt: generation)
    }

    /// Test seam: audible kick gate using the current generation (teardown / intent / soft-pause).
    @MainActor
    func test_shouldAllowAudiblePlaybackKick() async -> Bool {
        await shouldAllowAudiblePlaybackKick(startedAt: playbackAttachGeneration)
    }

    /// Test seam: audible kick gate with an explicit attach-generation snapshot.
    ///
    /// - Parameter generation: Bind/attach snapshot under test (stale vs current).
    /// - SeeAlso: ``shouldAllowAudiblePlaybackKick(startedAt:)``.
    @MainActor
    func test_shouldAllowAudiblePlaybackKick(startedAt generation: UInt64) async -> Bool {
        await shouldAllowAudiblePlaybackKick(startedAt: generation)
    }

    /// Test seam: live-attach kick helper with an explicit generation snapshot.
    ///
    /// - SeeAlso: ``applyLiveAttachAudibleKickIfReady(itemIsReadyToPlay:isPlaybackLikelyToKeepUp:startedAt:)``.
    @MainActor
    func test_applyLiveAttachAudibleKickIfReady(
        itemIsReadyToPlay: Bool,
        isPlaybackLikelyToKeepUp: Bool,
        startedAt generation: UInt64
    ) async -> Bool {
        await applyLiveAttachAudibleKickIfReady(
            itemIsReadyToPlay: itemIsReadyToPlay,
            isPlaybackLikelyToKeepUp: isPlaybackLikelyToKeepUp,
            startedAt: generation
        )
    }

    /// Test seam: advance ``playbackAttachGeneration`` without Icecast teardown or sticky pause.
    ///
    /// - SeeAlso: ``invalidateInFlightPlaybackAttach()``.
    @MainActor
    func test_invalidateInFlightPlaybackAttach() {
        invalidateInFlightPlaybackAttach()
    }

    /// Test seam: publish `.playing` only when not already playing (readyToPlay / soft-resume contract).
    @MainActor
    func test_publishAuthoritativePlayingIfNeeded() async {
        await publishAuthoritativePlayingIfNeeded()
    }

    /// Stores one in-flight publish claim for `generation` in the same storage ``admitAuthoritativePlayingPublish`` writes.
    ///
    /// - Parameter generation: Must equal ``playbackAttachGeneration`` when the test expects `.begin`.
    /// - Returns: Ticket id to pass to ``test_releaseAuthoritativePlayingPublishClaim(ticketID:)``.
    ///   `0` when admission was not `.begin` (nothing was stored).
    /// - SeeAlso: ``admitAuthoritativePlayingPublish(inFlight:generation:currentGeneration:nextTicketID:)``.
    @MainActor
    @discardableResult
    func test_holdAuthoritativePlayingPublishClaim(generation: UInt64) -> UInt64 {
        let nextTicketID = authoritativePlayingPublishTicketSerial &+ 1
        let decision = Self.admitAuthoritativePlayingPublish(
            inFlight: authoritativePlayingPublishInFlight,
            generation: generation,
            currentGeneration: playbackAttachGeneration,
            nextTicketID: nextTicketID
        )
        guard case .begin(let claim) = decision.admission else {
            return 0
        }
        authoritativePlayingPublishTicketSerial = claim.ticketID
        authoritativePlayingPublishInFlight = decision.inFlight
        return claim.ticketID
    }

    /// Releases one publish claim by ticket id. A mismatched id leaves a newer claim stored.
    ///
    /// - Parameter ticketID: Value returned by ``test_holdAuthoritativePlayingPublishClaim(generation:)``.
    /// - SeeAlso: ``releaseAuthoritativePlayingPublish(inFlight:ticketID:)``.
    @MainActor
    func test_releaseAuthoritativePlayingPublishClaim(ticketID: UInt64) {
        authoritativePlayingPublishInFlight = Self.releaseAuthoritativePlayingPublish(
            inFlight: authoritativePlayingPublishInFlight,
            ticketID: ticketID
        )
    }

    /// Drops a leaked in-flight publish claim between tests.
    ///
    /// Production release is ticket-id only. This seam exists so one case cannot
    /// leave ``authoritativePlayingPublishInFlight`` set for the shared engine.
    @MainActor
    func test_clearAuthoritativePlayingPublishClaim() {
        authoritativePlayingPublishInFlight = nil
    }

    /// Test seam: await hard-teardown completion (production ``stopAndWait``).
    @MainActor
    func test_stopAndWait(
        reason: StopReason = .userAction,
        silent: Bool = false,
        applyUserPauseVisualLock: Bool = true
    ) async {
        await stopAndWait(
            reason: reason,
            silent: silent,
            applyUserPauseVisualLock: applyUserPauseVisualLock
        )
    }

    @MainActor
    var test_playbackAttachGeneration: UInt64 { playbackAttachGeneration }

    @MainActor
    var test_isCurrentlyAttemptingPlayback: Bool { isCurrentlyAttemptingPlayback }

    /// Test seam: soft-pause flag (in-flight discard only; user pause must leave this false).
    /// - SeeAlso: ``SharedPlayerManager/stop()``, ``enforceSilenceAfterDiscardedAttach()``.
    @MainActor
    var test_isSoftPaused: Bool { isSoftPaused }

    /// Test seam: true when a secured item is still bound (user pause must leave this false).
    /// - SeeAlso: ``SharedPlayerManager/stop()``, ``performActualStop(reason:silent:)``.
    @MainActor
    var test_hasAttachedPlayerItem: Bool { playerItem != nil }

    /// Test seam: hard-teardown guard after user pause / stream-switch / interruption stop.
    /// - SeeAlso: ``activatePlaybackTeardownGuardFromStop()``, ``shouldAllowAudiblePlaybackKick(startedAt:)``.
    @MainActor
    var test_isPlaybackTeardownActive: Bool { isPlaybackTeardownActive }

    /// Test seam: drop leftover user-pause teardown so the next attach/recovery case can run.
    /// Production attach clears this in ``preparePlayerItem`` (recovery
    /// ``createAndStartPlayer`` routes through that bind).
    /// - SeeAlso: ``clearPlaybackTeardownGuard()``, ``SharedPlayerManager/stop()``.
    @MainActor
    func test_clearPlaybackTeardownGuard() {
        clearPlaybackTeardownGuard()
    }

    /// Test seam: AVPlayer rate after stop (nil when no player is attached).
    @MainActor
    var test_playerRate: Float? { player?.rate }

    /// Test seam: true when `AVPlayer.currentItem` is still attached.
    /// Stream-switch hard stop must leave this false (`replaceCurrentItem(with: nil)`).
    /// - SeeAlso: ``shouldReplaceCurrentItemWithNilOnStop(reason:)``, ``performActualStop(reason:silent:)``.
    @MainActor
    var test_playerHasCurrentItem: Bool { player?.currentItem != nil }

    /// Test seam: early-window retry budget consumed so far for the current attach.
    @MainActor
    var test_initialPlaybackRetryCount: Int { initialPlaybackRetryCount }

    /// Test seam: hard cap shared by early-window recovery and the startup safety net.
    @MainActor
    var test_maxInitialRetries: Int { maxInitialRetries }

    /// Test seam: reset counters + loading grace for a fresh attach (stream-switch / cold).
    @MainActor
    func test_resetInitialPlaybackCountersForNewStream() {
        resetInitialPlaybackCountersForNewStream()
        currentAttachBeganAt = nil
    }

    /// Test seam: mark attach clock as if a secured item just attached.
    @MainActor
    func test_markCurrentAttachBegan(at date: Date = Date()) {
        currentAttachBeganAt = date
    }

    /// Test seam: stall-class early recovery gate (first-byte grace + item status).
    @MainActor
    func test_shouldAttemptEarlyAttachStallRecovery(item: AVPlayerItem, rate: Float) -> Bool {
        shouldAttemptEarlyAttachStallRecovery(item: item, rate: rate)
    }

    /// Test seam: unknown-item first-byte grace SSOT (~15–20 s).
    @MainActor
    var test_earlyAttachFirstByteGraceSeconds: TimeInterval { earlyAttachFirstByteGraceSeconds }

    /// Test seam: remaining first-byte grace from ``currentAttachBeganAt``.
    @MainActor
    func test_remainingEarlyAttachFirstByteGraceSeconds() -> TimeInterval {
        remainingEarlyAttachFirstByteGraceSeconds()
    }

    /// Test seam: safety-net delay (first-byte for unknown; loading grace for ready-but-silent).
    @MainActor
    func test_nextStartupSafetyNetDelaySeconds() -> TimeInterval {
        nextStartupSafetyNetDelaySeconds()
    }

    /// Test seam: safety-net recreate admission (unknown within first-byte grace is refused).
    @MainActor
    func test_shouldStartupSafetyNetRecreate(item: AVPlayerItem?, rate: Float) -> Bool {
        shouldStartupSafetyNetRecreate(item: item, rate: rate)
    }

    /// Test seam: stale-Connecting Play predicate.
    @MainActor
    func test_isConnectingAttachStale() -> Bool {
        isConnectingAttachStale()
    }

    /// Test seam: reset stale-Connecting Play nudge count.
    @MainActor
    func test_resetStaleConnectingPlayNudgeCount() {
        test_staleConnectingPlayNudgeCount = 0
    }

    /// Test seam: early-window recovery admission (increments budget when it returns true).
    @MainActor
    @discardableResult
    func test_attemptEarlyWindowTransientRecovery(
        reason: String,
        allowWhileDeferringFirstPlayKick: Bool
    ) async -> Bool {
        // Under UITestMode there is usually no real item to recreate; we still exercise the
        // budget / intent / teardown gates. recreatePlayerItem no-ops without a URL asset.
        await attemptEarlyWindowTransientRecovery(
            reason: reason,
            allowWhileDeferringFirstPlayKick: allowWhileDeferringFirstPlayKick
        )
    }
    #endif
}
