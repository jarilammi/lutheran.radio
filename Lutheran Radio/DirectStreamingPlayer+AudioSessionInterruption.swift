//
//  DirectStreamingPlayer+AudioSessionInterruption.swift
//  Lutheran Radio
//
//  Created by Jari Lammi on 24.7.2026.
//
//  AVAudioSession interruption and route-change observers for the streaming engine façade.
//
//  Behavior-preserving domain split from DirectStreamingPlayer.swift.
//  DirectStreamingPlayer remains the public façade; this file owns one domain.
//
//  Ownership vs ViewController host observers:
//  - Engine (this file): rate-truth pause/resume on interruption, and pause when the
//    output route goes away (`.oldDeviceUnavailable`), without sticky
//    PlayerVisualState.userPaused. Uses audible engine truth and visual resurrection
//    gates via SharedPlayerManager. Interruption ended with `.shouldResume` is the
//    sole resume owner: restore unity gain, keep the sleep-timer deadline, and
//    `player?.play()` only while visual state is still `.playing`.
//  - Host (ViewController): stops tuning chrome on interruption began; on interruption
//    ended reconfigures the session. Host must not keep a parallel isPlaying shadow,
//    call sticky stop on interruption/route, or start a second resume through
//    SharedPlayerManager.play().
//
//  Install: ``setupAudioSessionObservers()`` from every engine path that starts audio
//  (`startPlayback`, recovery `play()`, and same-stream `resumeFromSoftPauseIfAvailable`).
//  The call is idempotent. ``stop()`` and deinit remove the observers; a later start
//  installs them again. After a user pause the observers are gone, so an interruption
//  that ends later cannot resume playback.
//
//  AGENT NOTE: Members used across files are `internal` (Swift `private` is
//  file-scoped). Prefer this domain file over re-implementing attach / recovery
//  / catalog logic in call sites.
//
//  - SeeAlso: DirectStreamingPlayer.swift, ViewController handleInterruption/handleRouteChange,
//    CODING_AGENT.md (Single Source of Truth Principles).
//

import Foundation
@unsafe @preconcurrency import AVFoundation

// MARK: - Audio Session Interruption Handling
extension DirectStreamingPlayer {
    /// Sets up AVAudioSession observers for interruptions and route changes.
    ///
    /// Called from the engine start paths (`startPlayback`, recovery `play()`, and
    /// `resumeFromSoftPauseIfAvailable`) so the observers are installed before audio
    /// plays. Idle construction does not install them. The call is idempotent.
    ///
    /// - Note: Uses NotificationCenter for loose coupling.
    /// - SeeAlso: ``removeAudioSessionObservers()``,
    ///   ``startPlayback(context:attachGeneration:)``, ``play()``,
    ///   ``resumeFromSoftPauseIfAvailable()``
    nonisolated func setupAudioSessionObservers() {
        guard interruptionObserver == nil else { return }  // Idempotent
        
        let session = AVAudioSession.sharedInstance()
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            // NEW — only Sendable values cross the boundary
            let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsValue = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            
            Task { @MainActor [weak self, typeValue, optionsValue] in
                let type = AVAudioSession.InterruptionType(rawValue: typeValue ?? 0)
                let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue ?? 0)
                guard let self else { return }
                
                switch type {
                case .began:
                    #if DEBUG
                    print("[DirectStreamingPlayer] [AudioSession] Interruption began")
                    #endif
                    self.isHandlingInterruption = true
                    self.wasPlayingBeforeInterruption = self.isAudibleForAudioSessionObservers()
                    
                    // Drop the sleep-timer ramp so a later step cannot fight the resume.
                    // Leave the current gain in place; the next playback start sets 1.0.
                    // The countdown deadline is unchanged.
                    Task {
                        await SharedPlayerManager.shared.invalidateSleepTimerFadeKeepingDeadline()
                    }

                    if self.wasPlayingBeforeInterruption {
                        self.player?.pause()  // Graceful pause
                        #if DEBUG
                        self.test_audioSessionObserverTreatsEngineAsPlaying = false
                        #endif
                        // Catalog key: "Interruption" is not a Localizable entry and can
                        // reach the status delegate / VoiceOver as raw text.
                        self.safeOnStatusChange(isPlaying: false, reasonKey: "status_paused_call")
                        
                        // Persist paused state for widget — non-blocking
                        Task {
                            await SharedPlayerManager.shared.saveCurrentState()
                        }
                    }
                    
                case .ended:
                    #if DEBUG
                    print("[DirectStreamingPlayer] [AudioSession] Interruption ended — options.contains(.shouldResume): \(options.contains(.shouldResume))")
                    #endif
                    
                    // Reset flags immediately
                    self.isHandlingInterruption = false
                    self.wasPlayingBeforeInterruption = false
                    
                    guard options.contains(.shouldResume) else {
                        #if DEBUG
                        print("[DirectStreamingPlayer] [AudioSession] No .shouldResume — doing nothing")
                        #endif
                        return
                    }
                    
                    // Respect PlayerVisualState resurrection suppression before resuming.
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        
                        await SharedPlayerManager.shared.restoreVisualStateRespectingUserIntent()
                        
                        if case .playing = await SharedPlayerManager.shared.currentVisualState {
                            #if DEBUG
                            print("[DirectStreamingPlayer] ▶ [AudioSession] Resurrection allowed — resuming playback")
                            #endif
                            
                            // Small delay helps AVPlayer settle after interruption
                            try? await Task.sleep(for: .milliseconds(100))

                            // Interruption resume does not enter the play pipeline. Unity
                            // gain here is what keeps a mid-fade phone call from coming
                            // back quietly. System route volume is unchanged.
                            // The sleep-timer deadline stays set: this path does not
                            // call SharedPlayerManager.play().
                            await SharedPlayerManager.shared.restoreUnityPlaybackGainForPlaybackStart()
                            self.player?.play()
                            #if DEBUG
                            self.test_audioSessionObserverTreatsEngineAsPlaying = true
                            self.test_audioSessionInterruptionResumeCount += 1
                            #endif
                            
                            if self.isPlaying {
                                self.safeOnStatusChange(isPlaying: true, reasonKey: "status_playing")
                            }
                            
                            await self.markAsPlaying()
                            
                            // Persist resumed state — non-blocking
                            Task {
                                await SharedPlayerManager.shared.saveCurrentState()
                            }
                        } else {
                            #if DEBUG
                            print("🚫 [AudioSession] Resurrection suppressed — user intent remains .userPaused")
                            #endif
                            self.safeOnStatusChange(isPlaying: false, reasonKey: "status_paused")
                        }
                    }
                    
                default:
                    // Fallback for unknown cases (exhaustive without @unknown)
                    #if DEBUG
                    print("[DirectStreamingPlayer] [AudioSession] Unknown interruption type: \(String(describing: type))")
                    #endif
                    break
                }
            }
        }
        
        // Pause only when the output route goes away. Plugging in headphones, AirPlay
        // connecting, and category changes must not pause playback.
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self, reasonValue] in
                guard let self else { return }
                let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue ?? 0)
                #if DEBUG
                print("[DirectStreamingPlayer] [AudioSession] Route changed — reason=\(String(describing: reason))")
                #endif
                guard reason == .oldDeviceUnavailable else { return }
                // If disconnected during play, pause and notify
                if self.isAudibleForAudioSessionObservers() {
                    self.player?.pause()
                    #if DEBUG
                    self.test_audioSessionObserverTreatsEngineAsPlaying = false
                    #endif
                    self.safeOnStatusChange(isPlaying: false, reasonKey: "status_paused")

                    // Same fade invalidation as an interruption began: the ramp stops,
                    // the deadline stays, and the next start restores unity gain.
                    Task {
                        await SharedPlayerManager.shared.invalidateSleepTimerFadeKeepingDeadline()
                    }
                    
                    // Optional: persist paused state after route change
                    Task {
                        await SharedPlayerManager.shared.saveCurrentState()
                    }
                }
            }
        }
    }

    /// Cleans up observers.
    nonisolated func removeAudioSessionObservers() {
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
            interruptionObserver = nil
        }
        if let observer = routeChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            routeChangeObserver = nil
        }
    }

    /// Audible truth for interruption and route-loss pause.
    ///
    /// Production uses ``isPlaying`` (rate + ready item). UITestMode never starts
    /// AVPlayer, so DEBUG tests set ``test_audioSessionObserverTreatsEngineAsPlaying``.
    @MainActor
    private func isAudibleForAudioSessionObservers() -> Bool {
        #if DEBUG
        if test_audioSessionObserverTreatsEngineAsPlaying {
            return true
        }
        #endif
        return isPlaying
    }

    #if DEBUG
    /// Installs the engine observers and treats the engine as audible for XCTest.
    ///
    /// UITestMode makes `play()` / `startPlayback` no-ops, so tests cannot reach the
    /// production install sites. This seam does not start audio or AVAudioSession.
    @MainActor
    func test_prepareAudioSessionObserversAsPlaying() {
        test_audioSessionObserverTreatsEngineAsPlaying = true
        test_audioSessionInterruptionResumeCount = 0
        setupAudioSessionObservers()
    }

    /// Removes engine observers and clears the DEBUG audible / resume probe.
    @MainActor
    func test_resetAudioSessionObserverProbe() {
        removeAudioSessionObservers()
        test_audioSessionObserverTreatsEngineAsPlaying = false
        test_audioSessionInterruptionResumeCount = 0
        wasPlayingBeforeInterruption = false
        isHandlingInterruption = false
    }
    #endif
}
