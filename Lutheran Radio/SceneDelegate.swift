//
//  SceneDelegate.swift
//  Lutheran Radio
//
//  Created by Jari Lammi on 26.10.2024.
//
//  Purpose: UIScene lifecycle host — window ownership, `lutheranradio://open` only,
//  foreground/background handoff to SharedPlayerManager + RadioLiveActivityManager, and
//  thin scheduling of pending-action drain (coordinator owns execute).
//  The registered scheme is unauthenticated. Hosts other than `open` do nothing.
//
//  - SeeAlso: ``RadioPlayerCoordinator/checkForPendingWidgetActions()``,
//    ``SharedPlayerManager/getPendingActionIfFresh(maxAge:)``,
//    ``SharedPlayerManager/discardResidualPendingActionsAndArmMailboxForThisProcess()``,
//    ``SharedPlayerManager/performSessionTeardownSynchronouslyForTermination()``,
//    ViewController factory-hygiene Task, ``RadioPlayerCoordinator/notePresentableSceneForColdLaunchPlayback()``,
//    docs/Widget-Presentation-Dataflow.md, CODING_AGENT.md.
//

import UIKit

/// What an unauthenticated `lutheranradio://` link may do.
///
/// Any other app or page can open the registered scheme. iOS does not
/// authenticate the caller. Only host `open` is ``foregroundOpen``, and that
/// path calls ``ViewController/handleOpenFromLiveActivity()`` (resurrection
/// check). It does not play, pause, toggle, or switch.
///
/// A `widget-action` query whose action is `open` is not host `open`.
/// Interactive play, pause, toggle, and play in one of the five streams are
/// Shortcuts actions on ``LutheranRadioShortcuts``. They are not link hosts.
/// Pending widget actions still drain through
/// ``RadioPlayerCoordinator/checkForPendingWidgetActions()``.
///
/// - Important: ``SceneDelegate/scene(_:willConnectTo:options:)`` and
///   ``SceneDelegate/scene(_:openURLContexts:)`` both call
///   ``IncomingLutheranRadioLinkClassification/classify(_:)``. Neither may
///   branch on the host before that call.
/// - SeeAlso: ``IncomingLutheranRadioLinkClassification``,
///   ``LutheranRadioShortcuts``,
///   ``ViewController/handleOpenFromLiveActivity()``,
///   CODING_AGENT.md
enum IncomingLutheranRadioLink: Equatable, Sendable {
    /// Scheme `lutheranradio` and host `open`.
    case foregroundOpen
    /// Every other URL, including other hosts on this scheme.
    case ignore
}

/// Host check for `lutheranradio://` links. No window, audio, DNS, or Live Activity.
enum IncomingLutheranRadioLinkClassification {
    /// Classifies a link before either scene entry point acts on it.
    ///
    /// - Parameter url: URL from scene connection options or an open-URL context.
    /// - Returns: ``IncomingLutheranRadioLink/foregroundOpen`` only when the scheme
    ///   is `lutheranradio` and the host is `open`.
    /// - Important: Query items are not read. `lutheranradio://widget-action?action=open`
    ///   is ``IncomingLutheranRadioLink/ignore``.
    /// - SeeAlso: ``IncomingLutheranRadioLink``, ``SceneDelegate``
    static func classify(_ url: URL) -> IncomingLutheranRadioLink {
        guard url.scheme == "lutheranradio", url.host == "open" else {
            return .ignore
        }
        return .foregroundOpen
    }
}

/// Scene lifecycle, window setup, and the only accepted `lutheranradio://` host (`open`).
///
/// **Responsibilities:**
/// - Foreground/background: liveness heartbeat, state save, Live Activity ensure/update paths
/// - Pending-action **scheduling** only: calls ``ViewController/checkForPendingWidgetActions()``
///   (thin shim → ``RadioPlayerCoordinator/checkForPendingWidgetActions()``). Execution honesty
///   lives in ``SharedPlayerManager/getPendingActionIfFresh(maxAge:)`` (unarmed cold start,
///   pre-boot residual, termination sentinel, max age). Interactive play, pause, and language
///   change stay on that drain and on App Intents. They are not this URL.
/// - Incoming links: ``IncomingLutheranRadioLinkClassification/classify(_:)`` from both
///   ``scene(_:willConnectTo:options:)`` and ``scene(_:openURLContexts:)``. Host `open`
///   calls ``ViewController/handleOpenFromLiveActivity()``. Every other host is ignored,
///   including `play`, `pause`, `toggle`, `switch`, `widget-action`, and an unknown host.
///   A `widget-action` query whose action is `open` is not host `open`.
/// - Termination-adjacent cleanup: ``sceneDidDisconnect`` calls
///   ``SharedPlayerManager/performSessionTeardownSynchronouslyForTermination()``
///   (single-flight with `applicationWillTerminate`; both sites stay).
/// - Resign-active teardown: ``sceneWillResignActive`` consults
///   ``SharedPlayerManager/resignActiveSessionTeardownDecision()`` (skip audible
///   play, claimed Connecting, and already-`.cleared`; still teardown factory-idle
///   Connecting / paused).
///
/// **`lutheranradio://open` honesty:** ``ViewController/handleOpenFromLiveActivity()`` only runs
/// the resurrection / state-sync check and does **not** invent a new play intent. Cold-launch
/// auto-play (special tuning + ``play()`` when sticky intent is absent) is owned by the
/// coordinator presentable cold launch — first ``sceneDidBecomeActive`` after factory hygiene
/// (or already-`.active` after that reset). Orthogonal to this open handler.
///
/// **Privacy:** An ignored link is not parsed for an action. Host `open` carries no account data.
///
/// - SeeAlso: ``IncomingLutheranRadioLinkClassification/classify(_:)``,
///   ``ViewController/handleOpenFromLiveActivity()``,
///   ``RadioPlayerCoordinator/checkForPendingWidgetActions()``,
///   ``RadioLiveActivityManager/ensureInteractiveLiveActivityIfNeeded()``,
///   ``RadioLiveActivityManager/handleAppDidEnterForeground()``,
///   ``SharedPlayerManager/getPendingActionIfFresh(maxAge:)``,
///   ``WidgetRefreshManager/liftPrivacyClearWriteSuppressionHoldForForegroundDetect()``,
///   ``SharedPlayerManager/resignActiveSessionTeardownDecision()``,
///   ``SharedPlayerManager/shouldPreserveSessionAcrossResignActive``,
///   docs/Widget-Presentation-Dataflow.md,
///   docs/Home-Live-Chrome-App-Group-Mirror-Design.md (§7)
class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    /// The main window for the app's user interface.
    var window: UIWindow?

    /// Configures the window and root ``ViewController`` programmatically (no Main storyboard).
    ///
    /// - Parameters:
    ///   - scene: The scene connecting to the session.
    ///   - session: The session the scene is connecting to.
    ///   - connectionOptions: May include launch URL contexts handled after the root is attached.
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }

        let window = UIWindow(windowScene: windowScene)
        let viewController = ViewController()
        window.rootViewController = viewController
        self.window = window
        window.makeKeyAndVisible()

        // Launch URLs after root is attached so ``rootViewController(in:)`` resolves.
        // Do not branch on host before classify. ``scene(_:openURLContexts:)`` uses the same call.
        if let urlContext = connectionOptions.urlContexts.first {
            let disposition = IncomingLutheranRadioLinkClassification.classify(urlContext.url)
            applyIncomingLink(disposition, in: scene)
        }
    }

    /// Observable termination-adjacent surface: same synchronous session teardown as
    /// `applicationWillTerminate` (liveness sentinel, LA end, widget refresh cancel, Now Playing clear).
    ///
    /// - Important: Force-quit and reboot often **do not** deliver this callback. Dirty-exit
    ///   honesty relies on residual aging, reboot distrust, and cold-launch factory hygiene —
    ///   not disconnect alone.
    /// - Note: Not every disconnect is a full process quit (multi-window / temporary). Writing
    ///   the termination liveness sentinel is still safe: the next live foreground bumps
    ///   ``SharedPlayerManager/recordWidgetLiveness()`` again. A second call after
    ///   `applicationWillTerminate` is a no-op (the helper is single-flight).
    /// - SeeAlso: ``SharedPlayerManager/performSessionTeardownSynchronouslyForTermination()``,
    ///   AppDelegate.applicationWillTerminate
    func sceneDidDisconnect(_ scene: UIScene) {
        SharedPlayerManager.performSessionTeardownSynchronouslyForTermination()

        window?.rootViewController = nil
        window = nil
    }

    /// Becomes active: drain pending widget commands (when honest), run the presentable
    /// cold launch if factory hygiene already marked it ready, lift privacy-clear
    /// write-suppression hold, then refresh privacy gate, liveness, snapshot, and Live Activity
    /// ensure.
    ///
    /// Pending drain is intentional **before** the async Task so in-session widget
    /// taps are processed promptly. Residual pre-process / pre-boot commands are refused by
    /// ``SharedPlayerManager/getPendingActionIfFresh(maxAge:)`` until cold-launch factory arms
    /// the mailbox (before special tuning). Presentable cold play runs **after** that drain
    /// and **before** Live Activity ensure (factory-idle `.prePlay` does not request a card).
    ///
    /// - Parameter scene: The scene that became active.
    /// - SeeAlso: ``RadioPlayerCoordinator/checkForPendingWidgetActions()``,
    ///   ``RadioPlayerCoordinator/notePresentableSceneForColdLaunchPlayback()``,
    ///   ``SharedPlayerManager/discardResidualPendingActionsAndArmMailboxForThisProcess()``,
    ///   ``WidgetRefreshManager/liftPrivacyClearWriteSuppressionHoldForForegroundDetect()``,
    ///   ``WidgetRefreshManager/refreshHasActiveWidgets()``
    func sceneDidBecomeActive(_ scene: UIScene) {
        #if DEBUG
        print("[SceneDelegate] sceneDidBecomeActive — unlock/active cycle")
        #endif

        // Coordinator drain via VC shim. Honesty gates: unarmed mailbox, pre-boot time,
        // termination sentinel, maxAge — not SceneDelegate policy.
        if let viewController = window?.rootViewController as? ViewController {
            viewController.checkForPendingWidgetActions()
        }

        // Lift privacy-clear hold *before* WidgetCenter re-detect so leftover Home Screen
        // widgets may reopen write suppression only on this foreground edge — not from the
        // teardown refresh that ran inside `clearAllLocalState`.
        // Privacy gate refresh before liveness/save so a widget re-added while backgrounded
        // can receive writes again. Fire-and-forget; save paths consult the refreshed flag.
        // Presentable cold launch: factory hygiene may still be in flight (then mark-ready
        // proceeds once reset finishes); jetsam background launches never reach here until
        // the user opens the app.
        // LA ensure restores a missing card after deferred recreation / failed request, or
        // soft-reconciles language/visual when ownership is already non-nil.
        Task { @MainActor in
            if let viewController = self.window?.rootViewController as? ViewController {
                await viewController.notePresentableSceneForColdLaunchPlayback()
            }
            WidgetRefreshManager.liftPrivacyClearWriteSuppressionHoldForForegroundDetect()
            await WidgetRefreshManager.shared.refreshHasActiveWidgets()
            await SharedPlayerManager.shared.recordWidgetLiveness()
            await SharedPlayerManager.shared.saveCurrentState()
            await RadioLiveActivityManager.shared.ensureInteractiveLiveActivityIfNeeded()
        }
    }

    /// Resign active (lock, interruption, app switcher, etc.): session/widget hygiene
    /// only when the actor says teardown is still needed.
    ///
    /// Skip while ``shouldPreserveSessionAcrossResignActive`` (audible play **or** a
    /// claimed attach — stream-switch hold / start pipeline) so swipe-to-Home during
    /// yellow Connecting cannot nil the player item. Skip when visual is already
    /// `.cleared` (privacy clear already ended the Live Activity). Factory-idle
    /// `.prePlay` and sticky `.userPaused` still tear down.
    ///
    /// - Parameter scene: The scene that will resign active.
    /// - SeeAlso: ``SharedPlayerManager/resignActiveSessionTeardownDecision()``,
    ///   ``SharedPlayerManager/shouldPreserveSessionAcrossResignActive``,
    ///   ``SharedPlayerManager/performSessionAndWidgetTeardown(includeFactoryReset:liveActivityTeardown:refreshWidgets:widgetVisualState:staleLiveness:)``,
    ///   ``SharedPlayerManager/clearAllLocalState()``
    func sceneWillResignActive(_ scene: UIScene) {
        #if DEBUG
        print("[SceneDelegate] sceneWillResignActive — lock/inactive cycle begin")
        #endif

        Task {
            let manager = SharedPlayerManager.shared
            switch await manager.resignActiveSessionTeardownDecision() {
            case .skipActivePlayback:
                #if DEBUG
                print("[SceneDelegate] sceneWillResignActive — skipping session teardown (active playback)")
                #endif
                return
            case .skipAlreadyCleared:
                #if DEBUG
                print("[SceneDelegate] sceneWillResignActive — skipping session teardown (already .cleared)")
                #endif
                return
            case .perform:
                await manager.performSessionAndWidgetTeardown(
                    includeFactoryReset: false,
                    liveActivityTeardown: .immediate,
                    refreshWidgets: true,
                    widgetVisualState: nil,
                    staleLiveness: false
                )
            }
        }
    }

    /// Entering foreground: lift privacy-clear write-suppression hold, second pending-drain
    /// opportunity, and Live Activity foreground push.
    ///
    /// - Parameter scene: The scene entering the foreground.
    /// - SeeAlso: ``RadioLiveActivityManager/handleAppDidEnterForeground()``,
    ///   ``WidgetRefreshManager/liftPrivacyClearWriteSuppressionHoldForForegroundDetect()``
    func sceneWillEnterForeground(_ scene: UIScene) {
        // Lift before any opportunistic write-path re-detect. `sceneDidBecomeActive`
        // lifts again (idempotent) and then runs `refreshHasActiveWidgets`.
        Task { @MainActor in
            WidgetRefreshManager.liftPrivacyClearWriteSuppressionHoldForForegroundDetect()
        }

        if let viewController = window?.rootViewController as? ViewController {
            viewController.checkForPendingWidgetActions()
        }

        // Push latest visual + metadata so Dynamic Island / Lock Screen controls match
        // current PlayerVisualState immediately.
        RadioLiveActivityManager.shared.handleAppDidEnterForeground()
    }

    /// Entering background: keep widget liveness/snapshot fresh; auto-start LA when playing.
    ///
    /// Fire-and-forget: swipe-up Home can deliver ``sceneDidDisconnect`` while this Task is
    /// still queued. ``bumpWidgetLivenessTimestamp`` and live-chrome persist no-op once
    /// ``hasCompletedProcessExitSessionTeardown()`` is claimed so a late save cannot restore
    /// interactive Connecting after sentinel `0`.
    ///
    /// - Parameter scene: The scene entering the background.
    /// - SeeAlso: ``RadioLiveActivityManager/handleAppWillEnterBackground()``,
    ///   ``SharedPlayerManager/hasCompletedProcessExitSessionTeardown()``,
    ///   ``SharedPlayerManager/bumpWidgetLivenessTimestamp(policy:minInterval:)``
    func sceneDidEnterBackground(_ scene: UIScene) {
        Task {
            await SharedPlayerManager.shared.recordWidgetLiveness()
            await SharedPlayerManager.shared.saveCurrentState()
        }

        // Documented auto-start path when audio is playing. Manager owns the Activity request.
        RadioLiveActivityManager.shared.handleAppWillEnterBackground()

        #if DEBUG
        print("[SceneDelegate] Saved state for widget on background + forwarded LA background handling")
        #endif
    }

    /// Opened via `lutheranradio://` while the app is already running.
    ///
    /// Uses the same classification as launch. A foreign app can still bring this
    /// process forward; only host `open` continues into the resurrection check.
    ///
    /// - SeeAlso: ``IncomingLutheranRadioLinkClassification/classify(_:)``,
    ///   ``scene(_:willConnectTo:options:)``
    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard let url = URLContexts.first?.url else { return }
        // Same classification as launch. Do not branch on host before classify.
        let disposition = IncomingLutheranRadioLinkClassification.classify(url)
        applyIncomingLink(disposition, in: scene)
    }

    /// Acts on a classification result. Only ``IncomingLutheranRadioLink/foregroundOpen``
    /// calls ``ViewController/handleOpenFromLiveActivity()``.
    ///
    /// `open` foregrounds the app and runs the resurrection check. It does not
    /// request play. Presentable cold auto-play, when sticky intent is absent,
    /// still belongs to become-active, not to this link.
    ///
    /// - Parameters:
    ///   - disposition: Result of ``IncomingLutheranRadioLinkClassification/classify(_:)``.
    ///   - scene: Scene whose root view controller receives an accepted open.
    /// - SeeAlso: ``IncomingLutheranRadioLinkClassification/classify(_:)``,
    ///   ``ViewController/handleOpenFromLiveActivity()``, ``rootViewController(in:)``
    private func applyIncomingLink(_ disposition: IncomingLutheranRadioLink, in scene: UIScene) {
        guard disposition == .foregroundOpen else { return }
        rootViewController(in: scene)?.handleOpenFromLiveActivity()
    }

    /// Resolves the root ``ViewController`` that receives an accepted `open` link.
    ///
    /// Prefers the supplied scene's window (avoids races when `self.window` is stale during
    /// early open events). Falls back to ``window``.
    ///
    /// - Parameter scene: Scene associated with the current URL or lifecycle event.
    /// - Returns: Root ViewController when it is the expected type.
    /// - SeeAlso: ``applyIncomingLink(_:in:)``
    private func rootViewController(in scene: UIScene? = nil) -> ViewController? {
        if let windowScene = scene as? UIWindowScene,
           let vc = windowScene.windows.first?.rootViewController as? ViewController {
            return vc
        }
        return window?.rootViewController as? ViewController
    }
}

