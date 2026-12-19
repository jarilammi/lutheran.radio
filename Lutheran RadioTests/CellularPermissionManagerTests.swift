//
//  CellularPermissionManagerTests.swift
//  Lutheran RadioTests
//
//  Created by Jari Lammi on 24.7.2026.
//
//  Protects the cellular data preference SSOT: durable writes use only
//  `cellularDataPermission` (ask / alwaysAllow / sessionAllow). The retired
//  `hasDismissedDataUsageNotification` bool is purge-only: launch deletes it
//  when present, never reads it as a preference, and never dual-writes it.
//
//  - SeeAlso: `CellularPermissionManager`, ViewController expensive-path prompt host.
//

import XCTest
@testable import Lutheran_Radio

/// Ternary cellular preference + retired-key purge contracts.
///
/// Uses `UserDefaults.standard` with save/restore of the two production keys so
/// suite isolation does not depend on injecting a suite into the manager.
@MainActor
final class CellularPermissionManagerTests: XCTestCase {

    /// Production key strings (must match `CellularPermissionManager` private keys).
    private enum Keys {
        static let ternary = "cellularDataPermission"
        static let legacyDismissed = "hasDismissedDataUsageNotification"
    }

    private var savedTernary: Any?
    private var savedLegacy: Any?
    private var hadTernary = false
    private var hadLegacy = false

    override func setUp() async throws {
        try await super.setUp()
        let ud = UserDefaults.standard
        hadTernary = ud.object(forKey: Keys.ternary) != nil
        hadLegacy = ud.object(forKey: Keys.legacyDismissed) != nil
        savedTernary = ud.object(forKey: Keys.ternary)
        savedLegacy = ud.object(forKey: Keys.legacyDismissed)
        clearBothKeys()
    }

    override func tearDown() async throws {
        let ud = UserDefaults.standard
        clearBothKeys()
        if hadTernary {
            ud.set(savedTernary, forKey: Keys.ternary)
        }
        if hadLegacy {
            ud.set(savedLegacy, forKey: Keys.legacyDismissed)
        }
        try await super.tearDown()
    }

    private func clearBothKeys() {
        let ud = UserDefaults.standard
        ud.removeObject(forKey: Keys.ternary)
        ud.removeObject(forKey: Keys.legacyDismissed)
    }

    // MARK: - Retired boolean is purge-only

    /// A leftover true dismissed flag must not seed Always Allow. Missing ternary is `.ask`.
    func testLegacyDismissedTrueWithoutTernaryDefaultsToAskAndRemovesLegacy() {
        let ud = UserDefaults.standard
        ud.set(true, forKey: Keys.legacyDismissed)

        let manager = CellularPermissionManager()

        XCTAssertEqual(manager.currentPermission, .ask)
        XCTAssertNil(ud.object(forKey: Keys.ternary),
                     "Retired dismissed flag must not invent a ternary Always Allow write")
        XCTAssertNil(ud.object(forKey: Keys.legacyDismissed),
                     "Retired dismissed flag must be removed on launch")
    }

    /// A leftover false dismissed flag is also purged. Missing ternary stays `.ask`.
    func testLegacyDismissedFalseWithoutTernaryDefaultsToAskAndRemovesLegacy() {
        let ud = UserDefaults.standard
        ud.set(false, forKey: Keys.legacyDismissed)

        let manager = CellularPermissionManager()

        XCTAssertEqual(manager.currentPermission, .ask)
        XCTAssertNil(ud.object(forKey: Keys.ternary))
        XCTAssertNil(ud.object(forKey: Keys.legacyDismissed),
                     "Retired dismissed flag must be removed even when it is false")
    }

    /// Absent ternary and absent retired key defaults to `.ask` without inventing keys.
    func testNoTernaryAndNoLegacyDefaultsToAsk() {
        let manager = CellularPermissionManager()

        XCTAssertEqual(manager.currentPermission, .ask)
        XCTAssertNil(UserDefaults.standard.object(forKey: Keys.ternary))
        XCTAssertNil(UserDefaults.standard.object(forKey: Keys.legacyDismissed))
    }

    /// Ternary wins; leftover retired bool is cleaned up and does not change the preference.
    func testTernaryAlwaysAllowWinsAndStripsLegacyResidue() {
        let ud = UserDefaults.standard
        ud.set("alwaysAllow", forKey: Keys.ternary)
        ud.set(true, forKey: Keys.legacyDismissed)

        let manager = CellularPermissionManager()

        XCTAssertEqual(manager.currentPermission, .alwaysAllow)
        XCTAssertEqual(ud.string(forKey: Keys.ternary), "alwaysAllow")
        XCTAssertNil(ud.object(forKey: Keys.legacyDismissed),
                     "Retired dismissed residue must be removed once ternary is loaded")
    }

    /// Ternary `.ask` is authoritative even if the retired flag is still true.
    func testTernaryAskWinsOverLegacyTrue() {
        let ud = UserDefaults.standard
        ud.set("ask", forKey: Keys.ternary)
        ud.set(true, forKey: Keys.legacyDismissed)

        let manager = CellularPermissionManager()

        XCTAssertEqual(manager.currentPermission, .ask)
        XCTAssertNil(ud.object(forKey: Keys.legacyDismissed))
    }

    // MARK: - Durable write path is ternary only

    /// `setAlwaysAllow()` must not write the retired pre-ternary bool.
    func testSetAlwaysAllowWritesTernaryOnlyAndDoesNotCreateLegacy() {
        let ud = UserDefaults.standard
        let manager = CellularPermissionManager()

        manager.setAlwaysAllow()

        XCTAssertEqual(manager.currentPermission, .alwaysAllow)
        XCTAssertEqual(ud.string(forKey: Keys.ternary), "alwaysAllow")
        XCTAssertNil(ud.object(forKey: Keys.legacyDismissed),
                     "setAlwaysAllow must not write hasDismissedDataUsageNotification")
    }

    /// If the retired flag is still present when the user chooses Always Allow, remove it.
    func testSetAlwaysAllowRemovesExistingLegacyFlag() {
        let ud = UserDefaults.standard
        ud.set(true, forKey: Keys.legacyDismissed)
        // Seed ternary so init loads Always Allow's sibling `.ask` rather than inventing a write.
        ud.set("ask", forKey: Keys.ternary)

        let manager = CellularPermissionManager()
        XCTAssertEqual(manager.currentPermission, .ask)
        // Init already strips the retired key; re-seed to prove setAlwaysAllow cleans.
        ud.set(true, forKey: Keys.legacyDismissed)

        manager.setAlwaysAllow()

        XCTAssertEqual(ud.string(forKey: Keys.ternary), "alwaysAllow")
        XCTAssertNil(ud.object(forKey: Keys.legacyDismissed))
    }

    func testSetSessionAllowAndSetAskDoNotTouchLegacy() {
        let ud = UserDefaults.standard
        let manager = CellularPermissionManager()

        manager.setSessionAllow()
        XCTAssertEqual(manager.currentPermission, .sessionAllow)
        XCTAssertEqual(ud.string(forKey: Keys.ternary), "sessionAllow")
        XCTAssertNil(ud.object(forKey: Keys.legacyDismissed))

        manager.setAsk()
        XCTAssertEqual(manager.currentPermission, .ask)
        XCTAssertEqual(ud.string(forKey: Keys.ternary), "ask")
        XCTAssertNil(ud.object(forKey: Keys.legacyDismissed))
    }

    // MARK: - Prompt decision (sanity; unchanged semantics)

    func testAlwaysAllowNeverShowsPrompt() {
        UserDefaults.standard.set("alwaysAllow", forKey: Keys.ternary)
        let manager = CellularPermissionManager()

        XCTAssertFalse(manager.shouldShowPrompt(isConnected: true, isExpensive: true))
    }

    func testAskShowsPromptOncePerLaunchOnExpensivePath() {
        UserDefaults.standard.set("ask", forKey: Keys.ternary)
        let manager = CellularPermissionManager()

        XCTAssertTrue(manager.shouldShowPrompt(isConnected: true, isExpensive: true))
        manager.markPromptedThisLaunch()
        XCTAssertFalse(manager.shouldShowPrompt(isConnected: true, isExpensive: true))
    }
}
