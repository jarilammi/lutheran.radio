//
//  SleepTimerIntentTests.swift
//  Lutheran RadioTests
//
//  SetSleepTimerIntent and CancelSleepTimerIntent call the actor sleep-timer
//  methods. The four presets match SleepTimerPreset (the in-app menu). Cancel
//  with no armed countdown returns no dialog and does not throw. A second set
//  replaces the armed length. The schedule notification is what the in-app
//  moon observes.
//
//  The manual delay keeps a 15–60 minute countdown from sleeping on the wall
//  clock. Tear-down cancels the task before restoring that clock.
//
//  - SeeAlso: ``SetSleepTimerIntent``, ``CancelSleepTimerIntent``,
//    ``SleepTimerPreset``, ``SleepTimerNotification/countdownSeed(isActive:announcedRemaining:cachedRemaining:)``,
//    ``SharedPlayerManager/setSleepTimer(duration:)``,
//    CODING_AGENT.md (Test Execution Patience and Fast, Reliable Test Patterns).
//
//  Created by Jari Lammi on 10.11.2026.
//

import XCTest
@testable import Lutheran_Radio

final class SleepTimerIntentTests: XCTestCase {

    private let manager = SharedPlayerManager.shared

    override func setUp() async throws {
        try await super.setUp()
        await prepareSharedPlayerManagerEventTestIsolation(manager: manager)
        await manager._test_resetSleepTimerTiming()
        // Off skips the ramp. The delay below never reaches the deadline during a test.
        await manager._test_setSleepTimerFadeDuration(SleepTimerFadePolicy.offDuration)
        await manager._test_setSleepTimerDelay { _ in
            try await Task.sleep(for: .seconds(86_400))
        }
    }

    override func tearDown() async throws {
        await manager.cancelSleepTimer(restorePlaybackIntent: false, notifyStateChange: false)
        await manager._test_resetSleepTimerTiming()
        await tearDownSharedPlayerManagerEventTestIsolation(manager: manager)
        try await super.tearDown()
    }

    func testEachPresetArmsThatManyMinutes() async throws {
        for preset in SleepTimerPresetAppEnum.allCases {
            let intent = SetSleepTimerIntent(duration: preset)
            _ = try await intent.perform()
            let remaining = await manager.sleepTimerRemainingSeconds
            XCTAssertEqual(
                remaining,
                preset.minutes * 60,
                "\(preset) should arm \(preset.minutes) minutes"
            )
            XCTAssertEqual(preset.minutes, preset.preset.rawValue)
            let armed = await manager.isSleepTimerArmed
            XCTAssertTrue(armed)
        }
    }

    func testAppEnumCasesMatchInAppPickerPresets() {
        XCTAssertEqual(SleepTimerPreset.pickerMinutes, [15, 30, 45, 60])
        XCTAssertEqual(SleepTimerPreset.allCases.count, 4)
        XCTAssertEqual(SleepTimerPresetAppEnum.allCases.count, 4)
        XCTAssertEqual(
            Set(SleepTimerPresetAppEnum.allCases.map(\.preset)),
            Set(SleepTimerPreset.allCases)
        )
        XCTAssertEqual(
            SleepTimerPresetAppEnum.allCases.map(\.minutes).sorted(),
            SleepTimerPreset.pickerMinutes.sorted()
        )
        for preset in SleepTimerPresetAppEnum.allCases {
            XCTAssertEqual(Int(preset.rawValue), preset.minutes)
            let shown = SleepTimerPresetAppEnum.caseDisplayRepresentations[preset]?.title
            XCTAssertEqual(
                shown,
                preset.preset.menuTitleResource,
                "Shortcuts label drifted from the in-app preset title"
            )
            XCTAssertFalse(preset.preset.menuTitle.isEmpty)
        }
        XCTAssertEqual(SetSleepTimerIntent().duration, .thirtyMinutes)
        XCTAssertEqual(SleepTimerPreset.thirty.rawValue, 30)
    }

    func testIntentsRunInTheBackground() {
        XCTAssertFalse(SetSleepTimerIntent.openAppWhenRun)
        XCTAssertFalse(CancelSleepTimerIntent.openAppWhenRun)
        XCTAssertTrue(SetSleepTimerIntent.supportedModes.contains(.background))
        XCTAssertTrue(CancelSleepTimerIntent.supportedModes.contains(.background))
    }

    /// Stopped playback still arms a timer and does not rewrite a user pause.
    ///
    /// ``setSleepTimer(duration:)`` moves `playbackIntent` to `.sleepTimer` only
    /// when the visual is `.playing` or the intent is already active. `.userPaused`
    /// stays `.userPaused`.
    func testSetIntentArmsTimerWhileUserPaused() async throws {
        await manager.updatePlaybackIntent(to: .userPaused)
        let visual = await manager.currentVisualState
        XCTAssertNotEqual(visual, .playing)

        let intent = SetSleepTimerIntent(duration: .fifteenMinutes)
        _ = try await intent.perform()

        let remaining = await manager.sleepTimerRemainingSeconds
        XCTAssertEqual(remaining, 15 * 60)
        let playback = await manager.currentPlaybackIntent
        XCTAssertEqual(playback, .userPaused)
    }

    func testSetIntentPostsCountdownForTheInAppMoon() async throws {
        let posted = expectation(
            forNotification: SleepTimerNotification.stateDidChange,
            object: nil
        ) { notification in
            let active = notification.userInfo?[SleepTimerNotification.Key.isActive] as? Bool
            let remaining = notification.userInfo?[SleepTimerNotification.Key.remainingSeconds] as? Int
            return active == true && remaining == 30 * 60
        }

        _ = try await SetSleepTimerIntent(duration: .thirtyMinutes).perform()
        await fulfillment(of: [posted], timeout: 2)
    }

    func testSettingANewTimerReplacesTheArmedOne() async throws {
        _ = try await SetSleepTimerIntent(duration: .fifteenMinutes).perform()
        let firstRemaining = await manager.sleepTimerRemainingSeconds
        XCTAssertEqual(firstRemaining, 15 * 60)

        _ = try await SetSleepTimerIntent(duration: .sixtyMinutes).perform()
        let replacedRemaining = await manager.sleepTimerRemainingSeconds
        XCTAssertEqual(replacedRemaining, 60 * 60)
        let stillArmed = await manager.isSleepTimerArmed
        XCTAssertTrue(stillArmed)
        XCTAssertEqual(
            SleepTimerNotification.countdownSeed(
                isActive: true,
                announcedRemaining: 60 * 60,
                cachedRemaining: 15 * 60
            ),
            60 * 60,
            "A different armed length must restart the in-app countdown"
        )
    }

    func testCancelIntentClearsAnArmedTimer() async throws {
        _ = try await SetSleepTimerIntent(duration: .fortyFiveMinutes).perform()
        let armedBeforeCancel = await manager.isSleepTimerArmed
        XCTAssertTrue(armedBeforeCancel)
        XCTAssertNotNil(SleepTimerCancelDialog.result(isArmed: true).dialog)
        XCTAssertEqual(
            SleepTimerCancelDialog.cancelledResource,
            LocalizedStringResource(
                "sleep_timer_cancel_timer",
                defaultValue: "Cancel timer",
                table: "Localizable"
            )
        )

        let cleared = expectation(
            forNotification: SleepTimerNotification.stateDidChange,
            object: nil
        ) { notification in
            let active = notification.userInfo?[SleepTimerNotification.Key.isActive] as? Bool
            return active == false
        }

        _ = try await CancelSleepTimerIntent().perform()
        await fulfillment(of: [cleared], timeout: 2)
        let armedAfterCancel = await manager.isSleepTimerArmed
        XCTAssertFalse(armedAfterCancel)
        let remainingAfterCancel = await manager.sleepTimerRemainingSeconds
        XCTAssertNil(remainingAfterCancel)
    }

    func testCancelIntentWithNoTimerLeavesTheSessionUnarmed() async throws {
        let armed = await manager.isSleepTimerArmed
        XCTAssertFalse(armed)
        XCTAssertNil(SleepTimerCancelDialog.result(isArmed: false).dialog)

        _ = try await CancelSleepTimerIntent().perform()
        let stillUnarmed = await manager.isSleepTimerArmed
        XCTAssertFalse(stillUnarmed)
        let remaining = await manager.sleepTimerRemainingSeconds
        XCTAssertNil(remaining)
    }

    func testCountdownSeedIgnoresDuplicatesAndInactivePosts() {
        XCTAssertEqual(
            SleepTimerNotification.countdownSeed(
                isActive: true,
                announcedRemaining: 900,
                cachedRemaining: nil
            ),
            900
        )
        XCTAssertNil(
            SleepTimerNotification.countdownSeed(
                isActive: true,
                announcedRemaining: 1800,
                cachedRemaining: 1800
            )
        )
        XCTAssertNil(
            SleepTimerNotification.countdownSeed(
                isActive: false,
                announcedRemaining: 1800,
                cachedRemaining: 900
            )
        )
    }

    /// Titles and dialogs reuse catalog keys that already exist. A new literal
    /// on `LocalizedStringResource` or `IntentDialog` would add a key.
    func testIntentChromeReusesExistingCatalogKeys() {
        let sheetTitle = LocalizedStringResource(
            "sleep_timer_sheet_title",
            defaultValue: "Sleep timer",
            table: "Localizable"
        )
        let cancelTitle = LocalizedStringResource(
            "sleep_timer_cancel_timer",
            defaultValue: "Cancel timer",
            table: "Localizable"
        )
        XCTAssertEqual(SetSleepTimerIntent.title, sheetTitle)
        XCTAssertEqual(CancelSleepTimerIntent.title, cancelTitle)
        XCTAssertEqual(SleepTimerPresetAppEnum.typeDisplayRepresentation.name, sheetTitle)
        XCTAssertEqual(SetSleepTimerIntent().$duration.title, sheetTitle)
        XCTAssertEqual(SleepTimerSetDialog.fullResource, sheetTitle)
        XCTAssertEqual(SleepTimerCancelDialog.cancelledResource, cancelTitle)
        for preset in SleepTimerPresetAppEnum.allCases {
            XCTAssertEqual(
                SleepTimerSetDialog.supportingResource(for: preset),
                preset.preset.menuTitleResource
            )
        }
    }
}
