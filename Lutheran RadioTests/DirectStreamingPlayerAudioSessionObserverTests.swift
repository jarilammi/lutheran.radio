//
//  DirectStreamingPlayerAudioSessionObserverTests.swift
//  Lutheran RadioTests
//
//  Created by Jari Lammi on 25.12.2026.
//
//  Interruption and route-change observer coverage for the streaming engine.
//
//  Protects:
//  - Interruption began while playing pauses the engine without sticky `.userPaused`
//  - Interruption ended with `.shouldResume` resumes exactly once (engine owns resume)
//  - Interruption ended without `.shouldResume` stays paused
//  - User pause before the interruption never resumes
//  - `.oldDeviceUnavailable` while playing pauses
//  - `.newDeviceAvailable` and `.categoryChange` while playing keep playing
//
//  UITestMode never starts AVPlayer, so these tests use the DEBUG audible seam
//  ``DirectStreamingPlayer/test_prepareAudioSessionObserversAsPlaying()`` and post
//  real `AVAudioSession` notifications. They do not open a stream.
//
//  - SeeAlso: ``DirectStreamingPlayer/setupAudioSessionObservers()``,
//    ``ViewController/handleInterruption(_:)``,
//    ``SharedPlayerManager/invalidateSleepTimerFadeKeepingDeadline()``,
//    CODING_AGENT.md (Test Execution Patience and Fast, Reliable Test Patterns).
//

import XCTest
import AVFoundation
@testable import Lutheran_Radio
import WidgetSurface

@MainActor
final class DirectStreamingPlayerAudioSessionObserverTests: XCTestCase {

    private var host: ViewController?

    override func setUp() async throws {
        try await super.setUp()
        sanitizeLiveActivityLocalState()
        DirectStreamingPlayer.shared.test_resetAudioSessionObserverProbe()
        await SharedPlayerManager.shared.cancelSleepTimer(
            restorePlaybackIntent: false,
            notifyStateChange: false
        )
        await SharedPlayerManager.shared.setUserIntentToPlay()
        await SharedPlayerManager.shared.setPlaying()
    }

    override func tearDown() async throws {
        if let host {
            NotificationCenter.default.removeObserver(host)
        }
        host = nil
        DirectStreamingPlayer.shared.test_resetAudioSessionObserverProbe()
        await SharedPlayerManager.shared.cancelSleepTimer(
            restorePlaybackIntent: false,
            notifyStateChange: false
        )
        sanitizeLiveActivityLocalState()
        try await super.tearDown()
    }

    /// Protects: interruption began while playing pauses the engine and does not
    /// sticky-lock `.userPaused`. Visual stays `.playing` so a later `.shouldResume`
    /// and a sleep-timer countdown can still proceed.
    func testInterruptionBeganWhilePlayingPausesWithoutUserPause() async {
        let player = DirectStreamingPlayer.shared
        player.test_prepareAudioSessionObserversAsPlaying()

        postInterruptionBegan()
        let paused = await waitUntil {
            player.test_audioSessionObserverTreatsEngineAsPlaying == false
        }
        XCTAssertTrue(paused, "Interruption began must pause the audible engine")

        let visual = await SharedPlayerManager.shared.currentVisualState
        let intent = await SharedPlayerManager.shared.currentPlaybackIntent
        XCTAssertNotEqual(visual, .userPaused)
        XCTAssertNotEqual(intent, .userPaused)
        XCTAssertEqual(visual, .playing)
        XCTAssertEqual(player.test_audioSessionInterruptionResumeCount, 0)
    }

    /// Protects: ended with `.shouldResume` resumes once. Host interruption handling
    /// is installed so a leftover `SharedPlayerManager.play()` would cancel the
    /// sleep-timer deadline; the engine resume path must keep that deadline.
    func testInterruptionEndedWithShouldResumeResumesOnceAndKeepsSleepTimer() async {
        let player = DirectStreamingPlayer.shared
        player.test_prepareAudioSessionObserversAsPlaying()
        installHostInterruptionObserver()

        let scheduled = await SharedPlayerManager.shared.setSleepTimer(duration: 120)
        XCTAssertEqual(scheduled, 120)
        let timerIsSet = await SharedPlayerManager.shared.isSleepTimerArmed
        XCTAssertTrue(timerIsSet)

        postInterruptionBegan()
        let paused = await waitUntil {
            player.test_audioSessionObserverTreatsEngineAsPlaying == false
        }
        XCTAssertTrue(paused)

        postInterruptionEnded(shouldResume: true)
        let resumed = await waitUntil(timeoutMs: 1_500) {
            player.test_audioSessionInterruptionResumeCount == 1
                && player.test_audioSessionObserverTreatsEngineAsPlaying
        }
        XCTAssertTrue(resumed, "Engine must resume once after .shouldResume")
        XCTAssertEqual(player.test_audioSessionInterruptionResumeCount, 1)

        // Give a host play() Task time to run if it were still wired.
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(
            player.test_audioSessionInterruptionResumeCount,
            1,
            "Exactly one resume owner"
        )
        let timerStillSet = await SharedPlayerManager.shared.isSleepTimerArmed
        XCTAssertTrue(
            timerStillSet,
            "Host SharedPlayerManager.play() would cancel the sleep-timer deadline"
        )
        let visual = await SharedPlayerManager.shared.currentVisualState
        XCTAssertEqual(visual, .playing)
        XCTAssertNotEqual(visual, .userPaused)
    }

    /// Protects: ended without `.shouldResume` leaves the engine paused.
    func testInterruptionEndedWithoutShouldResumeStaysPaused() async {
        let player = DirectStreamingPlayer.shared
        player.test_prepareAudioSessionObserversAsPlaying()
        installHostInterruptionObserver()

        postInterruptionBegan()
        let paused = await waitUntil {
            player.test_audioSessionObserverTreatsEngineAsPlaying == false
        }
        XCTAssertTrue(paused)

        postInterruptionEnded(shouldResume: false)
        try? await Task.sleep(for: .milliseconds(250))

        XCTAssertFalse(player.test_audioSessionObserverTreatsEngineAsPlaying)
        XCTAssertEqual(player.test_audioSessionInterruptionResumeCount, 0)
        let visual = await SharedPlayerManager.shared.currentVisualState
        XCTAssertNotEqual(visual, .userPaused)
    }

    /// Protects: a user pause before the interruption is never undone.
    /// `stop()` removes the engine observers; ended `.shouldResume` must not resume.
    func testUserPauseBeforeInterruptionDoesNotResume() async {
        let player = DirectStreamingPlayer.shared
        player.test_prepareAudioSessionObserversAsPlaying()
        installHostInterruptionObserver()

        await SharedPlayerManager.shared.stop()
        XCTAssertNil(player.interruptionObserver)
        XCTAssertNil(player.routeChangeObserver)

        postInterruptionBegan()
        postInterruptionEnded(shouldResume: true)
        try? await Task.sleep(for: .milliseconds(250))

        XCTAssertEqual(player.test_audioSessionInterruptionResumeCount, 0)
        XCTAssertFalse(player.test_audioSessionObserverTreatsEngineAsPlaying)
        let visual = await SharedPlayerManager.shared.currentVisualState
        let intent = await SharedPlayerManager.shared.currentPlaybackIntent
        XCTAssertEqual(visual, .userPaused)
        XCTAssertEqual(intent, .userPaused)
    }

    /// Protects: unplugging headphones / losing the output route pauses while playing.
    func testOldDeviceUnavailableWhilePlayingPauses() async {
        let player = DirectStreamingPlayer.shared
        player.test_prepareAudioSessionObserversAsPlaying()

        postRouteChange(.oldDeviceUnavailable)
        let paused = await waitUntil {
            player.test_audioSessionObserverTreatsEngineAsPlaying == false
        }
        XCTAssertTrue(paused, ".oldDeviceUnavailable must pause the audible engine")

        let visual = await SharedPlayerManager.shared.currentVisualState
        XCTAssertNotEqual(visual, .userPaused)
        XCTAssertEqual(visual, .playing)
    }

    /// Protects: plugging in headphones or AirPlay must not pause playback.
    func testNewDeviceAvailableWhilePlayingKeepsPlaying() async {
        let player = DirectStreamingPlayer.shared
        player.test_prepareAudioSessionObserversAsPlaying()

        postRouteChange(.newDeviceAvailable)
        try? await Task.sleep(for: .milliseconds(250))

        XCTAssertTrue(player.test_audioSessionObserverTreatsEngineAsPlaying)
        let visual = await SharedPlayerManager.shared.currentVisualState
        XCTAssertEqual(visual, .playing)
    }

    /// Protects: a category change must not pause playback.
    func testCategoryChangeWhilePlayingKeepsPlaying() async {
        let player = DirectStreamingPlayer.shared
        player.test_prepareAudioSessionObserversAsPlaying()

        postRouteChange(.categoryChange)
        try? await Task.sleep(for: .milliseconds(250))

        XCTAssertTrue(player.test_audioSessionObserverTreatsEngineAsPlaying)
        let visual = await SharedPlayerManager.shared.currentVisualState
        XCTAssertEqual(visual, .playing)
    }

    // MARK: - Notification helpers

    private func installHostInterruptionObserver() {
        let viewController = ViewController(streamingPlayer: DirectStreamingPlayer.shared)
        viewController.setupInterruptionHandling()
        host = viewController
    }

    private func postInterruptionBegan() {
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
            ]
        )
    }

    private func postInterruptionEnded(shouldResume: Bool) {
        var userInfo: [AnyHashable: Any] = [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue
        ]
        if shouldResume {
            userInfo[AVAudioSessionInterruptionOptionKey] =
                AVAudioSession.InterruptionOptions.shouldResume.rawValue
        } else {
            userInfo[AVAudioSessionInterruptionOptionKey] = UInt(0)
        }
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: userInfo
        )
    }

    private func postRouteChange(_ reason: AVAudioSession.RouteChangeReason) {
        NotificationCenter.default.post(
            name: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [
                AVAudioSessionRouteChangeReasonKey: reason.rawValue
            ]
        )
    }

    private func waitUntil(
        timeoutMs: Int = 1_000,
        _ condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1_000)
        while Date() < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }
}
