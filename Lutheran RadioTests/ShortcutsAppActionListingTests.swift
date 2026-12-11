//
//  ShortcutsAppActionListingTests.swift
//  Lutheran RadioTests
//
//  The Shortcuts app lists an action for play, pause, toggle, and play in a
//  chosen language. The language choices are the five streams (en, de, fi, sv, et).
//  Those actions replace `lutheranradio://play`, `pause`, `toggle`, and `switch`.
//  The registered link still accepts only host `open`.
//
//  This file reads the indexed shortcut list and the stream catalog. It does not
//  call `perform()`, start audio, query DNS, or create a Live Activity.
//
//  - SeeAlso: ``LutheranRadioShortcuts``, ``PlayRadioIntent``, ``PauseRadioIntent``,
//    ``ToggleRadioPlaybackIntent``, ``RadioLanguageQuery``,
//    ``IncomingLutheranRadioLinkClassification``, CODING_AGENT.md.
//
//  Created by Jari Lammi on 11.12.2026.
//

import XCTest
@testable import Lutheran_Radio

final class ShortcutsAppActionListingTests: XCTestCase {

    private let appBundle = Bundle(for: PlayerViewModel.self)

    /// Shortcuts indexes these four actions. Play in a language is the same play
    /// intent with its language parameter, not a separate link host.
    func testShortcutsAppListsPlayPauseToggleAndPlayInLanguage() throws {
        let listed = try indexedShortcuts()
        let expected: [(action: String, phrase: String)] = [
            ("PlayRadioIntent", "Play ${applicationName}"),
            ("PauseRadioIntent", "Pause ${applicationName}"),
            ("ToggleRadioPlaybackIntent", "Toggle ${applicationName}"),
            ("PlayRadioIntent", "Play ${applicationName} in ${language}"),
        ]
        for item in expected {
            XCTAssertTrue(
                listed.contains { $0.action == item.action && $0.phrase == item.phrase },
                "Shortcuts is missing \(item.action) (\(item.phrase)). Indexed: \(listed)"
            )
        }

        for host in ["play", "pause", "toggle", "switch"] {
            let url = try XCTUnwrap(URL(string: "lutheranradio://\(host)"))
            XCTAssertEqual(
                IncomingLutheranRadioLinkClassification.classify(url),
                .ignore,
                host
            )
        }
    }

    /// The language picker is the five streams, in catalog order.
    func testPlayInChosenLanguageListsTheFiveStreams() async throws {
        let query = RadioLanguageQuery()
        let all = try await query.allEntities().map(\.id)
        let suggested = try await query.suggestedEntities().map(\.id)
        XCTAssertEqual(all, ["en", "de", "fi", "sv", "et"])
        XCTAssertEqual(suggested, all)
    }

    private func indexedShortcuts() throws -> [(action: String, phrase: String)] {
        let url = appBundle.bundleURL.appendingPathComponent(
            "Metadata.appintents/extract.actionsdata"
        )
        let data = try Data(contentsOf: url)
        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let shortcuts = try XCTUnwrap(root["autoShortcuts"] as? [[String: Any]])
        return try shortcuts.map { shortcut in
            let action = try XCTUnwrap(shortcut["actionIdentifier"] as? String)
            let templates = try XCTUnwrap(shortcut["phraseTemplates"] as? [[String: Any]])
            let phrase = try XCTUnwrap(templates.first?["key"] as? String)
            return (action, phrase)
        }
    }
}
