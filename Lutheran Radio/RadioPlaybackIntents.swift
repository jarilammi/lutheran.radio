//
//  RadioPlaybackIntents.swift
//  Lutheran Radio
//
//  Siri Shortcuts + AppShortcutsProvider implementation for top-level voice / Shortcuts app
//  integration. Reuses the exact SharedPlayerManager SSOT surfaces used by widget intents
//  and the RadioPlayerCoordinator (resetToPrePlayForNewStream + switchToStream + setUserIntentToPlay
//  + play / stop). All playback goes through the documented guarded paths, resurrection protection,
//  security validation, intent clearing, and persistence.
//
//  Sleep-timer intents live in SleepTimerIntents.swift and are registered on
//  LutheranRadioShortcuts below (one AppShortcutsProvider per app).
//
//  New code lives only in the main "Lutheran Radio" target (no Core, no widget changes).
//  Matches style, DEBUG logging, init patterns, and error handling from LutheranRadioWidget intents.
//
//  AGENT NOTE — Siri phrase localization is not Localizable.xcstrings:
//  Apple trains App Shortcut utterances from the dedicated `AppShortcuts` table
//  (`AppShortcuts.xcstrings` in this target). Putting those phrases in
//  `Localizable.xcstrings` (the usual CODING_AGENT.md table) does not register a
//  native invocation for fi/de/… Siri users. Every phrase must include
//  `\(.applicationName)` / `${applicationName}`. Parameterized phrases use
//  `\(\.$language)` / `${language}`. Intent titles and descriptions stay in
//  Localizable as LocalizedStringResource.
//
//  AGENT NOTE — one phrase per AppShortcut():
//  Xcode's catalog extractor only binds the first phrase of each initializer.
//  Additional phrases in the same `phrases:` array become stale in
//  AppShortcuts.xcstrings ("References to this key could not be found in
//  source code") and are not trained. Keep the `@AppShortcutsBuilder` body.
//
//  AGENT NOTE — Siri play, pause, and toggle start audio without opening the app:
//  ``PlayRadioIntent``, ``PauseRadioIntent``, and ``ToggleRadioPlaybackIntent``
//  adopt ``AudioPlaybackIntent`` with ``supportedModes`` = `.background` and
//  ``openAppWhenRun`` false, the same media-wake contract as
//  ``WidgetPlayRadioIntent``. The system can run `perform()` while the app is
//  backgrounded or not running, and must not foreground the UI. Routing stays
//  on ``userRequestedPlay()``, ``stop()``, and ``currentVisualState``. Do not
//  point these shortcuts at the widget intents: those plan from the widget
//  mirror, set ``hasActiveLutheranWidgets``, and can return without changing
//  playback. This file is main-app only, so the protocol conformance is not
//  wrapped in `LUTHERAN_MAIN_APP` (that guard is for types also compiled into
//  the widget extension).
//
//  Created by Jari Lammi on 15.6.2026.
//

import AppIntents
import Foundation
import WidgetSurface

// MARK: - Language Entity (for high-quality Siri disambiguation + suggestions)

/// AppEntity representing one of the 5 playable radio streams (en, de, fi, sv, et).
/// Display uses the authoritative flag + localized language name from DirectStreamingPlayer.Stream
/// (which in turn uses the language_* + lutheran_radio_title keys from Localizable).
struct RadioLanguageEntity: AppEntity {
    /// The language code (e.g. "fi", "de"). Used as stable identifier.
    let id: String

    /// Human-readable representation shown in Shortcuts / Siri.
    let displayRepresentation: DisplayRepresentation

    nonisolated static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(
            name: LocalizedStringResource("Language"),
            // Interpolation (not a flattened "%lld languages" lookup) so the catalog
            // key's variations.plural can select one/few/many/other per locale.
            numericFormat: LocalizedStringResource("\(placeholder: .int) languages")
        )
    }

    nonisolated static let defaultQuery = RadioLanguageQuery()

    init(id: String, displayRepresentation: DisplayRepresentation) {
        self.id = id
        self.displayRepresentation = displayRepresentation
    }
}

// MARK: - Entity Query

struct RadioLanguageQuery: EntityQuery, EnumerableEntityQuery {
    /// Every playable stream, in catalog order (en, de, fi, sv, et).
    ///
    /// Shortcuts uses this full list for "play in a chosen language". It is not a
    /// suggestion subset, and it does not start audio.
    ///
    /// - SeeAlso: ``suggestedEntities()``, ``SharedPlayerManager/availableStreams``
    func allEntities() async throws -> [RadioLanguageEntity] {
        SharedPlayerManager.shared.availableStreams.map(entity(for:))
    }

    /// Same five streams as ``allEntities()``. The picker and the Siri phrase
    /// both need the whole catalog, not a shorter suggestion.
    ///
    /// - SeeAlso: ``allEntities()``, README.md Localizations,
    ///   CODING_AGENT.md (Localization).
    func suggestedEntities() async throws -> [RadioLanguageEntity] {
        try await allEntities()
    }

    /// Resolves specific entities by ID (used by the system for persisted shortcuts etc.).
    func entities(for identifiers: [RadioLanguageEntity.ID]) async throws -> [RadioLanguageEntity] {
        let streams = SharedPlayerManager.shared.availableStreams
        return identifiers.compactMap { code in
            guard let stream = streams.first(where: { $0.languageCode == code }) else { return nil }
            return entity(for: stream)
        }
    }

    private func entity(for stream: DirectStreamingPlayer.Stream) -> RadioLanguageEntity {
        RadioLanguageEntity(
            id: stream.languageCode,
            displayRepresentation: DisplayRepresentation(
                title: "\(stream.flag) \(stream.language)"
            )
        )
    }
}

// MARK: - Play Intent (generic or parameterized by language)

/// Siri / Shortcuts / App Intent entry for explicit play or "play in language".
///
/// Always terminates via `SharedPlayerManager.userRequestedPlay()` (the designated
/// authoritative explicit-play entry). Parameterized language cases do resetToPrePlay +
/// switchToStream before the play request.
///
/// The Shortcuts editor shows the language field because ``parameterSummary`` names
/// it. The field lists the five streams from ``RadioLanguageQuery`` (en, de, fi, sv, et).
/// Leaving it empty is generic play. This is not a `lutheranradio://` host.
///
/// Adopts ``AudioPlaybackIntent`` so Siri can start the stream while the app is
/// in the background or not running. ``supportedModes`` is background and
/// ``openAppWhenRun`` stays false: the shortcut must not open the UI. This is
/// not ``WidgetPlayRadioIntent`` and does not read the widget mirror.
///
/// - SeeAlso: ``SharedPlayerManager/userRequestedPlay()``, ``SharedPlayerManager/setUserIntentToPlay()``,
///   ``RadioLanguageQuery``, ``PauseRadioIntent``, ``ToggleRadioPlaybackIntent``,
///   ``LutheranRadioShortcuts``, ``AudioPlaybackIntent``,
///   CODING_AGENT.md (Single Source of Truth Principles), <doc:Architecture>.
struct PlayRadioIntent: AppIntent {
    nonisolated static var title: LocalizedStringResource { "Play Lutheran Radio" }
    nonisolated static var description: IntentDescription {
        IntentDescription("Play or resume Lutheran Radio.")
    }

    /// Deprecated alias. ``supportedModes`` is background so Siri starts audio
    /// without opening the app.
    nonisolated static var openAppWhenRun: Bool { false }
    nonisolated static var supportedModes: IntentModes { .background }

    /// Shortcuts sentence. The language slot is how a person picks one of the five streams.
    ///
    /// The editor localizes the catalog key `Play ${language}`. `${language}` is the stream name.
    /// A parameter left out of this summary does not appear in the Shortcuts editor.
    /// - SeeAlso: ``RadioLanguageQuery``, ``LutheranRadioShortcuts``
    nonisolated static var parameterSummary: some ParameterSummary {
        Summary("Play \(\.$language)")
    }

    /// Optional language parameter. When supplied, switches to that stream before playing.
    /// When nil, performs a generic resume / last-stream play (or default initial language).
    @Parameter(title: LocalizedStringResource("Language"))
    var language: RadioLanguageEntity?

    init() {}

    init(language: RadioLanguageEntity?) {
        self.language = language
    }

    func perform() async throws -> some IntentResult {
        #if DEBUG
        print("[RadioPlaybackIntents] PlayRadioIntent.perform called language=\(language?.id ?? "nil (generic/resume)")")
        #endif

        let manager = SharedPlayerManager.shared

        if let entity = language {
            // Parameterized "Play Lutheran Radio in X" path.
            guard let targetStream = manager.availableStreams.first(where: { $0.languageCode == entity.id }) else {
                #if DEBUG
                print("[RadioPlaybackIntents] PlayRadioIntent: requested language not found, falling back to generic play")
                #endif
                // Route through the authoritative explicit entry (designation).
                await manager.userRequestedPlay()
                return .result()
            }

            // Follow the documented switch + play path from the resurrection table and
            // RadioPlayerCoordinator / widget switch paths. Then use userRequestedPlay()
            // (the single designated entry) to guarantee setUserIntentToPlay + play for
            // clearing sticky states and driving the guarded engine.
            // End the switch token before userRequestedPlay(): that entry waits for idle
            // orchestrators, and this intent's own Play must not wait on itself.
            let streamSwitchToken = await manager.beginStreamSwitchOrchestration()
            let intent = await manager.currentPlaybackIntent
            await manager.resetToPrePlayForNewStream(
                preserveActiveSleepTimer: intent == .sleepTimer,
                connectingLanguageCode: targetStream.languageCode
            )
            await manager.switchToStream(targetStream)
            await manager.endStreamSwitchOrchestration(streamSwitchToken)
        }

        // Generic play / resume (or continuation after a parameterized switch above).
        // `userRequestedPlay()` is the designated explicit-play entry point.
        // It performs configure (main-app) + setUserIntentToPlay() + play().
        await manager.userRequestedPlay()

        #if DEBUG
        print("[RadioPlaybackIntents] PlayRadioIntent completed")
        #endif
        return .result()
    }
}

/// Main-app media registration. Siri can start playback without opening the UI.
///
/// This file is not compiled into the widget extension, so there is no
/// `LUTHERAN_MAIN_APP` guard. ``WidgetPlayRadioIntent`` keeps that guard because
/// the widget type is dual-compiled. Do not route this shortcut through it.
extension PlayRadioIntent: AudioPlaybackIntent {}

// MARK: - Pause Intent

/// Siri / Shortcuts pause. Calls ``SharedPlayerManager/stop()`` only.
///
/// Adopts ``AudioPlaybackIntent`` with background ``supportedModes`` and
/// ``openAppWhenRun`` false, so the shortcut can pause while the app is
/// backgrounded or not running and does not open the UI. This is not
/// ``WidgetPauseRadioIntent``.
///
/// - SeeAlso: ``PlayRadioIntent``, ``ToggleRadioPlaybackIntent``,
///   ``SharedPlayerManager/stop()``, ``AudioPlaybackIntent``,
///   ``LutheranRadioShortcuts``.
struct PauseRadioIntent: AppIntent {
    nonisolated static var title: LocalizedStringResource { "Pause Lutheran Radio" }
    nonisolated static var description: IntentDescription {
        IntentDescription("Pause Lutheran Radio playback.")
    }

    /// Deprecated alias. ``supportedModes`` is background so Siri pauses audio
    /// without opening the app.
    nonisolated static var openAppWhenRun: Bool { false }
    nonisolated static var supportedModes: IntentModes { .background }

    init() {}

    func perform() async throws -> some IntentResult {
        #if DEBUG
        print("[RadioPlaybackIntents] PauseRadioIntent.perform called")
        #endif

        let manager = SharedPlayerManager.shared

        // stop() immediately locks .userPaused (sticky resurrection protection) and
        // updates playbackIntent. This is the same path used by in-app pause, widget
        // pause, Control Center, Live Activity, and lock screen.
        await manager.stop()

        #if DEBUG
        print("[RadioPlaybackIntents] PauseRadioIntent completed – visual locked to userPaused")
        #endif
        return .result()
    }
}

extension PauseRadioIntent: AudioPlaybackIntent {}

// MARK: - Toggle Intent (play or pause from the player's visual state)

/// Siri / Shortcuts play-or-pause beside ``PlayRadioIntent`` and ``PauseRadioIntent``.
///
/// Reads ``SharedPlayerManager/currentVisualState`` and calls ``stop()`` while audio
/// is playing, otherwise ``userRequestedPlay()``. That is the decision
/// ``RadioPlayerCoordinator/handleUserTogglePlayback()`` makes for the in-app
/// control, the keyboard, and the lock-screen remote. A cold launch leaves the
/// visual at ``.prePlay``, so a toggle after the process was killed starts playback
/// instead of reporting success and doing nothing.
///
/// This intent does not read the home-widget mirror and does not set
/// ``hasActiveLutheranWidgets``. ``WidgetToggleRadioIntent`` stays the widget
/// toggle. ``ToggleRadioIntent`` is the Control Center set-value control; that
/// name is already taken, so this Shortcuts type is not named `ToggleRadioIntent`.
///
/// Adopts ``AudioPlaybackIntent`` with background ``supportedModes`` and
/// ``openAppWhenRun`` false, so a spoken toggle can start or pause audio
/// without opening the app. The decision stays ``currentVisualState``:
/// ``stop()`` while audio is playing, otherwise ``userRequestedPlay()``.
///
/// - SeeAlso: ``PlayRadioIntent``, ``PauseRadioIntent``,
///   ``RadioPlayerCoordinator/handleUserTogglePlayback()``,
///   ``SharedPlayerManager/currentVisualState``,
///   ``SharedPlayerManager/userRequestedPlay()``, ``SharedPlayerManager/stop()``,
///   ``WidgetToggleRadioIntent``, ``AudioPlaybackIntent``,
///   ``LutheranRadioShortcuts``,
///   CODING_AGENT.md (Single Source of Truth Principles).
struct ToggleRadioPlaybackIntent: AppIntent {
    nonisolated static var title: LocalizedStringResource { "Toggle Lutheran Radio" }
    nonisolated static var description: IntentDescription {
        IntentDescription("Play or pause Lutheran Radio.")
    }

    /// Deprecated alias. ``supportedModes`` is background so Siri toggles audio
    /// without opening the app.
    nonisolated static var openAppWhenRun: Bool { false }
    nonisolated static var supportedModes: IntentModes { .background }

    init() {}

    func perform() async throws -> some IntentResult {
        #if DEBUG
        print("[RadioPlaybackIntents] ToggleRadioPlaybackIntent.perform called")
        #endif

        let manager = SharedPlayerManager.shared
        let visualState = await manager.currentVisualState
        if visualState.isActivelyPlaying {
            await manager.stop()
        } else {
            await manager.userRequestedPlay()
        }

        #if DEBUG
        print("[RadioPlaybackIntents] ToggleRadioPlaybackIntent completed visualWasPlaying=\(visualState.isActivelyPlaying)")
        #endif
        return .result()
    }
}

extension ToggleRadioPlaybackIntent: AudioPlaybackIntent {}

// MARK: - Switch Language Intent (explicit language change + play)

/// Siri / Shortcuts intent for language switch + play.
///
/// Uses reset + switchToStream followed by the designated `userRequestedPlay()`
/// (ensures `setUserIntentToPlay()` + execution through `play()`).
///
/// - SeeAlso: ``SharedPlayerManager/userRequestedPlay()``.
struct SwitchToLanguageIntent: AppIntent {
    nonisolated static var title: LocalizedStringResource { "Switch to %@" }
    nonisolated static var description: IntentDescription {
        IntentDescription("Switch Lutheran Radio language stream.")
    }

    @Parameter(title: LocalizedStringResource("Language"))
    var language: RadioLanguageEntity

    init() {}

    init(language: RadioLanguageEntity) {
        self.language = language
    }

    func perform() async throws -> some IntentResult {
        #if DEBUG
        print("[RadioPlaybackIntents] SwitchToLanguageIntent.perform called for: \(language.id)")
        #endif

        let manager = SharedPlayerManager.shared

        guard let targetStream = manager.availableStreams.first(where: { $0.languageCode == language.id }) else {
            #if DEBUG
            print("[RadioPlaybackIntents] SwitchToLanguageIntent: language stream not found for \(language.id)")
            #endif
            return .result()
        }

        // Mirror the canonical switch flow used for in-app flag taps (completeStreamSwitch)
        // and widget reconciliation (switchToStreamFromWidget). Uses resetToPrePlayForNewStream
        // + SPM.switchToStream (which for main-app forwards to engine) + then the designated
        // userRequestedPlay() entry (set + play). This ensures the prePlay visual, sticky
        // clear, and guarded execution (see resurrection table).
        // External/Siri paths intentionally bypass main-app tuning/needle UX.
        // Preserve an active sleep timer across the switch (symmetric with completeStreamSwitch).
        // End the switch token before userRequestedPlay(): that entry waits for idle
        // orchestrators, and this intent's own Play must not wait on itself.
        let streamSwitchToken = await manager.beginStreamSwitchOrchestration()
        let intent = await manager.currentPlaybackIntent
        await manager.resetToPrePlayForNewStream(
            preserveActiveSleepTimer: intent == .sleepTimer,
            connectingLanguageCode: targetStream.languageCode
        )
        await manager.switchToStream(targetStream)
        await manager.endStreamSwitchOrchestration(streamSwitchToken)
        await manager.userRequestedPlay()

        #if DEBUG
        print("[RadioPlaybackIntents] SwitchToLanguageIntent completed for \(language.id)")
        #endif
        return .result()
    }
}

// MARK: - AppShortcutsProvider (zero-config Siri + Shortcuts app discovery)

/// Zero-config Siri / Shortcuts / Spotlight discovery for play, pause, toggle,
/// play in a chosen language, language switch, and the sleep timer.
///
/// English source phrases below are the extraction keys. Play, pause, toggle, and
/// language utterances are translated for all 66 UI languages in
/// ``AppShortcuts.xcstrings``, including Estonian. Sleep-timer utterances are native in English,
/// German, Finnish, Swedish, and Estonian; other UI languages fall back to the
/// English phrase. Siri may not speak Estonian yet — those phrases are registered
/// for when it does, and Shortcuts runs the intents either way.
///
/// - Important: Do not move these utterances into `Localizable.xcstrings`. Siri
///   only trains App Shortcut phrases from the `AppShortcuts` table. Every phrase
///   must include `\(.applicationName)` or Xcode rejects the utterance.
/// - Important: Keep **one phrase per `AppShortcut`**. Xcode's App Shortcuts
///   catalog extractor only binds the first phrase of each initializer to
///   `AppShortcuts.xcstrings`. Extra phrases in the same `phrases:` array are
///   marked stale ("References to this key could not be found in source code")
///   and are not trained. Use the `@AppShortcutsBuilder` body (no `return []`).
/// - Important: An app may ship at most 10 `AppShortcut` values. This provider
///   registers nine (seven playback + two sleep-timer). The set phrase includes
///   `\(\.$duration)` and fills that parameter in one sentence. The 30-minute
///   length is the parameter default when a shortcut runs without a duration.
/// - Note: Play, pause, toggle, and language-switch `shortTitle` / `title` /
///   `description` stay on `LocalizedStringResource` in `Localizable.xcstrings`.
///   Sleep-timer titles and short titles reuse `sleep_timer_sheet_title` and
///   `sleep_timer_cancel_timer`. A new literal there would be a new catalog key.
/// - Note: These shortcuts replace `lutheranradio://play`, `pause`, `toggle`,
///   and `switch` links. The registered link accepts only host `open`.
/// - SeeAlso: `AppShortcuts.xcstrings`, `PlayRadioIntent`, `PauseRadioIntent`,
///   ``ToggleRadioPlaybackIntent``, `SwitchToLanguageIntent`, ``SetSleepTimerIntent``,
///   ``CancelSleepTimerIntent``, ``IncomingLutheranRadioLinkClassification``,
///   README.md Localizations, CODING_AGENT.md (Localization).
struct LutheranRadioShortcuts: AppShortcutsProvider {
    /// Provides the top-level shortcuts that appear automatically in the Shortcuts app,
    /// Spotlight, and are trainable by Siri in the user's language
    /// ("Hei Siri, toista Lutheran Radio kielellä suomi").
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: PlayRadioIntent(),
            phrases: [
                "Play \(.applicationName)"
            ],
            shortTitle: LocalizedStringResource("Play Lutheran Radio"),
            systemImageName: "play.circle.fill"
        )
        AppShortcut(
            intent: PlayRadioIntent(),
            phrases: [
                "Start \(.applicationName)"
            ],
            shortTitle: LocalizedStringResource("Play Lutheran Radio"),
            systemImageName: "play.circle.fill"
        )
        AppShortcut(
            intent: PlayRadioIntent(),
            phrases: [
                "Play \(.applicationName) in \(\.$language)"
            ],
            shortTitle: LocalizedStringResource("Play Lutheran Radio"),
            systemImageName: "play.circle.fill"
        )
        AppShortcut(
            intent: PauseRadioIntent(),
            phrases: [
                "Pause \(.applicationName)"
            ],
            shortTitle: LocalizedStringResource("Pause Lutheran Radio"),
            systemImageName: "pause.circle.fill"
        )
        AppShortcut(
            intent: PauseRadioIntent(),
            phrases: [
                "Stop \(.applicationName)"
            ],
            shortTitle: LocalizedStringResource("Pause Lutheran Radio"),
            systemImageName: "pause.circle.fill"
        )
        AppShortcut(
            intent: ToggleRadioPlaybackIntent(),
            phrases: [
                "Toggle \(.applicationName)"
            ],
            shortTitle: LocalizedStringResource("Toggle Lutheran Radio"),
            systemImageName: "playpause.circle.fill"
        )
        AppShortcut(
            intent: SwitchToLanguageIntent(),
            phrases: [
                "Switch \(.applicationName) to \(\.$language)"
            ],
            shortTitle: LocalizedStringResource("Switch to %@"),
            systemImageName: "globe"
        )
        // Translator note (de, fi, sv, et): native phrasing for a native-speaker
        // review. Siri may not support Estonian yet; the et phrases are registered
        // so they train when it does. Shortcuts runs these intents regardless.
        AppShortcut(
            intent: SetSleepTimerIntent(),
            phrases: [
                "Set a \(\.$duration) sleep timer in \(.applicationName)"
            ],
            shortTitle: LocalizedStringResource(
                "sleep_timer_sheet_title",
                defaultValue: "Sleep timer",
                table: "Localizable"
            ),
            systemImageName: "moon.zzz.fill"
        )
        AppShortcut(
            intent: CancelSleepTimerIntent(),
            phrases: [
                "Cancel the \(.applicationName) sleep timer"
            ],
            shortTitle: LocalizedStringResource(
                "sleep_timer_cancel_timer",
                defaultValue: "Cancel timer",
                table: "Localizable"
            ),
            systemImageName: "moon.zzz"
        )
    }
}
