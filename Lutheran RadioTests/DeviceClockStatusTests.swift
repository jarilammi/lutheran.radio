//
//  DeviceClockStatusTests.swift
//  Lutheran RadioTests
//
//  Created by Jari Lammi on 6.12.2026.
//
//  The listening screen selects `status_check_date_time` in two cases. The
//  device clock is outside a DNS signature the response Date still accepts.
//  Or an unpinned media leaf was refused inside the certificate transition
//  window because a clock observation latched transition leniency off.
//  Permanent DNS rejection stays `status_security_failed`. Every other
//  transient DNS failure stays `status_no_internet`. Every other certificate
//  refusal stays `status_security_failed`. The grey paused pill shows that
//  one word. No live DNS and no live stream.
//
//  - SeeAlso: ``DirectStreamingPlayer/listeningStatusKey(permanentlyInvalid:deviceClockDisagreesWithSignature:)``,
//    ``DirectStreamingPlayer/certificateRefusalListeningStatusKey(unpinnedLeafRefusedForLatchedTransitionLeniency:)``,
//    ``PlayerViewModel/noteDeviceClockStatus()``,
//    ``<doc:Security-Invariants>`` Invariant 1 and 4
//

import XCTest
import WidgetSurface
@testable import Lutheran_Radio

@MainActor
final class DeviceClockStatusTests: XCTestCase {

    /// Protects: the DNS clock key is selected only for that flag, and the
    /// paused pill shows that word without a new visual state.
    func testListeningScreenSelectsClockStatusOnlyForTheFlag() {
        XCTAssertEqual(
            DirectStreamingPlayer.listeningStatusKey(
                permanentlyInvalid: false,
                deviceClockDisagreesWithSignature: true
            ),
            "status_check_date_time"
        )
        XCTAssertEqual(
            DirectStreamingPlayer.listeningStatusKey(
                permanentlyInvalid: false,
                deviceClockDisagreesWithSignature: false
            ),
            "status_no_internet"
        )
        XCTAssertEqual(
            DirectStreamingPlayer.listeningStatusKey(
                permanentlyInvalid: true,
                deviceClockDisagreesWithSignature: true
            ),
            "status_security_failed"
        )
        XCTAssertEqual(
            DirectStreamingPlayer.listeningStatusKey(
                permanentlyInvalid: true,
                deviceClockDisagreesWithSignature: false
            ),
            "status_security_failed"
        )

        let model = PlayerViewModel()
        model.visualState = .userPaused
        let paused = PlayerVisualState.userPaused.makeStatusPresentation()
        XCTAssertEqual(model.statusPresentation.text, paused.text)

        model.noteDeviceClockStatus()
        let clock = String(localized: "status_check_date_time", table: "Localizable")
        XCTAssertEqual(model.statusPresentation.text, clock)
        XCTAssertNotEqual(model.statusPresentation.text, paused.text)
        XCTAssertEqual(model.statusPresentation.background, paused.background)
        XCTAssertEqual(model.statusPresentation.foreground, paused.foreground)
        XCTAssertEqual(model.statusPresentation.systemImage, paused.systemImage)
        XCTAssertNil(clock.rangeOfCharacter(from: .whitespacesAndNewlines))

        model.visualState = .prePlay
        let connecting = PlayerVisualState.prePlay.makeStatusPresentation()
        XCTAssertEqual(model.statusPresentation.text, connecting.text)

        model.visualState = .playing
        let playing = PlayerVisualState.playing.makeStatusPresentation()
        XCTAssertEqual(model.statusPresentation.text, playing.text)
    }

    /// Protects: the certificate grace-period refusal reuses the clock word.
    /// Every other certificate refusal stays `status_security_failed`. The
    /// grey paused pill shows the word. `.securityLocked` removes it.
    /// No live stream.
    func testCertificateGracePeriodRefusalReusesClockWord() {
        XCTAssertEqual(
            DirectStreamingPlayer.certificateRefusalListeningStatusKey(
                unpinnedLeafRefusedForLatchedTransitionLeniency: true
            ),
            "status_check_date_time"
        )
        XCTAssertEqual(
            DirectStreamingPlayer.certificateRefusalListeningStatusKey(
                unpinnedLeafRefusedForLatchedTransitionLeniency: false
            ),
            "status_security_failed"
        )

        XCTAssertFalse(
            PlayerViewModel.shouldClearDeviceClockStatus(
                reasonKey: "status_check_date_time",
                visualState: nil
            )
        )
        XCTAssertTrue(
            PlayerViewModel.shouldClearDeviceClockStatus(
                reasonKey: "status_security_failed",
                visualState: nil
            )
        )
        XCTAssertFalse(
            PlayerViewModel.shouldClearDeviceClockStatus(
                reasonKey: nil,
                visualState: .userPaused
            )
        )
        XCTAssertTrue(
            PlayerViewModel.shouldClearDeviceClockStatus(
                reasonKey: nil,
                visualState: .securityLocked
            )
        )

        let model = PlayerViewModel()
        model.visualState = .userPaused
        model.noteDeviceClockStatus()
        let clock = String(localized: "status_check_date_time", table: "Localizable")
        let paused = PlayerVisualState.userPaused.makeStatusPresentation()
        XCTAssertEqual(model.statusPresentation.text, clock)
        XCTAssertEqual(model.statusPresentation.background, paused.background)
        XCTAssertEqual(model.statusPresentation.foreground, paused.foreground)
        XCTAssertEqual(model.statusPresentation.systemImage, paused.systemImage)
        XCTAssertNotEqual(model.visualState, .securityLocked)
    }
}
