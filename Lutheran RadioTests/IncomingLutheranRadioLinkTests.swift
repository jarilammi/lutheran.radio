//
//  IncomingLutheranRadioLinkTests.swift
//  Lutheran RadioTests
//
//  The registered `lutheranradio://` scheme is unauthenticated. Only host `open`
//  is accepted. `play`, `pause`, `toggle`, `switch`, `widget-action`, and an
//  unknown host are ignored. A `widget-action` query whose action is `open` is
//  not host `open`.
//
//  This file classifies URLs only. It does not construct a window, start audio,
//  query DNS, or create a Live Activity. Both scene entry points call
//  ``IncomingLutheranRadioLinkClassification/classify(_:)`` before acting.
//
//  - SeeAlso: ``IncomingLutheranRadioLinkClassification``, ``SceneDelegate``,
//    ``ViewController/handleOpenFromLiveActivity()``, CODING_AGENT.md.
//
//  Created by Jari Lammi on 11.12.2026.
//

import XCTest
@testable import Lutheran_Radio

final class IncomingLutheranRadioLinkTests: XCTestCase {

    /// Host `open` is the only accepted link. Other hosts do nothing, including
    /// a widget-action whose query action is `open`.
    func testOnlyOpenHostIsAccepted() throws {
        XCTAssertEqual(
            IncomingLutheranRadioLinkClassification.classify(try link("lutheranradio://open")),
            .foregroundOpen
        )
        XCTAssertEqual(
            IncomingLutheranRadioLinkClassification.classify(try link("lutheranradio://open?from=widget")),
            .foregroundOpen
        )

        for host in ["play", "pause", "toggle", "switch", "widget-action", "unknown"] {
            let disposition = IncomingLutheranRadioLinkClassification.classify(
                try link("lutheranradio://\(host)")
            )
            XCTAssertEqual(disposition, .ignore, host)
        }

        XCTAssertEqual(
            IncomingLutheranRadioLinkClassification.classify(
                try link("lutheranradio://widget-action?action=open&actionId=1&parameter=en")
            ),
            .ignore
        )
        XCTAssertEqual(
            IncomingLutheranRadioLinkClassification.classify(
                try link("lutheranradio://switch?language=en")
            ),
            .ignore
        )
        XCTAssertEqual(
            IncomingLutheranRadioLinkClassification.classify(try link("https://example.com/open")),
            .ignore
        )
    }

    private func link(_ string: String) throws -> URL {
        try XCTUnwrap(URL(string: string))
    }
}
