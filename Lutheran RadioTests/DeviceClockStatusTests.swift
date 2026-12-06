//
//  DeviceClockStatusTests.swift
//  Lutheran RadioTests
//
//  Created by Jari Lammi on 6.12.2026.
//
//  The listening screen selects `status_check_date_time` only when validation
//  failed because the device clock is outside a signature the response Date
//  still accepts. Permanent rejection stays `status_security_failed`. Every
//  other transient failure stays `status_no_internet`. The grey paused pill
//  shows that one word. No live DNS.
//
//  - SeeAlso: ``DirectStreamingPlayer/listeningStatusKey(permanentlyInvalid:deviceClockDisagreesWithSignature:)``,
//    ``PlayerViewModel/noteDeviceClockStatus()``,
//    ``<doc:Security-Invariants>`` Invariant 1
//

import XCTest
import WidgetSurface
@testable import Lutheran_Radio

@MainActor
final class DeviceClockStatusTests: XCTestCase {

    /// Protects: the clock key is selected only for the flag, and the paused
    /// pill shows that word without a new visual state.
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
}
