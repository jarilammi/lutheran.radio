//
//  ServiceStatusPresentationTests.swift
//  Lutheran RadioTests
//
//  Created by Jari Lammi on 26.12.2026.
//
//  Presentation mapping, lookup trigger, Play remaining ungated, recovery clear,
//  catalog coverage, and coordinator start/clear wiring for the informational
//  service-status line. Connecting chrome does not start the lookup. Recovery
//  during an in-flight lookup hides the line, and a late result does not
//  restore it. Listener pause hides a shown line. Failure teardown and path
//  loss that still shows the no-internet failure leave it. After path loss,
//  reconnect with the sticky pause in place also leaves a shown line and
//  presents no Stream not available alert. A no-internet
//  update leaves painted failure chrome in place, and the first lookup can
//  still show the extra line. A permanent `status_failed` delivery does not
//  present the stream-unavailable alert, and the lookup can still start from
//  that key. No live DNS and no stream playback.
//
//  The coordinator lookup path uses ``ServiceStatusLookup/shared``. These tests
//  run serialized so one case cannot reset the DEBUG TXT stub while another
//  lookup is in flight. A missing stub would open the live 5 s query.
//
//  - SeeAlso: ``ServiceStatusPresentation``, ``ServiceStatusLookupTrigger``,
//    ``PlayerViewModel``, ``RadioPlayerCoordinator/handleStatusChange(_:reasonKey:)``
//

import Foundation
import Testing
import UIKit
import WidgetSurface
@testable import Lutheran_Radio
@testable import Core

@Suite("Service status presentation", .serialized)
@MainActor
struct ServiceStatusPresentationTests {
    @Test func mappingForEachStateAndNilLeavesFailureUnchanged() {
        let existing = "Failed"
        let unchanged = ServiceStatusPresentation.displayedFailure(
            existingFailureText: existing,
            status: nil
        )
        #expect(unchanged.pill == existing)
        #expect(unchanged.extraLine == nil)
        #expect(ServiceStatusPresentation.localizationKey(for: nil) == nil)
        #expect(ServiceStatusPresentation.line(for: nil) == nil)

        #expect(ServiceStatusPresentation.localizationKey(for: .security) == "service_status_security")
        #expect(ServiceStatusPresentation.localizationKey(for: .outage) == "service_status_outage")
        #expect(ServiceStatusPresentation.localizationKey(for: .closed) == "service_status_closed")

        let security = ServiceStatusPresentation.displayedFailure(
            existingFailureText: existing,
            status: .security
        )
        #expect(security.pill == existing)
        #expect(security.extraLine == String(localized: "service_status_security", table: "Localizable"))
        #expect(
            ServiceStatusPresentation.line(for: .outage)
                == String(localized: "service_status_outage", table: "Localizable")
        )
        #expect(
            ServiceStatusPresentation.line(for: .closed)
                == String(localized: "service_status_closed", table: "Localizable")
        )
    }

    @Test func lookupStartsOnlyAfterVisibleTerminalFailure() {
        #expect(
            ServiceStatusLookupTrigger.shouldStartLookup(
                reasonKey: "status_failed",
                isInInitialRecoveryWindow: false,
                isApplicationActive: true,
                isUITestMode: false,
                visualState: .userPaused
            )
        )
        #expect(
            ServiceStatusLookupTrigger.shouldStartLookup(
                reasonKey: "status_security_failed",
                isInInitialRecoveryWindow: false,
                isApplicationActive: true,
                isUITestMode: false,
                visualState: .securityLocked
            )
        )
        #expect(
            !ServiceStatusLookupTrigger.shouldStartLookup(
                reasonKey: "status_security_failed",
                isInInitialRecoveryWindow: false,
                isApplicationActive: true,
                isUITestMode: false,
                visualState: .prePlay
            )
        )
        #expect(
            !ServiceStatusLookupTrigger.shouldStartLookup(
                reasonKey: "status_check_date_time",
                isInInitialRecoveryWindow: false,
                isApplicationActive: true,
                isUITestMode: false,
                visualState: .prePlay
            )
        )
        #expect(
            ServiceStatusLookupTrigger.shouldStartLookup(
                reasonKey: "status_check_date_time",
                isInInitialRecoveryWindow: false,
                isApplicationActive: true,
                isUITestMode: false,
                visualState: .userPaused
            )
        )
        #expect(
            !ServiceStatusLookupTrigger.shouldStartLookup(
                reasonKey: "status_connecting",
                isInInitialRecoveryWindow: false,
                isApplicationActive: true,
                isUITestMode: false,
                visualState: .userPaused
            )
        )
        #expect(
            !ServiceStatusLookupTrigger.shouldStartLookup(
                reasonKey: "status_playing",
                isInInitialRecoveryWindow: false,
                isApplicationActive: true,
                isUITestMode: false,
                visualState: .playing
            )
        )
        #expect(
            !ServiceStatusLookupTrigger.shouldStartLookup(
                reasonKey: nil,
                isInInitialRecoveryWindow: false,
                isApplicationActive: true,
                isUITestMode: false,
                visualState: .userPaused
            )
        )
        #expect(
            !ServiceStatusLookupTrigger.shouldStartLookup(
                reasonKey: "status_failed",
                isInInitialRecoveryWindow: true,
                isApplicationActive: true,
                isUITestMode: false,
                visualState: .userPaused
            )
        )
        #expect(
            !ServiceStatusLookupTrigger.shouldStartLookup(
                reasonKey: "status_failed",
                isInInitialRecoveryWindow: false,
                isApplicationActive: false,
                isUITestMode: false,
                visualState: .userPaused
            )
        )
        #expect(
            !ServiceStatusLookupTrigger.shouldStartLookup(
                reasonKey: "status_failed",
                isInInitialRecoveryWindow: false,
                isApplicationActive: true,
                isUITestMode: true,
                visualState: .userPaused
            )
        )
        #expect(
            !ServiceStatusLookupTrigger.shouldStartLookup(
                reasonKey: String(localized: "status_failed", table: "Localizable"),
                isInInitialRecoveryWindow: false,
                isApplicationActive: true,
                isUITestMode: false,
                visualState: .userPaused
            )
        )
        #expect(StreamErrorType.permanentFailure.listeningStatusKey == "status_failed")
        #expect(StreamErrorType.securityFailure.listeningStatusKey == "status_security_failed")
        #expect(!ServiceStatusLookupTrigger.isFailureChromeVisible(.prePlay))
        #expect(ServiceStatusLookupTrigger.isFailureChromeVisible(.userPaused))
        #expect(ServiceStatusLookupTrigger.isFailureChromeVisible(.securityLocked))
    }

    @Test func teardownStoppedAndConnectingDoNotClearTheLine() {
        #expect(!ServiceStatusLookupTrigger.shouldClear(reasonKey: "status_stopped", visualState: nil))
        #expect(!ServiceStatusLookupTrigger.shouldClear(reasonKey: "status_connecting", visualState: nil))
        #expect(!ServiceStatusLookupTrigger.shouldClear(reasonKey: nil, visualState: .prePlay))
        #expect(!ServiceStatusLookupTrigger.shouldClear(reasonKey: nil, visualState: .userPaused))
        #expect(ServiceStatusLookupTrigger.shouldClear(reasonKey: "status_playing", visualState: nil))
        #expect(ServiceStatusLookupTrigger.shouldClear(reasonKey: "status_paused", visualState: nil))
        #expect(ServiceStatusLookupTrigger.shouldClear(reasonKey: nil, visualState: .playing))
        #expect(ServiceStatusLookupTrigger.shouldClear(reasonKey: nil, visualState: .cleared))
        #expect(
            ServiceStatusLookupTrigger.terminalReasonKey(for: .permanentFailure) == "status_failed"
        )
        #expect(
            ServiceStatusLookupTrigger.terminalReasonKey(for: .securityFailure)
                == "status_security_failed"
        )
    }

    @Test func playDuringPendingLookupAndAfterClosedUsesNormalPlayPath() {
        let model = PlayerViewModel()
        var playCount = 0
        model.onPlayRequested = { playCount += 1 }
        model.visualState = .userPaused
        let generation = model.beginServiceStatusLookup()
        model.play()
        #expect(playCount == 1)
        model.noteServiceStatus(.closed, generation: generation)
        #expect(model.serviceStatusLine == String(localized: "service_status_closed", table: "Localizable"))
        model.play()
        #expect(playCount == 2)
        #expect(model.statusPresentation.text != model.serviceStatusLine)
    }

    @Test func statusClearsOnRecovery() {
        let model = PlayerViewModel()
        let generation = model.beginServiceStatusLookup()
        model.noteServiceStatus(.outage, generation: generation)
        #expect(model.serviceStatusLine != nil)
        #expect(ServiceStatusLookupTrigger.shouldClear(reasonKey: "status_playing", visualState: nil))
        model.clearServiceStatusLine()
        #expect(model.serviceStatusLine == nil)
        model.noteServiceStatus(.outage, generation: generation)
        #expect(model.serviceStatusLine == nil)
    }

    @Test func catalogKeysCoverEveryLanguage() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Lutheran Radio/Localizable.xcstrings")
        let data = try Data(contentsOf: url)
        let catalog = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let strings = try #require(catalog?["strings"] as? [String: Any])
        let title = try #require(strings["lutheran_radio_title"] as? [String: Any])
        let languages = Set(try #require(title["localizations"] as? [String: Any]).keys)
        #expect(languages.count == 68)
        for key in ["service_status_security", "service_status_outage", "service_status_closed"] {
            let entry = try #require(strings[key] as? [String: Any])
            let localizations = try #require(entry["localizations"] as? [String: Any])
            #expect(Set(localizations.keys) == languages)
            for language in languages {
                let localization = try #require(localizations[language] as? [String: Any])
                let unit = try #require(localization["stringUnit"] as? [String: Any])
                let value = try #require(unit["value"] as? String)
                #expect(!value.isEmpty)
                #expect(unit["state"] as? String == "translated")
            }
        }
        let english = try #require(
            ((strings["service_status_security"] as? [String: Any])?["localizations"] as? [String: Any])?["en"] as? [String: Any]
        )
        let englishUnit = try #require(english["stringUnit"] as? [String: Any])
        #expect(
            englishUnit["value"] as? String
                == "The service is temporarily closed while a security issue is resolved."
        )
    }

    @Test func uiTestModeDoesNotStartLookupFromTerminalStatus() async {
        let (coordinator, _) = makeCoordinatorHost()
        await coordinator.handleStatusChange(.stopped, reasonKey: "status_security_failed")
        #expect(coordinator.test_serviceStatusLookupStartCount == 0)
        #expect(coordinator.pendingServiceStatusFailureReasonKey == "status_security_failed")
    }

    @Test func terminalKeyStartsLookupAndTeardownStoppedDoesNotClearTheLine() async {
        let (coordinator, model) = await makeLookupTestHost()
        await coordinator.handleStatusChange(.stopped, reasonKey: "status_security_failed")
        #expect(coordinator.test_serviceStatusLookupStartCount == 1)
        await coordinator.serviceStatusLookupTask?.value
        #expect(model.serviceStatusLine == String(localized: "service_status_closed", table: "Localizable"))

        await coordinator.handleStatusChange(.stopped, reasonKey: "status_stopped")
        #expect(model.serviceStatusLine == String(localized: "service_status_closed", table: "Localizable"))

        await coordinator.handleStatusChange(.playing, reasonKey: "status_playing")
        #expect(model.serviceStatusLine == nil)
        await ServiceStatusLookup.shared._test_reset()
    }

    @Test func securityLockVisualStartsLookupWithoutAStatusKey() async {
        let (coordinator, model) = await makeLookupTestHost()
        coordinator.hasDrainedVisualChromeReplayPrefix = true
        await coordinator.handleVisualChromePlayerEvent(.visualStateDidChange(.securityLocked))
        #expect(coordinator.test_serviceStatusLookupStartCount == 1)
        await coordinator.serviceStatusLookupTask?.value
        #expect(model.serviceStatusLine == String(localized: "service_status_closed", table: "Localizable"))
        await ServiceStatusLookup.shared._test_reset()
    }

    @Test func streamDidFailStartsLookupWithACatalogKey() async {
        let (coordinator, model) = await makeLookupTestHost()
        coordinator.hasDrainedVisualChromeReplayPrefix = true
        await coordinator.handleVisualChromePlayerEvent(.streamDidFail(.securityFailure))
        #expect(coordinator.test_serviceStatusLookupStartCount == 1)
        await coordinator.serviceStatusLookupTask?.value
        #expect(model.serviceStatusLine != nil)
        await ServiceStatusLookup.shared._test_reset()
    }

    @Test func transientStreamDidFailStartsLookupAfterGreyPause() async {
        let (coordinator, model) = await makeLookupTestHost()
        coordinator.hasDrainedVisualChromeReplayPrefix = true
        if coordinator.streamingPlayer.isInInitialRecoveryWindow {
            await coordinator.handleStatusChange(.stopped, reasonKey: "status_failed")
            #expect(coordinator.test_serviceStatusLookupStartCount == 0)
        }

        await coordinator.handleVisualChromePlayerEvent(.streamDidFail(.transientFailure))
        #expect(coordinator.test_serviceStatusLookupStartCount == 1)
        await coordinator.serviceStatusLookupTask?.value
        #expect(model.serviceStatusLine != nil)
        await ServiceStatusLookup.shared._test_reset()
    }

    /// Protects: a terminal key while chrome is still Connecting does not start
    /// the lookup and does not show the extra line. After the failure chrome is
    /// visible, the remembered key still starts the lookup. Connecting does not
    /// hide a line that is already showing.
    @Test func connectingChromeDoesNotStartLookupUntilFailureIsVisible() async {
        let (coordinator, model) = await makeLookupTestHost()
        await SharedPlayerManager.shared.setVisualState(.prePlay)
        model.visualState = .prePlay
        coordinator.lastAppliedVisualState = .prePlay

        await coordinator.handleStatusChange(.stopped, reasonKey: "status_security_failed")
        #expect(coordinator.test_serviceStatusLookupStartCount == 0)
        #expect(model.serviceStatusLine == nil)
        #expect(model.visualState == .prePlay)
        #expect(coordinator.pendingServiceStatusFailureReasonKey == "status_security_failed")

        await coordinator.handleStatusChange(.stopped, reasonKey: "status_check_date_time")
        #expect(coordinator.test_serviceStatusLookupStartCount == 0)
        #expect(model.serviceStatusLine == nil)

        coordinator.hasDrainedVisualChromeReplayPrefix = true
        await coordinator.handleVisualChromePlayerEvent(.visualStateDidChange(.securityLocked))
        #expect(coordinator.test_serviceStatusLookupStartCount == 1)
        await coordinator.serviceStatusLookupTask?.value
        #expect(model.serviceStatusLine == String(localized: "service_status_closed", table: "Localizable"))
        #expect(model.visualState == .securityLocked)

        await coordinator.handleStatusChange(.playing, reasonKey: "status_connecting")
        #expect(model.serviceStatusLine == String(localized: "service_status_closed", table: "Localizable"))
        await ServiceStatusLookup.shared._test_reset()
    }

    /// Protects: recovery during an in-flight lookup hides the line, and a late
    /// result does not restore it. A later visible failure inside ten minutes
    /// reuses the stored result without a second query.
    @Test func recoveryDuringInFlightLookupDoesNotPaintAndLaterFailureReusesResult() async {
        let (coordinator, model) = await makeLookupTestHost()
        let gate = PresentationProbeGate()
        await ServiceStatusLookup.shared._test_setSystemTXT { _ in
            await gate.markStarted()
            return await gate.waitForRelease()
        }

        await coordinator.handleStatusChange(.stopped, reasonKey: "status_security_failed")
        #expect(coordinator.test_serviceStatusLookupStartCount == 1)
        let inFlight = coordinator.serviceStatusLookupTask
        await gate.waitUntilStarted()
        #expect(model.serviceStatusLine == nil)

        await coordinator.handleStatusChange(.playing, reasonKey: "status_playing")
        #expect(model.serviceStatusLine == nil)

        await gate.release(.secure(records: [["v=1 state=closed"]]))
        await inFlight?.value
        #expect(model.serviceStatusLine == nil)
        #expect(await ServiceStatusLookup.shared.cachedResult() == .closed)
        #expect(await ServiceStatusLookup.shared.testLookupStartCount == 1)

        model.visualState = .userPaused
        coordinator.lastAppliedVisualState = .userPaused
        await SharedPlayerManager.shared.setUserPaused()
        await coordinator.handleStatusChange(.stopped, reasonKey: "status_security_failed")
        #expect(coordinator.test_serviceStatusLookupStartCount == 2)
        await coordinator.serviceStatusLookupTask?.value
        #expect(model.serviceStatusLine == String(localized: "service_status_closed", table: "Localizable"))
        #expect(await ServiceStatusLookup.shared.testLookupStartCount == 1)
        await ServiceStatusLookup.shared._test_reset()
    }

    /// Protects: listener pause hides a shown informational line.
    ///
    /// The pause control does not emit `status_paused`, and `.userPaused` is
    /// also the failure glyph, so ``updateUI(for:)`` cannot hide the line.
    /// ``performExplicitUserPause()`` is the in-app pause, lock-screen pause,
    /// and ``stopPlayback()``. Failure teardown `status_stopped` leaves a
    /// shown line. No live DNS and no stream.
    @Test func listenerPauseHidesTheServiceStatusLine() async {
        let (coordinator, model) = await makeLookupTestHost()
        await showClosedServiceStatusLine(on: coordinator, model: model)

        await coordinator.handleStatusChange(.stopped, reasonKey: "status_stopped")
        #expect(model.serviceStatusLine == String(localized: "service_status_closed", table: "Localizable"))
        #expect(!ServiceStatusLookupTrigger.shouldClear(reasonKey: nil, visualState: .userPaused))

        await coordinator.performExplicitUserPause()
        #expect(model.serviceStatusLine == nil)
        await ServiceStatusLookup.shared._test_reset()
    }

    /// Protects: Siri, widget, Control, Live Activity, and media-transport
    /// pause hide the line through ``SharedPlayerManager/stop()``.
    ///
    /// Those surfaces call `stop()` directly and do not enter
    /// ``performExplicitUserPause()``. No live DNS and no stream.
    @Test func stickyStopHidesTheServiceStatusLine() async {
        let (coordinator, model) = await makeLookupTestHost()
        await showClosedServiceStatusLine(on: coordinator, model: model)

        await SharedPlayerManager.shared.stop()
        #expect(model.serviceStatusLine == nil)
        await ServiceStatusLookup.shared._test_reset()
    }

    /// Protects: a stream-failure stop leaves a shown informational line.
    ///
    /// Item and loading failure call ``markPlaybackStoppedByStreamFailure(_:)``
    /// and then engine `stop()`, not listener ``SharedPlayerManager/stop()``.
    /// No live DNS and no stream.
    @Test func streamFailureStopLeavesTheServiceStatusLine() async {
        let (coordinator, model) = await makeLookupTestHost()
        await showClosedServiceStatusLine(on: coordinator, model: model)

        await SharedPlayerManager.shared.markPlaybackStoppedByStreamFailure(.permanentFailure)
        #expect(model.serviceStatusLine == String(localized: "service_status_closed", table: "Localizable"))

        await coordinator.handleStatusChange(.stopped, reasonKey: "status_stopped")
        #expect(model.serviceStatusLine == String(localized: "service_status_closed", table: "Localizable"))
        await ServiceStatusLookup.shared._test_reset()
    }

    /// Protects: path loss that still shows the no-internet failure keeps the line.
    ///
    /// Path loss uses ``stopPlaybackForNetworkPathLoss()``, not listener
    /// ``performExplicitUserPause()``. A hide on every sticky stop would drop
    /// the line that `status_no_internet` is supposed to keep. The assertion
    /// immediately after the path-loss stop is the keep: a later no-internet
    /// status must not be what puts the line back. No live DNS and no stream.
    @Test func pathLossKeepsTheServiceStatusLineOnNoInternetFailure() async {
        let (coordinator, model) = await makeLookupTestHost()
        await showClosedServiceStatusLine(on: coordinator, model: model)

        await SharedPlayerManager.shared.stopForNetworkPathLoss()
        #expect(model.serviceStatusLine == String(localized: "service_status_closed", table: "Localizable"))
        coordinator.updateUIForNoInternet()
        await coordinator.handleStatusChange(.stopped, reasonKey: "status_no_internet")
        #expect(model.serviceStatusLine == String(localized: "service_status_closed", table: "Localizable"))
        await ServiceStatusLookup.shared._test_reset()
    }

    /// Protects: after path loss, reconnect with the sticky pause in place
    /// leaves a shown informational line and presents no Stream not available
    /// alert.
    ///
    /// Path loss uses ``SharedPlayerManager/stopForNetworkPathLoss()``, which
    /// keeps the line. The engine reconnect decision then refuses automatic
    /// replay because ``SharedPlayerManager/canProceedWithPlayback()`` is
    /// false. A refused replay reports nothing, so `status_paused` does not
    /// hide the line and `status_stream_unavailable` does not open the alert.
    /// Listener pause still hides the line; that stays on
    /// ``listenerPauseHidesTheServiceStatusLine()``. Path loss itself still
    /// keeps the line; that stays on
    /// ``pathLossKeepsTheServiceStatusLineOnNoInternetFailure()``.
    /// The recovery window is closed so a mistaken unavailable status would
    /// present the alert. No live DNS, no stream, and no path monitor.
    @Test func pathLossReconnectKeepsTheServiceStatusLineWhilePaused() async {
        let player = DirectStreamingPlayer.shared
        let previousHasStartedPlaying = player.hasStartedPlaying
        player.hasStartedPlaying = true
        defer {
            player.hasStartedPlaying = previousHasStartedPlaying
        }

        let (coordinator, model) = await makeLookupTestHost()
        var host: ViewController? = ViewController(streamingPlayer: player)
        coordinator.viewController = host
        var presented: UIAlertController?
        coordinator.presentAlert = { presented = $0 }

        await showClosedServiceStatusLine(on: coordinator, model: model)

        await SharedPlayerManager.shared.stopForNetworkPathLoss()
        #expect(model.serviceStatusLine == String(localized: "service_status_closed", table: "Localizable"))

        let canProceed = await SharedPlayerManager.shared.canProceedWithPlayback()
        #expect(!canProceed)
        #expect(!player.hasPermanentError)
        let mayReplay = DirectStreamingPlayer.shouldAttemptAutomaticReplayOnNetworkReconnect(
            validationSucceeded: true,
            playerRate: 0,
            hasPermanentError: player.hasPermanentError,
            canProceedWithPlayback: canProceed
        )
        #expect(!mayReplay)
        if mayReplay {
            // A replay that still called ``play()`` under sticky pause would
            // report `status_paused`, then the reconnect branch would send
            // `status_stream_unavailable`.
            await coordinator.handleStatusChange(.stopped, reasonKey: "status_paused")
            await coordinator.handleStatusChange(.stopped, reasonKey: "status_stream_unavailable")
        }

        #expect(model.serviceStatusLine == String(localized: "service_status_closed", table: "Localizable"))
        #expect(presented == nil)
        #expect(!player.isInInitialRecoveryWindow)

        coordinator.viewController = nil
        coordinator.presentAlert = nil
        host = nil
        await ServiceStatusLookup.shared._test_reset()
    }

    /// Protects: a no-internet update leaves painted failure chrome in place,
    /// and the first lookup can still show the extra line.
    ///
    /// ``updateUIForNoInternet()`` queues main-queue work after the grey pause
    /// is already painted. That work must keep ``PlayerViewModel/visualState``
    /// on the failure the coordinator applied. The finished lookup reads the
    /// same chrome as the lookup start, so the first closed line can appear.
    /// Connecting chrome still does not start the lookup; that stays on
    /// ``connectingChromeDoesNotStartLookupUntilFailureIsVisible()``.
    /// No live DNS and no stream.
    @Test func noInternetFailureKeepsPaintedChromeAndShowsTheFirstLine() async {
        let (coordinator, model) = await makeLookupTestHost()
        #expect(model.visualState == .userPaused)
        #expect(coordinator.lastAppliedVisualState == .userPaused)

        coordinator.updateUIForNoInternet()
        await coordinator.handleStatusChange(.stopped, reasonKey: "status_no_internet")
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
        #expect(model.visualState == .userPaused)
        await coordinator.serviceStatusLookupTask?.value
        #expect(model.serviceStatusLine == String(localized: "service_status_closed", table: "Localizable"))
        await ServiceStatusLookup.shared._test_reset()
    }

    /// Protects: a permanent item or loading failure that delivers the catalog
    /// key `status_failed` does not present `stream_unavailable`. The lookup
    /// can still start from that key after the failure is visible.
    ///
    /// `status_stream_unavailable` still presents the alert, which proves the
    /// presentation hook. The initial recovery window must be closed, or a
    /// suppressed alert would pass without exercising the matcher. Play stays
    /// the normal Play path. No live DNS and no stream.
    @Test func permanentStatusFailedDoesNotPresentStreamUnavailableAlert() async throws {
        let player = DirectStreamingPlayer.shared
        let previousDelegate = player.delegate
        let previousHasStartedPlaying = player.hasStartedPlaying
        player.hasStartedPlaying = true
        defer {
            player.hasStartedPlaying = previousHasStartedPlaying
            player.setDelegate(previousDelegate)
        }

        await ServiceStatusLookup.shared._test_reset()
        await ServiceStatusLookup.shared._test_setSystemTXT { _ in
            .secure(records: [["v=1 state=closed"]])
        }

        var host: ViewController? = ViewController(streamingPlayer: player)
        let coordinator = try #require(host?.radioPlayerCoordinator)
        let model = PlayerViewModel()
        coordinator.viewModel = model
        coordinator.viewController = host
        coordinator.test_allowServiceStatusLookupStartUnderTest = true
        coordinator.test_serviceStatusApplicationActiveOverride = true
        model.visualState = .userPaused
        await SharedPlayerManager.shared.setUserPaused()
        coordinator.lastAppliedVisualState = .userPaused

        var presented: UIAlertController?
        coordinator.presentAlert = { presented = $0 }

        #expect(!player.isInInitialRecoveryWindow)

        await coordinator.handleStatusChange(.stopped, reasonKey: "status_failed")
        #expect(presented == nil)
        #expect(coordinator.test_serviceStatusLookupStartCount == 1)
        await coordinator.serviceStatusLookupTask?.value
        #expect(model.serviceStatusLine == String(localized: "service_status_closed", table: "Localizable"))

        var playCount = 0
        model.onPlayRequested = { playCount += 1 }
        model.play()
        #expect(playCount == 1)

        presented = nil
        await coordinator.handleStatusChange(.stopped, reasonKey: "status_stream_unavailable")
        let alert = try #require(presented)
        #expect(alert.title == String(localized: "stream_unavailable_title", table: "Localizable"))
        #expect(alert.message == String(localized: "stream_unavailable_message", table: "Localizable"))

        coordinator.viewController = nil
        coordinator.presentAlert = nil
        host = nil
        await ServiceStatusLookup.shared._test_reset()
    }

    @Test func becomeActiveRetriesAPendingFailureWithoutStartingOnHealthyLaunch() async {
        let (coordinator, model) = await makeLookupTestHost()
        coordinator.considerServiceStatusLookupAfterBecomingActive()
        #expect(coordinator.test_serviceStatusLookupStartCount == 0)

        coordinator.test_serviceStatusApplicationActiveOverride = false
        await coordinator.handleStatusChange(.stopped, reasonKey: "status_security_failed")
        #expect(coordinator.test_serviceStatusLookupStartCount == 0)
        #expect(coordinator.pendingServiceStatusFailureReasonKey == "status_security_failed")

        coordinator.test_serviceStatusApplicationActiveOverride = true
        coordinator.considerServiceStatusLookupAfterBecomingActive()
        #expect(coordinator.test_serviceStatusLookupStartCount == 1)
        await coordinator.serviceStatusLookupTask?.value
        #expect(model.serviceStatusLine != nil)
        await ServiceStatusLookup.shared._test_reset()
    }

    private func makeCoordinatorHost() -> (RadioPlayerCoordinator, PlayerViewModel) {
        let coordinator = RadioPlayerCoordinator(
            backgroundImageController: BackgroundImageController(),
            streamingPlayer: DirectStreamingPlayer.shared
        )
        let model = PlayerViewModel()
        coordinator.viewModel = model
        return (coordinator, model)
    }

    private func makeLookupTestHost() async -> (RadioPlayerCoordinator, PlayerViewModel) {
        await ServiceStatusLookup.shared._test_reset()
        await ServiceStatusLookup.shared._test_setSystemTXT { _ in
            .secure(records: [["v=1 state=closed"]])
        }
        let (coordinator, model) = makeCoordinatorHost()
        coordinator.test_allowServiceStatusLookupStartUnderTest = true
        coordinator.test_serviceStatusApplicationActiveOverride = true
        model.visualState = .userPaused
        // Visual alone is not enough: leftover `.cleared` intent makes
        // `handleStatusChange` paint privacy-clear chrome and hide the line.
        await SharedPlayerManager.shared.setUserPaused()
        coordinator.lastAppliedVisualState = .userPaused
        return (coordinator, model)
    }

    /// Paints the closed catalog line after a visible security-lock failure.
    private func showClosedServiceStatusLine(
        on coordinator: RadioPlayerCoordinator,
        model: PlayerViewModel
    ) async {
        await coordinator.handleStatusChange(.stopped, reasonKey: "status_security_failed")
        #expect(coordinator.test_serviceStatusLookupStartCount == 1)
        await coordinator.serviceStatusLookupTask?.value
        #expect(model.serviceStatusLine == String(localized: "service_status_closed", table: "Localizable"))
    }
}

/// Holds the shared lookup's injected system query until recovery has hidden the line.
private actor PresentationProbeGate {
    private var started = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<ServiceStatusSystemTXT, Never>?
    private var released: ServiceStatusSystemTXT?

    func markStarted() {
        started = true
        let waiters = startedWaiters
        startedWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { continuation in
            startedWaiters.append(continuation)
        }
    }

    func waitForRelease() async -> ServiceStatusSystemTXT {
        if let released { return released }
        return await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func release(_ value: ServiceStatusSystemTXT) {
        released = value
        releaseContinuation?.resume(returning: value)
        releaseContinuation = nil
    }
}
