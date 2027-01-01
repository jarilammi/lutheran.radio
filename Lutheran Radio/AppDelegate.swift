//
//  AppDelegate.swift
//  Lutheran Radio
//
//  Created by Jari Lammi on 26.10.2024.
//

/// - Article: Lutheran Radio App Overview
///
/// Lutheran Radio is a privacy-first iOS 26+ app for streaming Lutheran content in multiple languages (English, German, Finnish, Swedish, Estonian). It emphasizes secure, anonymous access without tracking, analytics, or permissions for microphone/camera/location/push notifications.
///
/// Key Components:
/// - **Streaming Core**: `DirectStreamingPlayer.swift` handles audio playback with SSL pinning and adaptive retries (see `CertificateValidator.swift` for validation logic).
/// - **UI and Controls**: `ViewController.swift` manages the main interface, language selection (`LanguageCell.swift`), and iOS 26 features like low-power mode optimization.
/// - **Background/Widget Integration**: Uses `SharedPlayerManager.swift` for state sharing with widgets; `RadioLiveActivityManager.swift` for local-only Live Activities; `WidgetRefreshManager.swift` for throttled updates.
/// - **Lifecycle Handling**: `SceneDelegate.swift` accepts only `lutheranradio://open` and manages background/foreground transitions.
///
/// Privacy Focus: No user data collection; encrypted streams only (see `StreamingSessionDelegate.swift` for session management). Widget play, pause, and language change use App Intents and the pending-action drain. `lutheranradio://open` only brings the app forward.
import UIKit

@main
class AppDelegate: UIResponder, UIApplicationDelegate {
    /// Called when the application finishes launching.
    /// - Parameters:
    ///   - application: The application instance.
    ///   - launchOptions: Launch options provided to the app.
    /// - Returns: A Boolean indicating whether the app launched successfully.
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // Residual system Now Playing can survive dirty process exit and device reboot
        // (`MPNowPlayingInfoCenter` is OS-owned, not App Group). Clear metadata as early as
        // possible on process start — before scene attach, residual remote taps, and the
        // presentable cold launch that later re-publishes under intentional auto-play.
        // Factory reset repeats phase-1 clear via ``teardownNowPlayingSession()`` before special
        // tuning / ``play()``; this earliest wipe shrinks the post-reboot stale-card window.
        //
        // - Precondition: Main thread (UIApplication launch).
        // - Postcondition: `nowPlayingInfo == nil`, `playbackState == .stopped` until a later
        //   intentional ``updateNowPlayingInfo()`` after audible start.
        // - SeeAlso: ``SharedPlayerManager/clearSystemNowPlayingMetadataSynchronously()``,
        //   ``SharedPlayerManager/configureNowPlayingControlsIfNeeded()``,
        //   ``SharedPlayerManager/teardownNowPlayingSession()``,
        //   ``SharedPlayerManager/resetToFactoryDefaultsOnLaunch()``,
        //   docs/Live-Activity-Stacking-and-Media-Surfaces.md.
        SharedPlayerManager.clearSystemNowPlayingMetadataSynchronously()

        // Headset / lock-screen remotes must exist before the first presentable scene so a
        // jetsam / last-media background relaunch can honor an explicit remote play without
        // waiting for ``play()``. Does not start audio. Skipped under `-UITestMode`.
        if !SharedPlayerManager.isRunningInUITestMode {
            Task {
                await SharedPlayerManager.shared.configureNowPlayingControlsIfNeeded()
            }
        }

        #if DEBUG
        print("[AppDelegate] didFinishLaunching — residual system Now Playing metadata cleared")
        #endif

        return true
    }

    // MARK: - Menu Building (Storyboard Removal Guard + Playback Verbs)
    //
    // After fully removing Main.storyboard, UIKit's UIMenuSystem (used for
    // the main menu bar on iPad / Mac, and for discovering keyboard shortcuts /
    // key commands) can still attempt to load a storyboard named "Main" via
    // the private _storyboardInitialMenu path inside buildMenuWithBuilder.
    //
    // This produces the exact crash:
    //   'Could not find a storyboard named 'Main' in bundle ...'
    //
    // Implementing buildMenu(with:) here makes the app participate in menu
    // construction explicitly (as a UIResponder), short-circuiting the
    // storyboard fallback. We call super so that standard system menus
    // (Edit, Format, View, Window, Help, etc.) and automatic key command
    // discovery from the responder chain continue to work.
    //
    // Playback sibling: Space → ``handleTogglePlayback()`` (``userRequestedPlay()`` /
    // ``stop()``). ⌘[ / ⌘] → ``handleAdjacentLanguageSelection(offset:)`` →
    // ``handleLanguageSelection(at:)``. Titles from ``PlaybackKeyboardMenu``
    // (`String(localized:)` table `Localizable`). Not a new play entry.
    //
    // - Important: This must live on AppDelegate (or another early responder)
    //   because the menu rebuild can be triggered very early (during
    //   _immediatelyUpdateSerializableKeyCommands / after CA commit).
    // - SeeAlso: ``PlaybackKeyboardMenu``, SceneDelegate (window setup),
    //   ``ViewController/handleTogglePlayback()``,
    //   ``RadioPlayerCoordinator/handleAdjacentLanguageSelection(offset:)``,
    //   UIApplication.buildMenuWithBuilder
    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        insertPlaybackKeyboardMenu(into: builder)
    }

    /// Inserts the Playback sibling (Play/Pause, previous/next language) when building the main menu.
    ///
    /// - Parameter builder: The system menu builder. Only ``UIMenuSystem.main`` receives the sibling.
    /// - Important: Idempotent if ``PlaybackKeyboardMenu/menuIdentifier`` is already present.
    /// - SeeAlso: ``PlaybackKeyboardMenu``, ``menuTogglePlayback(_:)``
    private func insertPlaybackKeyboardMenu(into builder: UIMenuBuilder) {
        guard builder.system == .main else { return }
        if builder.menu(for: PlaybackKeyboardMenu.menuIdentifier) != nil { return }

        let playPause = UIKeyCommand(
            title: PlaybackKeyboardMenu.playPauseTitle,
            action: #selector(menuTogglePlayback(_:)),
            input: " ",
            modifierFlags: []
        )
        playPause.discoverabilityTitle = PlaybackKeyboardMenu.playPauseTitle

        let previousLanguage = UIKeyCommand(
            title: PlaybackKeyboardMenu.previousLanguageTitle,
            action: #selector(menuPreviousLanguage(_:)),
            input: "[",
            modifierFlags: .command
        )
        previousLanguage.discoverabilityTitle = PlaybackKeyboardMenu.previousLanguageTitle

        let nextLanguage = UIKeyCommand(
            title: PlaybackKeyboardMenu.nextLanguageTitle,
            action: #selector(menuNextLanguage(_:)),
            input: "]",
            modifierFlags: .command
        )
        nextLanguage.discoverabilityTitle = PlaybackKeyboardMenu.nextLanguageTitle

        let playback = UIMenu(
            title: PlaybackKeyboardMenu.playbackMenuTitle,
            identifier: PlaybackKeyboardMenu.menuIdentifier,
            children: [playPause, previousLanguage, nextLanguage]
        )
        if builder.menu(for: .view) != nil {
            builder.insertSibling(playback, afterMenu: .view)
        } else if builder.menu(for: .edit) != nil {
            builder.insertSibling(playback, afterMenu: .edit)
        } else {
            builder.insertChild(playback, atEndOfMenu: .root)
        }
    }

    /// Space / menu Play/Pause → ``ViewController/handleTogglePlayback()``.
    ///
    /// That shim is the existing toggle decision surface
    /// (``stop()`` while playing, otherwise ``userRequestedPlay()``).
    ///
    /// - Parameter sender: Menu or key-command sender (unused).
    /// - SeeAlso: ``ViewController/handleTogglePlayback()``,
    ///   ``RadioPlayerCoordinator/handleUserTogglePlayback()``,
    ///   ``SharedPlayerManager/userRequestedPlay()``, ``SharedPlayerManager/stop()``
    @objc func menuTogglePlayback(_ sender: Any?) {
        Task { @MainActor in
            Self.keyRadioViewController()?.handleTogglePlayback()
        }
    }

    /// ⌘[ / menu previous language → ``handleAdjacentLanguageSelection(offset:)``.
    ///
    /// - Parameter sender: Menu or key-command sender (unused).
    /// - SeeAlso: ``ViewController/handleAdjacentLanguageSelection(offset:)``
    @objc func menuPreviousLanguage(_ sender: Any?) {
        Task { @MainActor in
            Self.keyRadioViewController()?.handleAdjacentLanguageSelection(offset: -1)
        }
    }

    /// ⌘] / menu next language → ``handleAdjacentLanguageSelection(offset:)``.
    ///
    /// - Parameter sender: Menu or key-command sender (unused).
    /// - SeeAlso: ``ViewController/handleAdjacentLanguageSelection(offset:)``
    @objc func menuNextLanguage(_ sender: Any?) {
        Task { @MainActor in
            Self.keyRadioViewController()?.handleAdjacentLanguageSelection(offset: 1)
        }
    }

    /// Root ``ViewController`` on a connected window scene, if the window has attached.
    ///
    /// - Returns: The scene root when it is ``ViewController``; `nil` before
    ///   ``SceneDelegate`` installs the window.
    /// - SeeAlso: ``SceneDelegate/scene(_:willConnectTo:options:)``
    @MainActor
    private static func keyRadioViewController() -> ViewController? {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                if let viewController = window.rootViewController as? ViewController {
                    return viewController
                }
            }
        }
        return nil
    }

    // MARK: - UISceneSession Lifecycle
    /// Provides configuration for a connecting scene session.
    /// - Parameters:
    ///   - application: The application instance.
    ///   - connectingSceneSession: The scene session being connected.
    ///   - options: Connection options for the scene.
    /// - Returns: The scene configuration to use.
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        return UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
    }

    /// Called when scene sessions are discarded.
    /// - Parameters:
    ///   - application: The application instance.
    ///   - sceneSessions: The set of discarded scene sessions.
    func application(_ application: UIApplication, didDiscardSceneSessions sceneSessions: Set<UISceneSession>) {}

    // Imperative **lifecycle** path: foreground re-entry has no PlayerEvent.
    // Mutation-path reloads stay on the Tier 2 observer; this only re-syncs
    // timelines after suspension (see WidgetRefreshTrigger.lifecycle).
    func applicationWillEnterForeground(_ application: UIApplication) {
        Task { @MainActor in
            let manager = SharedPlayerManager.shared
            await manager.reconcileBackgroundPlaybackWidgetLivenessRefresh()
            await manager.recordWidgetLiveness()
            let vs = await manager.currentVisualState
            let st = manager.loadSharedState()
            WidgetRefreshManager.shared.refreshIfNeeded(
                visualState: vs,
                currentLanguage: st.currentLanguage,
                hasError: st.hasError,
                immediate: true,
                trigger: .lifecycle
            )
        }

        // Also refresh Live Activity state (in case scene delegate path wasn't the active one).
        RadioLiveActivityManager.shared.handleAppDidEnterForeground()

        #if DEBUG
        print("[AppDelegate] Foreground widget refresh via WidgetRefreshManager + LA update")
        #endif
    }

    func applicationWillTerminate(_ application: UIApplication) {
        // === App Termination Cleanup (Conservative Widget + Live Activity Lifecycle) ===
        //
        // Primary objective: once the main app process is no longer running, widget and Live
        // Activity surfaces must stop receiving active updates/pings and must render stable
        // passive / last-known states. They may only launch the app via Apple-approved paths.
        //
        // This method is the canonical documented termination entry (UIApplicationDelegate).
        // iOS does not guarantee delivery (force-quit, OOM, crash all bypass it), which is why
        // we also observe willTerminateNotification inside RadioLiveActivityManager and call
        // the liveness-stale marker from every observable termination surface.
        //
        // Cleanup performed here (order matters):
        // 1. Force-stale the liveness timestamp (SSOT) → widgets immediately see
        //    `isMainAppProcessRecentlyActive() == false` and render the "tap_to_open" prompt
        //    (widgetURL launch only). This is the key signal that kills the "still pinging"
        //    appearance after quit.
        // 2. End every system-held Live Activity (final .userPaused + language-preserving
        //    ContentState, immediate dismissal, bounded wait so ActivityKit accepts end
        //    before process exit — not a fire-and-forget Task).
        // 3. Cancel pending widget refreshes so no in-flight debounced reload can execute
        //    after the process has exited.
        //
        // Cleanup Invariant: After this returns (when delivered), no path originating from the
        // (now-exiting) main process may cause WidgetCenter.reloadTimelines, Activity.update,
        // or liveness bumps. The persisted snapshot (if present) is left as last-known for
        // providers; the liveness sentinel makes presentation passive.
        //
        // See also: SharedPlayerManager.forceStaleLivenessTimestampForTermination,
        // RadioLiveActivityManager.handleAppWillTerminate, SceneDelegate.sceneDidDisconnect,
        // WidgetRefreshManager.cancelPendingRefresh, docs/Widget-Presentation-Dataflow.md.
        //
        // SAFETY: All calls here are best-effort and non-throwing; they only touch in-process
        // state and UserDefaults. No force-unwraps.

        // Canonical synchronous session + widget teardown (liveness, LA, widgets, Now Playing).
        // Single-flight with SceneDelegate.sceneDidDisconnect — keep both call sites.
        SharedPlayerManager.performSessionTeardownSynchronouslyForTermination()

        #if DEBUG
        print("[AppDelegate] applicationWillTerminate — performSessionTeardownSynchronouslyForTermination complete")
        #endif
    }
}
