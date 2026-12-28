//
//  RadioPlayerCoordinator+SleepTimer.swift
//  Lutheran Radio
//
//  Created by Jari Lammi on 25.7.2026.
//
//  Sleep-timer UI glue domain for RadioPlayerCoordinator (mechanical split).
//
//  Owns: SwiftUI dialog settle windows, preset/cancel handlers, local countdown
//  Task + VM remaining sync, SleepTimerNotification observer, interaction window
//  that defers **in-app ViewModel** metadata chrome during modal settle, and the
//  deferred VM re-apply on finish.
//
//  Does not own: timer duration authority or elapsed pause semantics
//  (SharedPlayerManager.setSleepTimer / cancelSleepTimer / applySleepTimerElapsedPause),
//  live ICY SSOT (``SharedPlayerManager/didUpdateStreamMetadata`` via engine
//  ``safeOnMetadataChange`` — never re-entered from this domain), dialog presentation
//  (PlaybackControlsView `.confirmationDialog` + ``SleepTimerPrivacyClearPresentation``),
//  privacy clear (`confirmAndClearLocalState` remains on the main coordinator file),
//  or App Group keys.
//
//  Public/entry surfaces on the same type: wireSleepTimerUIGlue() from
//  wireAndInitialSetup; syncSleepTimerDisplayFromActorIfNeeded from view-appear
//  resurrection; stopLocalSleepTimerDisplay from privacy-clear observer.
//
//  - SeeAlso: ``SharedPlayerManager/setSleepTimer(duration:)``,
//    ``SharedPlayerManager/cancelSleepTimer(restorePlaybackIntent:notifyStateChange:)``,
//    ``SharedPlayerManager/applySleepTimerElapsedPause()``,
//    ``SharedPlayerManager/didUpdateStreamMetadata(_:)``,
//    ``DirectStreamingPlayer/safeOnMetadataChange(metadata:)``,
//    ``SleepTimerNotification``, ``PlayerViewModel``, `PlaybackControlsView`,
//    ``SleepTimerPrivacyClearPresentation``,
//    docs/Live-Activity-Stacking-and-Media-Surfaces.md,
//    CODING_AGENT.md (Single Source of Truth Principles).
//

import UIKit
import WidgetSurface

extension RadioPlayerCoordinator {

    // MARK: - Sleep timer UI glue
    //
    // Presentation: sole surface is SwiftUI `.confirmationDialog` in PlaybackControlsView
    // (15/30/45/60 presets + conditional Cancel + always-present Clear local state).
    // Choices arrive via PlayerViewModel action closures into the handle* methods below.
    //
    // This domain owns settle timing, interaction flags, local countdown Task, VM sync,
    // and SharedPlayerManager set/cancel calls. SPM remains the timer authority.

    /// Wires sleep-timer VM action closures and the `SleepTimerNotification` observer.
    ///
    /// Called once from ``wireAndInitialSetup()`` after the view model is attached.
    /// Idempotent with respect to observer identity only if setup runs once per coordinator
    /// lifetime (production path); deinit removes the observer by name.
    ///
    /// - SeeAlso: ``handleSleepTimerPresetSelected(minutes:)``,
    ///   ``handleSleepTimerCancelSelected()``, ``sleepTimerStateDidChange(_:)``
    func wireSleepTimerUIGlue() {
        if let vm = viewModel {
            // The SwiftUI .confirmationDialog in PlaybackControlsView calls these;
            // this domain owns preset/cancel + settle + display + SPM set/cancel.
            vm.onSleepTimerPresetSelected = { [weak self] minutes in
                self?.handleSleepTimerPresetSelected(minutes: minutes)
            }
            vm.onSleepTimerCancelSelected = { [weak self] in
                self?.handleSleepTimerCancelSelected()
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sleepTimerStateDidChange(_:)),
            name: SleepTimerNotification.stateDidChange,
            object: nil
        )
    }

    /// Pushes the remaining sleep timer seconds into the VM (if wired).
    ///
    /// Moon glyph and accessibility value on `PlaybackControlsView` observe
    /// `PlayerViewModel.sleepTimerRemaining`.
    ///
    /// - Parameter remaining: Whole seconds remaining, or `nil` when inactive.
    /// - SeeAlso: ``beginLocalSleepTimerDisplay(remaining:)``, ``stopLocalSleepTimerDisplay()``
    @MainActor
    func syncSleepTimerToViewModel(remaining: Int?) {
        viewModel?.sleepTimerRemaining = remaining.map { TimeInterval($0) }
    }

    @MainActor
    func handleSleepTimerPresetSelected(minutes: Int) {
        isSleepTimerInteractionActive = true
        backgroundImageController.cancelDeferredForModalInteraction()

        let totalSeconds = max(1, minutes * 60)
        Task { @MainActor [weak self] in
            guard let self else { return }
            await Task.yield()
            try? await Task.sleep(nanoseconds: Self.sleepTimerDialogSettleNs)
            let confirmed = await SharedPlayerManager.shared.setSleepTimer(
                duration: TimeInterval(totalSeconds)
            )
            guard let confirmed else {
                self.finishSleepTimerInteraction(applyDeferredVisuals: false)
                return
            }
            try? await Task.sleep(nanoseconds: Self.sleepTimerPostScheduleUISettleNs)
            guard !Task.isCancelled else { return }
            self.beginLocalSleepTimerDisplay(remaining: confirmed)
            try? await Task.sleep(nanoseconds: Self.sleepTimerDeferredVisualSettleNs)
            guard !Task.isCancelled else { return }
            self.finishSleepTimerInteraction(applyDeferredVisuals: true)
            self.backgroundImageController.rescheduleDeferredAfterModalIfNeeded()
        }
    }

    @MainActor
    func handleSleepTimerCancelSelected() {
        isSleepTimerInteractionActive = true
        backgroundImageController.cancelDeferredForModalInteraction()

        Task { @MainActor [weak self] in
            guard let self else { return }
            await Task.yield()
            self.stopLocalSleepTimerDisplay()
            await SharedPlayerManager.shared.cancelSleepTimer()
            self.finishSleepTimerInteraction(applyDeferredVisuals: true)
            self.backgroundImageController.rescheduleDeferredAfterModalIfNeeded()
        }
    }

    @MainActor
    private func finishSleepTimerInteraction(applyDeferredVisuals: Bool) {
        isSleepTimerInteractionActive = false
        guard applyDeferredVisuals, let metadata = pendingMetadataVisualRefresh else { return }
        pendingMetadataVisualRefresh = nil
        // In-app VM only: SPM already applied this ICY via ``safeOnMetadataChange``.
        // Do not re-enter ``didUpdateStreamMetadata`` (would dual-emit / re-push surfaces).
        syncMetadataToViewModel(metadata)
    }

    /// Receives broadcasts from SleepTimerNotification when a sleep timer is scheduled,
    /// replaced with a different length, or becomes inactive (elapsed or cancelled).
    ///
    /// - Important: This observer is the **main-app-only** channel that reconciles the
    ///   authoritative `currentVisualState` (from SharedPlayerManager SSOT) into the live
    ///   in-app UI after an internal sleep-timer pause. Widget/Live Activity consumers use
    ///   the persisted snapshot written by `applySleepTimerElapsedPause`; the main app
    ///   does not receive a status callback or actionable Darwin "pause" for this path.
    ///
    /// When the timer elapses:
    /// - `applySleepTimerElapsedPause` forces `currentVisualState = .userPaused` (so
    ///   widgets show paused) while leaving `playbackIntent = .sleepTimer` (non-sticky
    ///   so resurrection logic and clearUserPausedLockIfNeeded can distinguish it).
    /// - Engine-complete ``stopAndWait(reason: .interruption, silent: true)`` then
    ///   audio-session deactivation (effectiveSilent + teardown guard suppress KVO/status
    ///   callbacks). Does not run full session/widget teardown.
    /// - The self-posted Darwin pause is suppressed by `DarwinSelfEchoGuard`.
    /// - Therefore this observer must explicitly pull `currentVisualState` and call
    ///   `updateUI(for:)` so the main app chrome (VM → SwiftUI controls tint/glyph,
    ///   colors, pill) leaves the stale `.playing` (green) state.
    ///
    /// The `lastAppliedVisualState` guard inside `updateUI` makes the call a cheap no-op
    /// on cancel paths where visual state did not change. That early return also leaves
    /// a Crowded or Resource word in place: the word is shown on
    /// ``PlayerVisualState/userPaused``, and
    /// ``PlayerViewModel/shouldClearStationTerminalStatus(reasonKey:visualState:)``
    /// does not treat that visual as a clear. After `updateUI(for:)`, this observer
    /// calls ``clearStationTerminalStatusForExplicitPause()`` so the word does not
    /// survive timer expiry or cancel. The helper no-ops when the key is already nil,
    /// and it posts the paused status once when a word was showing.
    ///
    /// - SeeAlso: ``SharedPlayerManager/applySleepTimerElapsedPause()``,
    ///   ``clearStationTerminalStatusForExplicitPause()``,
    ///   `PlaybackIntent.sleepTimer`, `SleepTimerNotification`,
    ///   `DirectStreamingPlayer.stopAndWait(reason:silent:applyUserPauseVisualLock:)`,
    ///   `handleStatusChange(_:reasonKey:)`, CODING_AGENT.md (Single Source of Truth Principles),
    ///   SharedPlayerManager.swift (resurrection table + applySleepTimerElapsedPause),
    ///   docs/Widget-Presentation-Dataflow.md (Cleanup Invariant).
    ///
    /// - Note: A schedule posts the armed length once.
    ///   ``SleepTimerNotification/countdownSeed(isActive:announcedRemaining:cachedRemaining:)``
    ///   starts the local countdown when the moon is idle, and restarts it when a
    ///   new preset (including ``SetSleepTimerIntent``) arms a different length.
    ///   A duplicate of the same length does not reset the tick. This domain still
    ///   owns decrementing locally; the actor does not post per-second updates.
    @objc func sleepTimerStateDidChange(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let isActive = notification.userInfo?[SleepTimerNotification.Key.isActive] as? Bool ?? false
            if !isActive {
                self.stopLocalSleepTimerDisplay()

                // AGENT NOTE (sleep timer visual SSOT sync):
                // The main-app UI (green playing state) can diverge from the PersistedWidgetState
                // snapshot after sleep fire because the stop is silent and the Darwin pause is
                // intentionally suppressed as a self-echo. We must re-read the actor SSOT here
                // and drive updateUI so the in-app controls, VM, and chrome match .userPaused.
                // Widgets are already correct via the snapshot write + WidgetRefreshManager.
                // This is the designated place for the main-app side effect of timer completion.
                // The explicit-pause clear below drops a capacity word that updateUI leaves
                // in place when chrome is already .userPaused.
                let visualState = await SharedPlayerManager.shared.currentVisualState
                self.updateUI(for: visualState)
                // Capacity words sit on `.userPaused`. `updateUI` returns before its
                // visual clear when that chrome is already applied, so expiry and
                // cancel reuse the explicit-pause helper. A nil key does not announce.
                // The informational service-status line stays: timer end is not
                // listener pause, and a still-visible failure keeps that line.
                self.clearStationTerminalStatusForExplicitPause()
                return
            }
            if let remaining = SleepTimerNotification.countdownSeed(
                isActive: true,
                announcedRemaining: notification.userInfo?[SleepTimerNotification.Key.remainingSeconds] as? Int,
                cachedRemaining: self.cachedSleepTimerRemaining
            ) {
                self.beginLocalSleepTimerDisplay(remaining: remaining)
            }
        }
    }

    /// Seeds or clears local countdown display from actor-held remaining seconds
    /// (e.g. after view appear when a timer may still be running).
    ///
    /// ``SharedPlayerManager/sleepTimerRemainingSeconds`` is the length written
    /// at schedule. The actor does not decrement it. When the actor still has a
    /// timer and a local countdown is already running (`sleepTimerDisplayTask`
    /// and `cachedSleepTimerRemaining` both set), this leaves that countdown
    /// and the view-model remaining in place so a later view appearance or an
    /// open from the lock screen does not restart from the scheduled length.
    /// When no local countdown is running, a positive actor length starts the
    /// display — for example a timer set by ``SetSleepTimerIntent`` before the
    /// UI was wired, or a view model that was recreated. When the actor has no
    /// timer, a leftover local display is cleared even if a countdown is still
    /// running.
    ///
    /// - SeeAlso: ``SharedPlayerManager/sleepTimerRemainingSeconds``,
    ///   ``beginLocalSleepTimerDisplay(remaining:)``, ``stopLocalSleepTimerDisplay()``
    @MainActor
    func syncSleepTimerDisplayFromActorIfNeeded() async {
        let remaining = await SharedPlayerManager.shared.sleepTimerRemainingSeconds
        if let remaining, remaining > 0 {
            // A running countdown already owns the remaining seconds. Re-seeding
            // from the scheduled length would jump the moon's VoiceOver value up.
            if sleepTimerDisplayTask != nil, cachedSleepTimerRemaining != nil {
                return
            }
            beginLocalSleepTimerDisplay(remaining: remaining)
            syncSleepTimerToViewModel(remaining: remaining)
        } else if cachedSleepTimerRemaining != nil {
            stopLocalSleepTimerDisplay()
        }
    }

    @MainActor
    private func beginLocalSleepTimerDisplay(remaining: Int) {
        cachedSleepTimerRemaining = remaining
        // Drive SwiftUI VM countdown (moon glyph + accessibility value observe sleepTimerRemaining).
        syncSleepTimerToViewModel(remaining: remaining)

        sleepTimerDisplayTask?.cancel()
        sleepTimerDisplayTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            var remainingSeconds = self.cachedSleepTimerRemaining ?? 0

            while remainingSeconds > 0, !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }

                remainingSeconds -= 1
                self.cachedSleepTimerRemaining = remainingSeconds > 0 ? remainingSeconds : nil
                // Each tick also writes sleepTimerRemaining so the moon's
                // VoiceOver value follows the countdown.
                self.syncSleepTimerToViewModel(
                    remaining: remainingSeconds > 0 ? remainingSeconds : nil
                )
            }
        }
    }

    /// Cancels the local countdown Task and clears VM remaining.
    ///
    /// Called on timer cancel/elapse, privacy clear observer, and when actor remaining is gone.
    /// Does not call `SharedPlayerManager.cancelSleepTimer` — callers that need actor cancel
    /// do so explicitly (e.g. ``handleSleepTimerCancelSelected()``).
    ///
    /// - SeeAlso: ``beginLocalSleepTimerDisplay(remaining:)``, ``syncSleepTimerToViewModel(remaining:)``
    @MainActor
    func stopLocalSleepTimerDisplay() {
        sleepTimerDisplayTask?.cancel()
        sleepTimerDisplayTask = nil
        cachedSleepTimerRemaining = nil
        syncSleepTimerToViewModel(remaining: nil)
    }
}
