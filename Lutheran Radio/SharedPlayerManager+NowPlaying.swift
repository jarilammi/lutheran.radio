//
//  SharedPlayerManager+NowPlaying.swift
//  Lutheran Radio
//
//  Lock screen and Control Center integration using the MediaPlayer framework.
//  Main app target only (no CarPlay entitlement required).
//
//  Next / previous track step ``DirectStreamingPlayer/availableStreams`` through
//  ``RadioPlayerCoordinator/handleAdjacentLanguageSelection(offset:)``. Seek, skip,
//  and rating stay disabled. Core pinning and DNS validation are not in this file.
//
//  Created by Jari Lammi on 3.6.2026.
//

#if LUTHERAN_MAIN_APP
import Foundation
import MediaPlayer
import UIKit
import WidgetSurface

// MARK: - Media surface coordination (Now Playing + Live Activity + optional widgets)

/// Selects how ``SharedPlayerManager/refreshAllMediaSurfaces(liveActivity:widgetRefresh:widgetRefreshImmediate:)``
/// refreshes the Live Activity surface.
///
/// - SeeAlso: ``SharedPlayerManager/refreshAllMediaSurfaces(liveActivity:widgetRefresh:widgetRefreshImmediate:)``,
///   ``RadioLiveActivityManager/startActivity()``, ``RadioLiveActivityManager/updateCurrentActivity()``,
///   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
enum MediaSurfaceLiveActivityMode: Sendable {
    /// Skip Live Activity IPC (Now Playing and optional widget refresh only).
    case none
    /// Push when an activity is already active; no-op when `currentActivity == nil`.
    case updateIfActive
    /// Start when request is eligible, unowned, and no request is in flight; join an
    /// in-flight request; update an already-owned surface (eligible or not); ineligible +
    /// unowned records pending ensure (``setPlaying()`` policy). Never two `Activity.request`.
    case startOrUpdate
}

// MARK: - Media transport command mailbox (Now Playing + Live Activity engine path)

/// Transport verbs that share ``SharedPlayerManager``'s serial media-transport mailbox.
///
/// System Now Playing / Control Center / headset remotes and main-process Live Activity /
/// home / Control ``AudioPlaybackIntent`` execution enqueue through this type so rapid
/// clicks cannot invert direction by
/// sampling `isActivelyPlaying` before a prior verb commits sticky intent / visual state.
///
/// Next and previous track are language steps (`en` / `de` / `fi` / `sv` / `et`), not a
/// playlist. They forward to ``RadioPlayerCoordinator/handleAdjacentLanguageSelection(offset:)``
/// (the keyboard step). They are not a second switch implementation and not a new play entry.
///
/// - SeeAlso: ``SharedPlayerManager/submitMediaTransportCommand(_:)``,
///   ``SharedPlayerManager/submitMediaTransportCommandAndWait(_:)``,
///   ``SharedPlayerManager/performMediaTransportCommand(_:generation:)``,
///   ``RadioPlayerCoordinator/handleAdjacentLanguageSelection(offset:)``,
///   ``PlaybackKeyboardMenu/adjacentStreamIndex(current:offset:count:)``,
///   ``WidgetIntentExecution/executeLiveActivityToggle(plan:)``,
///   docs/Live-Activity-Stacking-and-Media-Surfaces.md
enum MediaTransportCommand: Sendable, Equatable {
    /// Explicit play / resume (``SharedPlayerManager/userRequestedPlay()``).
    case play
    /// User pause (``SharedPlayerManager/stop()`` sticky `.userPaused` + soft silence).
    case pause
    /// System stop command (same engine path as pause for this live stream).
    case stop
    /// Headset / lock-screen toggle: pause when actively playing, otherwise play.
    case togglePlayPause
    /// System next-track: one step forward in ``DirectStreamingPlayer/availableStreams``.
    ///
    /// Wraps (last → first). Offset is ``adjacentLanguageCatalogOffset`` (`+1`).
    case nextLanguage
    /// System previous-track: one step backward in ``DirectStreamingPlayer/availableStreams``.
    ///
    /// Wraps (first → last). Offset is ``adjacentLanguageCatalogOffset`` (`-1`).
    case previousLanguage

    /// Signed catalog step for a language remote, or `nil` for play / pause / stop / toggle.
    ///
    /// Next track is `+1`. Previous track is `-1`. The coordinator applies wrap with
    /// ``PlaybackKeyboardMenu/adjacentStreamIndex(current:offset:count:)``. Handlers must
    /// not reimplement that math.
    ///
    /// - Returns: Catalog offset, or `nil` when this verb does not change language.
    /// - SeeAlso: ``RadioPlayerCoordinator/handleAdjacentLanguageSelection(offset:)``,
    ///   ``PlaybackKeyboardMenu/adjacentStreamIndex(current:offset:count:)``,
    ///   ``DirectStreamingPlayer/availableStreams``
    var adjacentLanguageCatalogOffset: Int? {
        switch self {
        case .nextLanguage:
            return 1
        case .previousLanguage:
            return -1
        case .play, .pause, .stop, .togglePlayPause:
            return nil
        }
    }
}

// MARK: - MainActor-only MediaPlayer wiring (MPRemoteCommandCenter requires main thread)

@MainActor
private enum NowPlayingRemoteCommands {
    static var installed = false

    /// One-time ``MPRemoteCommandCenter`` wiring. Must run on the main actor.
    ///
    /// Enables the transport verbs this live stream supports: play, pause, toggle
    /// play/pause, stop, and next/previous track as language steps. Seek, skip,
    /// rating, and the other unused system commands stay disabled so Control Center,
    /// the Lock Screen, and headsets do not offer dead affordances.
    ///
    /// Next and previous have no app-supplied accessibility title.
    /// ``MPRemoteCommand`` does not expose `localizedTitle` (that property is on
    /// ``MPFeedbackCommand`` only). The system keeps its Next / Previous names.
    /// After a step, VoiceOver uses the existing `switched_to_language` announcement
    /// from ``RadioPlayerCoordinator``.
    ///
    /// - Postcondition: Supported commands are enabled with targets that route to
    ///   ``SharedPlayerManager/submitMediaTransportCommand(_:)`` (serial mailbox →
    ///   ``userRequestedPlay()`` / ``stop()`` / adjacent language). Unsupported
    ///   commands are disabled.
    /// - Note: Handlers return `.success` immediately and only hop onto the actor to
    ///   enqueue work — they never block the remote-command callback thread on network
    ///   or engine completion. Ordering and toggle direction decisions run inside the
    ///   media-transport mailbox.
    /// - SeeAlso: ``SharedPlayerManager/configureNowPlayingControlsIfNeeded()``,
    ///   ``SharedPlayerManager/submitMediaTransportCommand(_:)``,
    ///   ``SharedPlayerManager/updateNowPlayingInfo()``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md
    static func installIfNeeded() {
        guard !installed else { return }
        installed = true

        let center = MPRemoteCommandCenter.shared()

        // Detach any prior targets on the verbs we own, then re-bind.
        [center.playCommand, center.pauseCommand, center.togglePlayPauseCommand, center.stopCommand]
            .forEach { $0.removeTarget(nil) }

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { _ in
            // Enqueue only — mailbox serializes with pause/toggle/LA engine execution.
            Task { await SharedPlayerManager.shared.submitMediaTransportCommand(.play) }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { _ in
            Task { await SharedPlayerManager.shared.submitMediaTransportCommand(.pause) }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { _ in
            // Direction is decided inside the mailbox after prior verbs commit state —
            // never sample `isActivelyPlaying` in this handler (split read/action race).
            Task { await SharedPlayerManager.shared.submitMediaTransportCommand(.togglePlayPause) }
            return .success
        }

        center.stopCommand.isEnabled = true
        center.stopCommand.addTarget { _ in
            Task { await SharedPlayerManager.shared.submitMediaTransportCommand(.stop) }
            return .success
        }

        // Next / previous track step the language catalog. Same mailbox as play/pause
        // so a headset click cannot race a pause that has not committed sticky intent.
        // The coordinator owns wrap and whether audio continues. See
        // ``performMediaTransportCommand(_:generation:)``.
        center.nextTrackCommand.removeTarget(nil)
        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { _ in
            Task { await SharedPlayerManager.shared.submitMediaTransportCommand(.nextLanguage) }
            return .success
        }

        center.previousTrackCommand.removeTarget(nil)
        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { _ in
            Task { await SharedPlayerManager.shared.submitMediaTransportCommand(.previousLanguage) }
            return .success
        }

        // Live radio has no seekable timeline, ratings, or per-item language options.
        // Disable every remaining command so system chrome does not present dead
        // seek/skip/like controls on the Lock Screen, Control Center, or hardware remotes.
        disableUnsupportedRemoteCommands(on: center)
    }

    /// Disables every ``MPRemoteCommandCenter`` command that Lutheran Radio does not
    /// implement for a continuous live stream.
    ///
    /// - Parameter center: The shared remote-command center (main actor only).
    /// - Postcondition: Supported transport remains enabled; all other listed commands
    ///   have `isEnabled == false`.
    private static func disableUnsupportedRemoteCommands(on center: MPRemoteCommandCenter) {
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
            command.removeTarget(nil)
            command.isEnabled = false
        }
    }
}

@MainActor
private enum NowPlayingArtwork {
    static let placeholder: MPMediaItemArtwork? = {
        guard let image = UIImage(named: "radio-placeholder") else { return nil }
        return MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }()
}

extension SharedPlayerManager {
    /// One-time ``MPRemoteCommandCenter`` wiring for Lock Screen, Control Center, and
    /// hardware remotes (main app only).
    ///
    /// Installs play / pause / toggle / stop and next/previous language-step handlers,
    /// and disables every unsupported remote command (seek, skip, rating, language
    /// options, etc.) so system chrome never offers dead transport affordances.
    ///
    /// Handlers enqueue ``MediaTransportCommand`` values on the serial media-transport
    /// mailbox rather than spawning unordered play/stop tasks.
    ///
    /// - Precondition: Main-app ``SharedPlayerManager``; no-op in the widget extension.
    /// - Postcondition: Supported commands enabled; unsupported commands disabled.
    ///   Idempotent after the first successful install for this process.
    /// Installed at process start (``AppDelegate`` after residual NP clear, and again from
    /// ``resetToFactoryDefaultsOnLaunch()``) so headset remotes exist before the first
    /// presentable scene — without calling ``play()``.
    ///
    /// - SeeAlso: ``submitMediaTransportCommand(_:)``, ``updateNowPlayingInfo()``,
    ///   ``userRequestedPlay()``, ``stop()``,
    ///   AppDelegate.application(_:didFinishLaunchingWithOptions:),
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md
    func configureNowPlayingControlsIfNeeded() async {
        guard !isRunningInWidget() else { return }
        guard !remoteCommandsConfigured else { return }
        remoteCommandsConfigured = true
        await MainActor.run {
            NowPlayingRemoteCommands.installIfNeeded()
        }
    }

    /// Enqueues a media transport verb on the serial mailbox and returns after scheduling.
    ///
    /// Now Playing remotes, headset clicks, and main-process Live Activity toggle execution
    /// share this mailbox so interleaved taps cannot invert play/pause direction.
    ///
    /// **Ordering rules**
    /// - **Play / toggle / next language / previous language:** wait for the previous
    ///   enqueued verb to finish, then run only if this submission’s epoch is still
    ///   current (not superseded by a newer submit). Language steps do not preempt:
    ///   a pause submitted first must commit sticky `.userPaused` before the step
    ///   samples intent.
    /// - **Pause / stop:** preempt — cancel the previous chain task and run ``stop()``
    ///   without waiting for an in-flight play to complete. Records
    ///   ``mediaTransportPauseEpoch`` so a play already inside `userRequestedPlay` re-asserts
    ///   sticky pause after it returns (cooperative `Task` cancel alone is not enough).
    /// - **Toggle direction** is sampled only inside ``performMediaTransportCommand(_:generation:)``
    ///   after prior verbs have committed visual/intent (no split read/action across tasks).
    ///
    /// - Parameter command: The transport verb to schedule.
    /// - Important: Does **not** await engine completion — safe for `MPRemoteCommandCenter`
    ///   callbacks that must return `.success` immediately. Use
    ///   ``submitMediaTransportCommandAndWait(_:)`` when the caller must observe completion
    ///   (Live Activity intent execution on the main app).
    /// - SeeAlso: ``MediaTransportCommand``, ``performMediaTransportCommand(_:generation:)``,
    ///   ``WidgetIntentExecution/executeLiveActivityToggle(plan:)``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md
    ///
    /// AGENT NOTE: Keep remote handlers and LA engine execution on this mailbox. Do not
    /// re-introduce unstructured `Task { isActivelyPlaying; stop/play }` in remote targets.
    ///
    /// DEBUG: ``MediaTransportLatencyTimeline`` marks enqueue + execute start/finish so
    /// device QA can measure remote / LA mailbox latency without changing policy.
    func submitMediaTransportCommand(_ command: MediaTransportCommand) {
        mediaTransportEpoch &+= 1
        let epoch = mediaTransportEpoch
        let previous = mediaTransportChain

        if command == .pause || command == .stop {
            mediaTransportPauseEpoch = epoch
        }

        #if DEBUG
        MediaTransportLatencyTimeline.mark(
            .mediaTransportEnqueued,
            detail: "command=\(command) epoch=\(epoch)"
        )
        #endif

        let task: Task<Void, Never>
        switch command {
        case .pause, .stop:
            // Preempt in-flight play/toggle so user pause is not stuck behind security
            // validation or attach. Cancellation is cooperative; pause-epoch repair after
            // a late userRequestedPlay is the hard guarantee that sticky pause wins.
            // After stop, drain the cancelled predecessor so repair (and any late play)
            // finish before this chain task reports idle.
            task = Task {
                previous?.cancel()
                await self.performMediaTransportCommand(command, generation: epoch)
                await previous?.value
            }
        case .play, .togglePlayPause, .nextLanguage, .previousLanguage:
            task = Task {
                await previous?.value
                guard epoch == self.mediaTransportEpoch else { return }
                guard !Task.isCancelled else { return }
                await self.performMediaTransportCommand(command, generation: epoch)
            }
        }
        mediaTransportChain = task
    }

    /// Enqueues a media transport verb and awaits mailbox drain through that verb.
    ///
    /// Used by main-app Live Activity toggle execution so App Intent `perform()` still
    /// observes engine-complete stop / play while sharing remote-command ordering.
    ///
    /// - Parameter command: The transport verb to run.
    /// - SeeAlso: ``submitMediaTransportCommand(_:)``,
    ///   ``WidgetIntentExecution/executeLiveActivityToggle(plan:)``
    func submitMediaTransportCommandAndWait(_ command: MediaTransportCommand) async {
        submitMediaTransportCommand(command)
        await mediaTransportChain?.value
    }

    /// Awaits the current media-transport chain until idle (unit tests and diagnostics).
    ///
    /// - Note: Orphaned play tasks cancelled by pause preemption may still be finishing
    ///   engine work; call sites that need sticky-pause repair should allow a short yield
    ///   or re-read visual state after this returns when testing preemption.
    /// - SeeAlso: ``submitMediaTransportCommand(_:)``
    func waitForMediaTransportIdle() async {
        await mediaTransportChain?.value
    }

    /// Executes one transport verb after mailbox ordering has been applied.
    ///
    /// Toggle samples authoritative actor state only here so a rapid second remote click
    /// cannot pair with a stale pre-mutation read:
    /// - ``isActivelyPlaying`` or ``isConnectingPlayback`` → ``stop()`` (silence or cancel connect)
    /// - ``blocksPlannedPlay`` while thermally stressed → no-op (keep thermal chrome)
    /// - otherwise → ``userRequestedPlay()``
    ///
    /// **Language step (next / previous track).** Forwards
    /// ``MediaTransportCommand/adjacentLanguageCatalogOffset`` to
    /// ``RadioPlayerCoordinator/handleAdjacentLanguageSelection(offset:)``.
    /// That is the keyboard step (⌘] / ⌘[). This method does not pick a stream,
    /// wrap the catalog, or call ``play()`` / ``userRequestedPlay()`` itself.
    ///
    /// Stopped vs playing matches that keyboard step. It is not a new play entry.
    /// An active intent (audible play, sleep-timer countdown, or idle ``.prePlay``
    /// with ``.shouldBePlaying`` before any sticky pause) switches and continues,
    /// so a not-yet-playing session switches and starts. A sticky stop
    /// (``.userPaused``, including the system stop command) switches language and
    /// stays stopped. ``completeStreamSwitch`` resumes only when
    /// ``PlaybackIntent/isActivePlaybackIntent`` was already true, which keeps
    /// the keyboard's sticky-pause preserve.
    ///
    /// Cellular prompting is unchanged. When the step actually starts audio,
    /// ``CellularPermissionManager`` still decides inside
    /// ``ViewController/handleEngineNetworkPathUpdate(isConnected:isExpensive:wasConnected:)``.
    /// This verb does not present a second alert and does not read or write the
    /// ternary preference. Now Playing language and program metadata update on the
    /// same ``completeStreamSwitch`` path as a flag tap (`updateUserDefaultsLanguage`
    /// then ``refreshAllMediaSurfaces``).
    ///
    /// Under ``isRunningInUITestMode`` the coordinator hop is skipped so the suite
    /// does not call ``switchToStream``. DEBUG tests observe the offset through
    /// ``_test_setCaptureAdjacentLanguageOffsets(_:)``.
    ///
    /// - Parameters:
    ///   - command: Verb to apply to the engine / sticky intent path.
    ///   - generation: Submission epoch captured at enqueue time.
    /// - SeeAlso: ``userRequestedPlay()``, ``stop()``, ``isConnectingPlayback``,
    ///   ``MediaTransportCommand``, ``PlayerVisualState/blocksPlannedPlay``,
    ///   ``RadioPlayerCoordinator/handleAdjacentLanguageSelection(offset:)``,
    ///   ``CellularPermissionManager``,
    ///   ``MediaTransportLatencyTimeline`` (DEBUG latency milestones)
    func performMediaTransportCommand(
        _ command: MediaTransportCommand,
        generation: UInt64
    ) async {
        #if DEBUG
        MediaTransportLatencyTimeline.mark(
            .mediaTransportExecuteStarted,
            detail: "command=\(command) epoch=\(generation)"
        )
        #endif

        switch command {
        case .play:
            // Idempotent while Connecting; thermal refuse lives inside userRequestedPlay.
            await userRequestedPlay()
            await reassertStickyPauseIfSupersededByPause(generation: generation)
        case .pause, .stop:
            // stop() clears an in-app Crowded or Resource word. This pause does not
            // emit a status key, and the pill may already be the pause visual.
            await stop()
        case .togglePlayPause:
            if currentVisualState.isActivelyPlaying || isConnectingPlayback {
                await stop()
            } else if currentVisualState.blocksPlannedPlay && Self.isDeviceThermallyStressed() {
                #if DEBUG
                print("[SharedPlayerManager] media-transport toggle refused — thermal gate still active")
                MediaTransportLatencyTimeline.mark(
                    .mediaTransportExecuteFinished,
                    detail: "command=\(command) epoch=\(generation) result=thermalRefuse"
                )
                #endif
                return
            } else {
                await userRequestedPlay()
                await reassertStickyPauseIfSupersededByPause(generation: generation)
            }
        case .nextLanguage, .previousLanguage:
            guard let offset = command.adjacentLanguageCatalogOffset else { break }
            #if DEBUG
            // SAFETY: DEBUG test seam. Appends only while a unit test has armed
            // capture, and only from this actor method. Release builds omit the flag.
            if unsafe Self._test_captureAdjacentLanguageOffsets {
                unsafe Self._test_adjacentLanguageOffsets.append(offset)
            }
            #endif
            // UITestMode must not reach switchToStream / play from a remote verb.
            // The `-UITestMode` check inside ``isRunningInUITestMode`` is present in
            // Release; the XCTest-host fallback is DEBUG-only.
            if Self.isRunningInUITestMode {
                break
            }
            await MainActor.run {
                RadioPlayerCoordinator.inProcessLanguageChromeOwner?
                    .handleAdjacentLanguageSelection(offset: offset)
            }
        }

        #if DEBUG
        MediaTransportLatencyTimeline.mark(
            .mediaTransportExecuteFinished,
            detail: "command=\(command) epoch=\(generation)"
        )
        #endif
    }

    /// If a pause/stop was submitted after `generation` and remains the latest transport
    /// verb, re-run ``stop()`` so a late `userRequestedPlay` cannot clear sticky pause.
    ///
    /// - Parameter generation: Epoch of the play/toggle submission that just finished play.
    /// - Note: Does nothing when a newer play/toggle already advanced ``mediaTransportEpoch``
    ///   past ``mediaTransportPauseEpoch`` (pause was not the latest user intent).
    private func reassertStickyPauseIfSupersededByPause(generation: UInt64) async {
        guard mediaTransportPauseEpoch > generation else { return }
        guard mediaTransportEpoch == mediaTransportPauseEpoch else { return }
        await stop()
    }

    #if DEBUG
    /// Current media-transport submission epoch (unit tests).
    func _test_mediaTransportEpoch() -> UInt64 {
        mediaTransportEpoch
    }

    /// Epoch of the last pause/stop submit (unit tests).
    func _test_mediaTransportPauseEpoch() -> UInt64 {
        mediaTransportPauseEpoch
    }
    #endif
    
    /// Restores parsed widget metadata from the raw ICY stash after soft-pause resume.
    /// ICY servers typically do not resend StreamTitle when the same secured item resumes.
    func rehydrateStreamMetadataFromStashIfNeeded() async {
        guard currentStreamMetadata == nil,
              let raw = nowPlayingStreamMetadata else { return }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        #if DEBUG
        print("[SharedPlayerManager] Rehydrating stream metadata from soft-pause stash")
        #endif

        await didUpdateStreamMetadata(raw)
    }

    /// Called when ICY metadata changes (DirectStreamingPlayer → SharedPlayerManager).
    ///
    /// This is a primary **event-driven** source for Live Activity updates.
    /// The Live Activity push reads the just-mutated in-memory `currentStreamMetadata`
    /// and does not require (or wait for) the widget snapshot write.
    ///
    /// Widget snapshot + liveness writes are preserved (program title is useful in
    /// home widgets) but are a separate concern from the transient LA surface.
    /// Called when ICY metadata (StreamTitle) changes or is rehydrated.
    ///
    /// This is the canonical mutation site for `currentStreamMetadata`.
    /// After the assignment, emits `.metadataDidUpdate` so that any future
    /// observers receive the authoritative parsed program metadata.
    ///
    /// - Parameter metadata: Raw ICY StreamTitle (or nil to clear).
    ///
    /// - Postcondition: `nowPlayingStreamMetadata` and `currentStreamMetadata` reflect
    ///   the (parsed) value. Live Activity, Now Playing, widget snapshot, and refresh
    ///   notified. `.metadataDidUpdate` emitted via the authoritative emitter.
    ///
    /// - SeeAlso: ``emit(_:)``, `PlayerEvent.metadataDidUpdate`,
    ///   `StreamProgramMetadata.from(rawICYMetadata:)`, ``persistStreamMetadataForWidgets()``,
    ///   ``persistHomeWidgetStreamMetadataMirror(_:)``,
    ///   ``restampHomeWidgetProgramMetadataAfterPrivacyGateOpenIfNeeded()``,
    ///   ``RadioLiveActivityManager/updateCurrentActivity()``,
    ///   ``RadioLiveActivityManager/shouldTreatMetadataContentPushAsUncommittedApply(candidate:accepted:)``,
    ///   CODING_AGENT.md, docs/Event-Driven-Refactor-Roadmap.md (Tier 1 metadata emission),
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md (ICY single-owner + home mirror).
    ///
    /// AGENT NOTE: Emission after mutation. This is the **only** SSOT update path for live
    /// program metadata. Engine ICY arrives via ``DirectStreamingPlayer/safeOnMetadataChange``;
    /// host coordinators must not re-call this with the same payload (dual emission). Catalog
    /// stream titles must never enter here — use presentation fallbacks until real ICY arrives.
    /// Clears that bypass this (e.g. language switch stash via `_clearIcyMetadataStash`) emit
    /// nil explicitly when observers require it.
    ///
    /// - Important: Identical raw ICY is a no-op (no second `.metadataDidUpdate`, no second
    ///   surface push) so a miswired dual caller cannot double-fire ActivityKit / Now Playing.
    ///   Privacy→write handoff re-stamps in-memory metadata when home widgets appear later
    ///   (``restampHomeWidgetProgramMetadataAfterPrivacyGateOpenIfNeeded()``) because this
    ///   no-op would otherwise leave the privacy-gated App Group mirror empty forever.
    ///   The Live Activity push is metadata-only when language and visual already match;
    ///   ``RadioLiveActivityManager/updateCurrentActivity()`` may issue one delayed
    ///   same-candidate re-push when owned `content.state.streamMetadata` still lags
    ///   (not a metadata ensure rail; pause/play already carry the title as a passenger).
    func didUpdateStreamMetadata(_ metadata: String?) async {
        guard !isRunningInWidget() else { return }
        guard !WidgetRefreshManager.isSessionTeardownInProgress else { return }

        let parsed = StreamProgramMetadata.from(rawICYMetadata: metadata)
        // Idempotent: same raw stash + same parsed result → skip emit / LA / NP / widget write.
        if nowPlayingStreamMetadata == metadata && currentStreamMetadata == parsed {
            return
        }

        nowPlayingStreamMetadata = metadata
        currentStreamMetadata = parsed

        // Emission *after* the state mutation. Authoritative site for metadata updates.
        emit(.metadataDidUpdate(currentStreamMetadata))

        // Event-driven LA update (decoupled in-memory path).
        // The comparison inside RadioLiveActivityManager ensures we only cross the
        // ActivityKit boundary when title/speaker actually changed. Language + visual
        // stall oracles can treat that ICY-only update as committed while the lock-screen
        // card still shows the prior or empty title; ``updateCurrentActivity()`` then
        // schedules one delayed same-candidate re-push (not a metadata ensure rail).
        await RadioLiveActivityManager.shared.updateCurrentActivity()

        await updateNowPlayingInfo()

        // Persist for home widgets: in-process session snapshot + privacy-gated App Group
        // program-metadata mirror (extension Providers). Intentionally after the LA push so
        // LA responsiveness is not gated on disk I/O. Timeline reload is driven by
        // ``.metadataDidUpdate`` / ``.persistedWidgetStateDidUpdate`` on the Tier 2 path.
        persistStreamMetadataForWidgets()
    }
    
    /// Refreshes the system Now Playing info (MPNowPlayingInfoCenter) for Lock Screen,
    /// Control Center, Siri, and hardware remote controls.
    ///
    /// Delegates title/artist construction to `StreamProgramMetadata.nowPlayingDisplayStrings`
    /// (the single source of truth for this formatting) to guarantee parity of program
    /// titles and speaker attribution with Live Activities and widgets.
    ///
    /// Playback rate and ``MPNowPlayingInfoCenter/playbackState`` are derived from the same
    /// authoritative visual (`currentVisualState.isActivelyPlaying`) so Control Center /
    /// lock transport chrome cannot disagree with Live Activity or dictionary rate while a
    /// session is live. Session teardown and privacy clear set `.stopped` separately via
    /// ``teardownNowPlayingSession()`` / ``clearSystemNowPlayingMetadataSynchronously()``.
    ///
    /// - Precondition: Called only on the main-app `SharedPlayerManager` actor instance.
    /// - Postcondition: `MPNowPlayingInfoCenter.default().nowPlayingInfo` reflects the latest
    ///   title/artist + live rate derived from actor state; `playbackState` is `.playing`
    ///   when actively playing and `.paused` otherwise (not `.stopped` — that is reserved
    ///   for session teardown / privacy clear).
    /// - Note: `MPNowPlayingInfoCenter` coalesces frequent updates.
    /// - SeeAlso: ``didUpdateStreamMetadata(_:)``, ``clearSoftPauseMetadataStashForLanguageChange()``,
    ///   ``teardownNowPlayingSession()``, ``refreshAllMediaSurfaces(liveActivity:widgetRefresh:widgetRefreshImmediate:)``,
    ///   `StreamProgramMetadata.nowPlayingDisplayStrings(fromParsed:rawFallback:stationName:languageName:)`,
    ///   `StreamProgramMetadata.from(rawICYMetadata:)`, `RadioLiveActivityManager`,
    ///   `WidgetDisplayModels.widgetNowPlayingDisplayModel`,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   CODING_AGENT.md (Single Source of Truth Principles).
    ///
    /// AGENT NOTE: The construction of displayTitle / displayArtist was extracted in previous commit
    /// (see StreamProgramMetadata.swift). This method now only supplies context (station, language,
    /// visual playback rate / playbackState) and writes to the Center. Do not re-introduce inline
    /// if/else ladders for program vs. raw vs. station here. Update the SSOT in StreamProgramMetadata
    /// when rules change. Keep `MPNowPlayingInfoPropertyPlaybackRate` and `playbackState` aligned
    /// on every live write; do not leave `playbackState` only on teardown paths.
    func updateNowPlayingInfo() async {
        guard !isRunningInWidget() else { return }
        guard !WidgetRefreshManager.isSessionTeardownInProgress else { return }

        let stationName = String(localized: "lutheran_radio_title", table: "Localizable")
        let isActivelyPlaying = currentVisualState.isActivelyPlaying
        let playbackRate = isActivelyPlaying ? 1.0 : 0.0
        // Align MediaRemote transport state with dictionary rate: `.playing` only when
        // visual is actively playing; otherwise `.paused` while the session remains live.
        // Teardown/privacy clear set `.stopped` + nil info (separate ownership).
        let playbackState: MPNowPlayingPlaybackState = isActivelyPlaying ? .playing : .paused

        let languageCode = Self.preferredWidgetLanguage()
        let languageName = Self.streamForLanguageCode(languageCode).language

        // Use the extracted SSOT so Now Playing, widgets, and Live Activities stay in sync
        // on program titles (e.g. "Psaltaren 34") and speaker attribution.
        let display = StreamProgramMetadata.nowPlayingDisplayStrings(
            fromParsed: currentStreamMetadata,
            rawFallback: nowPlayingStreamMetadata,
            stationName: stationName,
            languageName: languageName
        )

        await MainActor.run {
            var info: [String: Any] = [
                MPMediaItemPropertyTitle: display.title,
                MPMediaItemPropertyArtist: display.artist,
                MPNowPlayingInfoPropertyIsLiveStream: true,
                MPNowPlayingInfoPropertyPlaybackRate: playbackRate,
                MPMediaItemPropertyMediaType: MPMediaType.anyAudio.rawValue
            ]

            if let artwork = NowPlayingArtwork.placeholder {
                info[MPMediaItemPropertyArtwork] = artwork
            }

            let center = MPNowPlayingInfoCenter.default()
            center.nowPlayingInfo = info
            center.playbackState = playbackState
        }
    }

    /// Synchronizes system Now Playing, Live Activity, and optionally home-screen widget
    /// timelines from the current in-memory actor state.
    ///
    /// This is the canonical coordination surface for visual/metadata transitions that
    /// must stay aligned across MPNowPlayingInfoCenter, ActivityKit, and WidgetKit without
    /// duplicating formatter rules or LA start policy at each call site.
    ///
    /// - Parameters:
    ///   - liveActivity: How to refresh the Live Activity. Default ``MediaSurfaceLiveActivityMode/updateIfActive``.
    ///   - widgetRefresh: When `true`, imperatively schedules
    ///     ``WidgetRefreshManager/refreshIfNeeded(visualState:currentLanguage:hasError:immediate:trigger:)``
    ///     with ``WidgetRefreshTrigger/mediaSurface``. Default `false` because mutation paths
    ///     already emit ``PlayerEvent``s consumed by the Tier 2 observer.
    ///   - widgetRefreshImmediate: Urgency when `widgetRefresh` is `true`.
    ///
    /// - Precondition: Main-app ``SharedPlayerManager`` actor only. No-op in the widget extension
    ///   and during session teardown. Under ``SharedPlayerManager/isRunningInUITestMode``, Now Playing
    ///   and Live Activity IPC are skipped; ``widgetRefresh`` may still run (subject to ``WidgetRefreshManager`` gates).
    /// - Postcondition: Requested surfaces reflect ``currentVisualState``, ``currentStreamMetadata``,
    ///   and live playback rate via ``StreamProgramMetadata/nowPlayingDisplayStrings(fromParsed:rawFallback:stationName:languageName:)``.
    ///
    /// - Important: Does **not** replace ``didUpdateStreamMetadata(_:)`` ordering (Live Activity before
    ///   widget persist). Use there only for the shared formatter via ``updateNowPlayingInfo()``.
    /// - Note: Live Activity pushes are diff-suppressed by ``RadioLiveActivityManager/lastPushedContent``;
    ///   redundant calls are cheap. Now Playing coalesces frequent updates at the system layer.
    ///   Prefer `widgetRefresh: false` so home-widget reloads stay on the event path; enable only
    ///   when an explicit imperative widget reload is required alongside NP/LA coordination.
    ///
    /// - SeeAlso: ``updateNowPlayingInfo()``, ``didUpdateStreamMetadata(_:)``, ``setPlaying()``, ``stop()``,
    ///   ``RadioLiveActivityManager/startActivity()``, ``RadioLiveActivityManager/updateCurrentActivity()``,
    ///   ``WidgetRefreshManager/refreshIfNeeded(visualState:currentLanguage:hasError:immediate:trigger:)``,
    ///   ``WidgetRefreshTrigger/mediaSurface``,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md, docs/Widget-Presentation-Dataflow.md,
    ///   docs/Event-Driven-Refactor-Roadmap.md (dual-path inventory),
    ///   CODING_AGENT.md (Single Source of Truth Principles).
    ///
    /// AGENT NOTE: Prefer this wrapper over ad-hoc ``updateNowPlayingInfo()`` + detached
    /// `Task { @MainActor in … updateCurrentActivity() }` pairs at new call sites.
    func refreshAllMediaSurfaces(
        liveActivity: MediaSurfaceLiveActivityMode = .updateIfActive,
        widgetRefresh: Bool = false,
        widgetRefreshImmediate: Bool = false
    ) async {
        guard !isRunningInWidget() else { return }
        guard !WidgetRefreshManager.isSessionTeardownInProgress else { return }

        // Now Playing + Live Activity IPC are skipped under UITestMode (matches ``setPlaying()``
        // isolation). Optional imperative widget refresh remains available for tests that enable
        // the WidgetRefreshManager gate-observation bypass seam.
        #if DEBUG
        let bypassNowPlayingUnderUITest = unsafe Self._test_bypassUITestModeForNowPlayingUpdates
        let allowsNowPlaying = !Self.isRunningInUITestMode || bypassNowPlayingUnderUITest
        #else
        let allowsNowPlaying = !Self.isRunningInUITestMode
        #endif

        if allowsNowPlaying {
            await updateNowPlayingInfo()
            #if DEBUG
            Self._test_recordMediaSurfaceCoordinationStep(.nowPlayingUpdate)
            #endif
        }

        if !Self.isRunningInUITestMode {
            switch liveActivity {
            case .none:
                break
            case .updateIfActive:
                await RadioLiveActivityManager.shared.updateCurrentActivity()
                // Language chrome reconcile: owned ContentState language must track
                // liveActivityLanguageCodeForContentPush (stream-switch destination stamp).
                await RadioLiveActivityManager.shared.ensureAuthoritativeLanguageContentIfNeeded()
                #if DEBUG
                Self._test_recordMediaSurfaceCoordinationStep(.liveActivityUpdate)
                #endif
            case .startOrUpdate:
                // SAFETY: `currentActivity`, in-flight request, and application state are
                // MainActor-isolated. Start consults ``interactiveLiveActivityStartDisposition``:
                // owned → update only (never startActivity end+request); in-flight → join
                // (never a second Activity.request); eligible + unowned → request;
                // ineligible + unowned → pending ensure (no request, no leading end).
                let startDisposition = await MainActor.run {
                    let manager = RadioLiveActivityManager.shared
                    return RadioLiveActivityManager.interactiveLiveActivityStartDisposition(
                        isRequestEligible: RadioLiveActivityManager.isInteractiveLiveActivityRequestEligible(
                            areActivitiesEnabled: RadioLiveActivityManager.areActivitiesEnabledOnThisHost,
                            isApplicationActive: UIApplication.shared.applicationState == .active
                        ),
                        hasOwnedActivity: manager.currentActivity != nil,
                        hasInFlightRequest: manager.hasInFlightInteractiveLiveActivityRequest
                    )
                }
                switch startDisposition {
                case .request:
                    await RadioLiveActivityManager.shared.startActivity()
                    #if DEBUG
                    Self._test_recordMediaSurfaceCoordinationStep(.liveActivityStart)
                    #endif
                case .joinInFlightRequest:
                    // Join the in-flight `Activity.request`; do not count a second start.
                    await RadioLiveActivityManager.shared.startActivity()
                    #if DEBUG
                    Self._test_recordMediaSurfaceCoordinationStep(.liveActivityUpdate)
                    #endif
                case .updateOwned:
                    await RadioLiveActivityManager.shared.updateCurrentActivity()
                    #if DEBUG
                    Self._test_recordMediaSurfaceCoordinationStep(.liveActivityUpdate)
                    #endif
                case .deferPendingEnsure:
                    // ``startActivity()`` records pending ensure without Activity.request / end.
                    await RadioLiveActivityManager.shared.startActivity()
                }
                await RadioLiveActivityManager.shared.ensureAuthoritativeLanguageContentIfNeeded()
            }
        } else if liveActivity != .none {
            #if DEBUG
            Self._test_recordMediaSurfaceCoordinationStep(.liveActivitySkippedUnderTest)
            #endif
        }

        if widgetRefresh {
            // Imperative **mediaSurface** path (opt-in). Default production call sites leave
            // widgetRefresh false so mutation-path reloads stay on the Tier 2 observer.
            let shared = loadSharedState()
            await WidgetRefreshManager.shared.refreshIfNeeded(
                visualState: currentVisualState,
                currentLanguage: shared.currentLanguage,
                hasError: shared.hasError,
                immediate: widgetRefreshImmediate,
                trigger: .mediaSurface
            )
            #if DEBUG
            Self._test_recordMediaSurfaceCoordinationStep(.widgetRefresh)
            #endif
        }
    }

    #if DEBUG
    /// Recorded coordination steps from ``refreshAllMediaSurfaces(liveActivity:widgetRefresh:widgetRefreshImmediate:)``.
    ///
    /// Used by unit tests to assert Now Playing → Live Activity → widget refresh ordering
    /// without ActivityKit IPC under the XCTest host.
    enum MediaSurfaceCoordinationStep: Sendable, Equatable {
        case nowPlayingUpdate
        case liveActivitySkippedUnderTest
        case liveActivityUpdate
        case liveActivityStart
        case widgetRefresh
    }

    /// When `true`, ``refreshAllMediaSurfaces(liveActivity:widgetRefresh:widgetRefreshImmediate:)``
    /// writes to `MPNowPlayingInfoCenter` even under ``isRunningInUITestMode``.
    nonisolated(unsafe) private static var _test_bypassUITestModeForNowPlayingUpdates = false

    nonisolated(unsafe) private static var _test_recordMediaSurfaceCoordinationOrder = false

    nonisolated(unsafe) private static var _test_mediaSurfaceCoordinationStepLog: [MediaSurfaceCoordinationStep] = []

    /// When `true`, next/previous language verbs append ``adjacentLanguageCatalogOffset``
    /// for unit tests. The coordinator hop stays skipped under ``isRunningInUITestMode``.
    ///
    /// - SeeAlso: ``performMediaTransportCommand(_:generation:)``,
    ///   ``MediaTransportCommand/adjacentLanguageCatalogOffset``
    nonisolated(unsafe) private static var _test_captureAdjacentLanguageOffsets = false

    nonisolated(unsafe) private static var _test_adjacentLanguageOffsets: [Int] = []

    /// Starts or stops recording adjacent-language mailbox offsets.
    ///
    /// - Parameter capture: `true` clears the log and records subsequent next/previous verbs.
    /// - SeeAlso: ``_test_adjacentLanguageOffsetLog()``,
    ///   ``performMediaTransportCommand(_:generation:)``
    nonisolated static func _test_setCaptureAdjacentLanguageOffsets(_ capture: Bool) {
        // SAFETY: DEBUG-only test seam. The flag and log are read from the
        // media-transport actor method and from XCTest setUp/tearDown around that work.
        // Release builds omit both.
        unsafe _test_captureAdjacentLanguageOffsets = capture
        if capture {
            unsafe _test_adjacentLanguageOffsets = []
        }
    }

    /// Offsets recorded while adjacent-language capture is armed, in mailbox order.
    nonisolated static func _test_adjacentLanguageOffsetLog() -> [Int] {
        unsafe _test_adjacentLanguageOffsets
    }

    /// Enables Now Playing updates during XCTest runs (no Live Activity IPC).
    nonisolated static func _test_setBypassUITestModeForNowPlayingUpdates(_ bypass: Bool) {
        unsafe _test_bypassUITestModeForNowPlayingUpdates = bypass
    }

    /// Enables append-only recording of media-surface coordination steps.
    nonisolated static func _test_setRecordMediaSurfaceCoordinationOrder(_ record: Bool) {
        unsafe _test_recordMediaSurfaceCoordinationOrder = record
    }

    nonisolated static func _test_clearMediaSurfaceCoordinationOrderLog() {
        unsafe _test_mediaSurfaceCoordinationStepLog = []
    }

    nonisolated static func _test_mediaSurfaceCoordinationOrderLog() -> [MediaSurfaceCoordinationStep] {
        unsafe _test_mediaSurfaceCoordinationStepLog
    }

    private static func _test_recordMediaSurfaceCoordinationStep(_ step: MediaSurfaceCoordinationStep) {
        guard unsafe _test_recordMediaSurfaceCoordinationOrder else { return }
        unsafe _test_mediaSurfaceCoordinationStepLog.append(step)
    }
    #endif

    /// Clears the system Now Playing session (Lock Screen, Control Center, Dynamic Island
    /// media card) and detaches the secured AVPlayer item without blocking cold launch.
    ///
    /// `MPNowPlayingInfoCenter` persists at the OS level across relaunch and reboot unless
    /// explicitly cleared — independent of the memory-only widget/visual policy. Dirty
    /// force-quit / power-off skip ``clearSystemNowPlayingMetadataSynchronously()``; residual
    /// cards are wiped on next process start (``AppDelegate`` launch) and again here during
    /// ``resetToFactoryDefaultsOnLaunch()`` **before** special tuning / ``play()`` re-publish.
    ///
    /// Phase 1 (awaited, lightweight, **always applied** even when re-entrant): nil
    /// `nowPlayingInfo`, stop playback state, cancel pending widget reloads. Metadata clear
    /// is idempotent and must not be skipped solely because phase 2 is already in flight.
    ///
    /// Phase 2 (detached, **skipped when re-entrant**): pause + item detach (+ optional
    /// audio-session deactivation on device only). Returns before phase 2 completes so
    /// factory hygiene stays within MediaRemoteUI’s launch time budget instead of
    /// running synchronous main-thread AVFoundation work during factory reset. First
    /// clip / ``play()`` configure waits on ``DirectStreamingPlayer/audioSessionMutationTail``
    /// for that mutation. SessionCore deactivate of a never-configured session is skipped
    /// (``DirectStreamingPlayer/shouldSkipSessionCoreDeactivate``) so the next
    /// `setCategory(.playback)` is not poisoned with OSStatus -50. First presentable
    /// configure still settles SessionCore before that `setCategory`
    /// (``DirectStreamingPlayer/shouldSettleSessionCoreBeforeFirstPlaybackCategory``).
    /// Engine construction does not activate the session.
    ///
    /// - Precondition: Main-app target only. Call during cold-launch factory reset, privacy
    ///   clear, or process termination — **not** while intentionally backgrounding live playback.
    /// - Postcondition: `nowPlayingInfo == nil`, `playbackState == .stopped`; player detach
    ///   scheduled once (or skipped when re-entrant while phase 2 already scheduled).
    /// - SeeAlso: ``resetToFactoryDefaultsOnLaunch()``, ``clearSystemNowPlayingMetadataSynchronously()``,
    ///   ``SharedPlayerManager/clearAllLocalState()``,
    ///   ``DirectStreamingPlayer/teardownSystemMediaSessionSynchronously()``, `WidgetRefreshManager.isSessionTeardownInProgress`,
    ///   AppDelegate.application(_:didFinishLaunchingWithOptions:),
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   docs/Event-Driven-Refactor-Roadmap.md, CODING_AGENT.md.
    func teardownNowPlayingSession() async {
        guard !isRunningInWidget() else { return }

        // Phase 1 is always applied: residual OS Now Playing must clear even when a concurrent
        // teardown already holds the re-entrancy lock for phase 2 scheduling.
        let shouldSchedulePhase2 = !isTeardownInProgress
        if !shouldSchedulePhase2 {
            #if DEBUG
            print("[SessionTeardown] LOCK held — phase 1 metadata clear only (skip re-entrant phase 2)")
            #endif
            await MainActor.run {
                WidgetRefreshManager.shared.cancelPendingRefresh()
                MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
                MPNowPlayingInfoCenter.default().playbackState = .stopped
            }
            return
        }

        isTeardownInProgress = true
        WidgetRefreshManager.setSessionTeardownInProgress(true)

        #if DEBUG
        print("[SessionTeardown] LOCK — teardownNowPlayingSession phase 1 (MPNowPlayingInfoCenter clear)")
        #endif

        await MainActor.run {
            WidgetRefreshManager.shared.cancelPendingRefresh()
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            MPNowPlayingInfoCenter.default().playbackState = .stopped
        }

        // Release the launch-window gate once metadata is cleared; phase 2 must not block
        // subsequent explicit teardowns (e.g. privacy clear after factory reset in tests).
        isTeardownInProgress = false
        WidgetRefreshManager.setSessionTeardownInProgress(false)

        #if DEBUG
        print("[SessionTeardown] UNLOCK — teardownNowPlayingSession phase 1 complete; phase 2 detached")
        #endif

        // SAFETY: Phase 2 runs in a detached utility task so cold-launch factory reset and
        // privacy clear return immediately after the metadata clear. Awaiting synchronous
        // AVPlayer.replaceCurrentItem + audio-session deactivation on the main actor during
        // launch previously provoked MediaRemoteUI's 0x8BADF00D watchdog (excessive CPU while
        // the system process handles Now Playing teardown). AVPlayer APIs require MainActor;
        // the detached task only hops to MainActor for the minimal pause/nil-item work.
        // Audio-session deactivation is skipped on simulator (shorter watchdog budget).
        let detachPlayerItem = true
        #if targetEnvironment(simulator)
        let deactivateAudioSession = false
        #else
        let deactivateAudioSession = true
        #endif

        Task.detached(priority: .utility) {
            await Self.performDeferredSystemMediaTeardown(
                detachPlayerItem: detachPlayerItem,
                deactivateAudioSession: deactivateAudioSession
            )
        }
    }

    /// Phase 2 of session teardown: minimal AVPlayer detach off the hot launch path.
    ///
    /// - Parameters:
    ///   - detachPlayerItem: When `true`, pauses and nils the current item (no full player replace).
    ///   - deactivateAudioSession: When `true`, deactivates `AVAudioSession` after detach.
    private static func performDeferredSystemMediaTeardown(
        detachPlayerItem: Bool,
        deactivateAudioSession: Bool
    ) async {
        guard detachPlayerItem else { return }

        await MainActor.run {
            DirectStreamingPlayer.shared.teardownSystemMediaSessionSynchronously()
        }

        guard deactivateAudioSession else { return }

        // Audio-session deactivation is skipped on simulator (shorter launch time budget); see
        // ``teardownNowPlayingSession()`` where `deactivateAudioSession` is already `false`.
        // The 500 ms wait may return before SessionCore finishes. Configure still waits
        // on ``audioSessionMutationTail``; the deactivate Task continues after this wait.
        // SessionCore deactivate of a never-configured session is skipped inside
        // ``deactivateAudioSessionAsync()``.
        #if !targetEnvironment(simulator)
        let timeoutNanoseconds: UInt64 = 500_000_000
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = await DirectStreamingPlayer.shared.deactivateAudioSessionAsync()
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            }
            _ = await group.next()
            group.cancelAll()
        }
        #endif

        #if DEBUG
        print("[SessionTeardown] Phase 2 complete — deferred media detach finished")
        #endif
    }

    /// Best-effort synchronous clear of system Now Playing metadata.
    ///
    /// Used when async actor teardown cannot be awaited:
    /// - `applicationWillTerminate` / `sceneDidDisconnect` (process may exit immediately)
    /// - `application(_:didFinishLaunchingWithOptions:)` (earliest process-start wipe of residual
    ///   OS media cards after dirty exit / reboot, before scene attach and cold auto-play)
    ///
    /// The metadata clear is the critical privacy / honesty step; AVPlayer detach is intentionally
    /// omitted here to avoid main-thread MediaRemoteUI watchdog pressure. Full session teardown
    /// (``teardownNowPlayingSession()``) still runs on factory reset before special tuning.
    ///
    /// - Precondition: Caller is on the main actor (UIKit lifecycle entry points).
    /// - Postcondition: `nowPlayingInfo == nil`, `playbackState == .stopped`.
    /// - SeeAlso: ``teardownNowPlayingSession()``, ``resetToFactoryDefaultsOnLaunch()``,
    ///   AppDelegate.application(_:didFinishLaunchingWithOptions:),
    ///   AppDelegate.applicationWillTerminate, SceneDelegate.sceneDidDisconnect,
    ///   docs/Live-Activity-Stacking-and-Media-Surfaces.md,
    ///   docs/Event-Driven-Refactor-Roadmap.md.
    nonisolated static func clearSystemNowPlayingMetadataSynchronously() {
        MainActor.assumeIsolated {
            WidgetRefreshManager.shared.cancelPendingRefresh()
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            MPNowPlayingInfoCenter.default().playbackState = .stopped
        }
    }
}
#endif
