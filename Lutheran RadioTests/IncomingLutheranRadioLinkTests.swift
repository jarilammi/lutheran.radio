//
//  IncomingLutheranRadioLinkTests.swift
//  Lutheran RadioTests
//
//  The registered `lutheranradio://` scheme is unauthenticated. Only host `open`
//  is accepted. `play`, `pause`, `toggle`, `switch`, `widget-action`, and an
//  unknown host are ignored. A `widget-action` query whose action is `open` is
//  not host `open`.
//
//  This file classifies URLs and calls
//  ``IncomingLutheranRadioLinkClassification/routeIncomingLink(_:open:)`` with a
//  counting closure. It does not construct a window, start audio, query DNS, or
//  create a Live Activity. Both scene entry points call that function as their
//  only link handling. The function calls ``classify(_:)`` and runs `open` only
//  for host `open`.
//
//  - SeeAlso: ``IncomingLutheranRadioLinkClassification/routeIncomingLink(_:open:)``,
//    ``SceneDelegate``, ``ViewController/handleOpenFromLiveActivity()``, CODING_AGENT.md.
//
//  Created by Jari Lammi on 11.12.2026.
//

import XCTest
@testable import Lutheran_Radio

final class IncomingLutheranRadioLinkTests: XCTestCase {

    /// Host `open` is the only accepted link. Other hosts do nothing, including
    /// a widget-action whose query action is `open`.
    func testOnlyOpenHostIsAccepted() throws {
        for string in acceptedLinks {
            XCTAssertEqual(
                IncomingLutheranRadioLinkClassification.classify(try link(string)),
                .foregroundOpen,
                string
            )
        }
        for string in ignoredLinks {
            XCTAssertEqual(
                IncomingLutheranRadioLinkClassification.classify(try link(string)),
                .ignore,
                string
            )
        }
    }

    /// Both scene entry points call ``IncomingLutheranRadioLinkClassification/routeIncomingLink(_:open:)``.
    /// `open` runs once for host `open`, including a widget query on that host, and
    /// never for an ignored link. This does not open a window or start audio.
    func testRouteIncomingLinkRunsOpenOnlyForTheOpenHost() throws {
        for string in acceptedLinks {
            try assertRoute(string, opens: 1, disposition: .foregroundOpen)
        }
        for string in ignoredLinks {
            try assertRoute(string, opens: 0, disposition: .ignore)
        }
    }

    private let acceptedLinks = [
        "lutheranradio://open",
        "lutheranradio://open?from=widget",
    ]

    /// Ignored inputs, asserted against both ``classify(_:)`` and the router.
    ///
    /// `lutheranradio://open:443` is absent. Foundation keeps host `open` and
    /// stores 443 as the port, so ``classify(_:)`` already returns foregroundOpen.
    /// Do not change that function to reject the port.
    private let ignoredLinks = [
        "lutheranradio://play",
        "lutheranradio://pause",
        "lutheranradio://toggle",
        "lutheranradio://switch",
        "lutheranradio://widget-action",
        "lutheranradio://unknown",
        "lutheranradio://widget-action?action=open&actionId=1&parameter=en",
        "lutheranradio://switch?language=en",
        "https://example.com/open",
        "lutheranradio:///open",
        "lutheranradio://OPEN",
        "lutheranradio://open.evil.example",
        "lutheranradio://open@play",
    ]

    private func assertRoute(
        _ string: String,
        opens expectedOpens: Int,
        disposition: IncomingLutheranRadioLink,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let url = try link(string)
        XCTAssertEqual(
            IncomingLutheranRadioLinkClassification.classify(url),
            disposition,
            string,
            file: file,
            line: line
        )
        var opens = 0
        IncomingLutheranRadioLinkClassification.routeIncomingLink(url) {
            opens += 1
        }
        XCTAssertEqual(opens, expectedOpens, string, file: file, line: line)
    }

    private func link(_ string: String) throws -> URL {
        try XCTUnwrap(URL(string: string))
    }
}
