//
//  WidgetHomeAndLiveActivityChromeTests.swift
//  WidgetSurfaceTests
//
//  Created by Jari Lammi on 24.7.2026.
//
//  Pure presentation contracts for alternative stream codes, equalizer geometry,
//  metadata slot sizing, and Lock Screen control glyph mapping.
//  No SharedPlayerManager / AppIntents.
//
//  - SeeAlso: ``alternativeStreamCodes(current:availableLanguageCodes:maxCount:fallbackCodes:)``,
//    ``liveActivityDynamicIslandAlternativeStreamMaxCount``,
//    ``LiveActivityMetadataLayout``, ``LiveActivityEqualizerStyle``,
//    ``liveActivityLockScreenControlSystemImage(from:)``,
//    ``liveActivityPlaybackControlActionLabel(isActivelyPlaying:locale:)``,
//    docs/Widget-Presentation-Dataflow.md.
//

import CoreFoundation
import Foundation
import Testing
import WidgetSurface

// MARK: - alternativeStreamCodes

struct AlternativeStreamCodesTests {

    /// Catalog codes exclude current and respect maxCount.
    @Test func prefersCatalogCodesExcludingCurrent() {
        let codes = alternativeStreamCodes(
            current: "fi",
            availableLanguageCodes: ["en", "de", "fi", "sv", "et", "nb"],
            maxCount: 4
        )
        #expect(codes == ["en", "de", "sv", "et"])
        #expect(!codes.contains("fi"))
        #expect(codes.count == 4)
    }

    /// Empty catalog falls back to curated en/de/fi/sv/et (excluding current).
    @Test func emptyCatalogUsesFallbackCodes() {
        let codes = alternativeStreamCodes(
            current: "en",
            availableLanguageCodes: [],
            maxCount: 4
        )
        #expect(codes == ["de", "fi", "sv", "et"])
    }

    /// maxCount smaller than available list truncates in source order.
    @Test func respectsMaxCount() {
        let codes = alternativeStreamCodes(
            current: "xx",
            availableLanguageCodes: ["a", "b", "c", "d", "e"],
            maxCount: 2
        )
        #expect(codes == ["a", "b"])
    }

    /// When current is the only catalog entry, result is empty.
    @Test func onlyCurrentInCatalogYieldsEmpty() {
        let codes = alternativeStreamCodes(
            current: "fi",
            availableLanguageCodes: ["fi"],
            maxCount: 4
        )
        #expect(codes.isEmpty)
    }

    /// Dynamic Island cap stays strictly below Lock Screen so non-scrolling DI chips fit.
    @Test func dynamicIslandMaxCountIsTighterThanLockScreen() {
        #expect(liveActivityDynamicIslandAlternativeStreamMaxCount == 3)
        #expect(liveActivityLockScreenAlternativeStreamMaxCount == 4)
        #expect(
            liveActivityDynamicIslandAlternativeStreamMaxCount
                < liveActivityLockScreenAlternativeStreamMaxCount
        )
    }

    /// Default maxCount matches Lock Screen constant when omitted.
    @Test func defaultMaxCountMatchesLockScreenConstant() {
        let codes = alternativeStreamCodes(
            current: "en",
            availableLanguageCodes: ["en", "de", "fi", "sv", "et", "nb", "da"]
        )
        #expect(codes.count == liveActivityLockScreenAlternativeStreamMaxCount)
        #expect(codes == ["de", "fi", "sv", "et"])
    }
}

// MARK: - Live Activity metadata slot contract

struct LiveActivityMetadataLayoutTests {

    /// DI uses a single line. Lock Screen keeps two lines in a slot tall enough
    /// for `.footnote` at the default content size (about 18 points per line).
    ///
    /// **Invariant protected:** ``LiveActivityMetadataLayout/lockScreen`` title
    /// height is ``LiveActivityMetadataLayout/lockScreenTitleSlotHeight`` (40),
    /// which is at least two 18-point lines. A slot of one line clips the second
    /// because the frame maximum equals the minimum and the text is centered.
    /// ``LiveActivityMetadataBlock`` scales that base with the footnote text style.
    /// This check does not render the card or run VoiceOver.
    ///
    /// - SeeAlso: ``LiveActivityMetadataLayout/titleHeight``,
    ///   ``LiveActivityMetadataBlock``.
    @Test func dynamicIslandSlotsAreTighterThanLockScreen() {
        let di = LiveActivityMetadataLayout.dynamicIsland
        let lock = LiveActivityMetadataLayout.lockScreen
        #expect(di.titleLineLimit == 1)
        #expect(lock.titleLineLimit == 2)
        #expect(lock.titleHeight == LiveActivityMetadataLayout.lockScreenTitleSlotHeight)
        #expect(lock.titleHeight >= 36)
        #expect(di.titleHeight < lock.titleHeight)
        #expect(di.speakerHeight <= lock.speakerHeight)
    }
}

// MARK: - Equalizer deterministic geometry

struct LiveActivityEqualizerStyleTests {

    @Test func expandedTrailingHasThreeDeterministicBars() {
        let style = LiveActivityEqualizerStyle.expandedTrailing
        #expect(style.barCount == 3)
        #expect(style.height(at: 0) == 6)
        #expect(style.height(at: 1) == 12)
        #expect(style.height(at: 2) == 8)
        #expect(style.duration(at: 0) == 0.45)
        #expect(style.duration(at: 1) == 0.55)
        #expect(style.duration(at: 2) == 0.40)
    }

    @Test func expandedBottomHasFiveGradientBarsWithStagger() {
        let style = LiveActivityEqualizerStyle.expandedBottom
        #expect(style.barCount == 5)
        #expect(style.usesGradient)
        #expect(style.staggeredDelay == 0.1)
        #expect(style.height(at: 0) == 4)
        #expect(style.height(at: 4) == 9)
    }

    @Test func compactLeadingHasTwoBars() {
        let style = LiveActivityEqualizerStyle.compactLeading
        #expect(style.barCount == 2)
        #expect(style.height(at: 0) == 3)
        #expect(style.height(at: 1) == 5)
        #expect(style.duration(at: 0) == 0.5)
        #expect(!style.usesGradient)
    }

    /// Heights wrap by index so out-of-range calls stay defined.
    @Test func heightWrapsByBarCount() {
        let style = LiveActivityEqualizerStyle.expandedTrailing
        #expect(style.height(at: 3) == style.height(at: 0))
    }
}

// MARK: - Lock Screen control glyph

struct LiveActivityLockScreenControlImageTests {

    @Test func mapsPlayAndPauseToCircleVariants() {
        #expect(liveActivityLockScreenControlSystemImage(from: "pause.fill") == "pause.circle.fill")
        #expect(liveActivityLockScreenControlSystemImage(from: "play.fill") == "play.circle.fill")
        #expect(liveActivityLockScreenControlSystemImage(from: "other") == "play.circle.fill")
    }

    /// The control names the tap. The status line already names the station.
    ///
    /// **Invariant protected:** audible playback uses ``accessibility_label_pause``,
    /// not ``status_paused``. Idle uses ``accessibility_label_play``, not the
    /// separate catalog key `Play`. English uses "Pause" for both the station
    /// word and the action, so the split is pinned in Finnish when that catalog
    /// is loaded: action "Keskeytä", station word "Tauko".
    ///
    /// - SeeAlso: ``liveActivityPlaybackControlActionLabel(isActivelyPlaying:locale:)``,
    ///   ``PlayerVisualState/makeStatusPresentation()``.
    @Test func captionNamesTheTapRatherThanThePausedStation() {
        let finnish = Locale(identifier: "fi")
        let playing = liveActivityPlaybackControlActionLabel(isActivelyPlaying: true, locale: finnish)
        let idle = liveActivityPlaybackControlActionLabel(isActivelyPlaying: false, locale: finnish)
        let pauseAction = String(
            localized: "accessibility_label_pause",
            defaultValue: "Pause",
            table: "Localizable",
            locale: finnish
        )
        let playAction = String(
            localized: "accessibility_label_play",
            defaultValue: "Play",
            table: "Localizable",
            locale: finnish
        )
        #expect(playing == pauseAction)
        #expect(idle == playAction)

        let pausedStation = String(
            localized: "status_paused",
            defaultValue: "Paused",
            table: "Localizable",
            locale: finnish
        )
        if pauseAction == "Keskeytä" {
            #expect(playing != pausedStation)
            #expect(pausedStation == "Tauko")
        }
    }
}
