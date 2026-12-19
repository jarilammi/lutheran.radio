//
//  CellularPermissionManager.swift
//  Lutheran Radio
//
//  Extracted manager for cellular / metered data usage permission state, persistence,
//  purge of the retired pre-ternary boolean, per-launch prompting discipline, and
//  the 3-choice decision logic.
//
//  Ownership: main-app UI surface only (ViewController hosts the alert). No App Group,
//  security, streaming, or URL logic.
//
//  Durable preference SSOT: UserDefaults.standard key `cellularDataPermission`
//  (`ask` / `alwaysAllow` / `sessionAllow`). The retired key
//  `hasDismissedDataUsageNotification` is purge-only: launch deletes it when present
//  and never reads it as a preference. A missing ternary key is `.ask`.
//
//  Created by Jari Lammi on 15.6.2025.
//

import Foundation

/// Owns all state, persistence, retired-key purge, and decision logic for the cellular data usage prompt.
///
/// - The 3 persistent choices reduce alert fatigue vs the prior once-per-launch boolean.
/// - "Not Now" choice causes stopPlayback() (routed by caller through SharedPlayerManager SSOT).
/// - Per-launch flags (session allow + prompted guard) are reset at cold launch.
/// - Load: `cellularDataPermission` is the only preference source. A missing or unknown
///   value is `.ask`. The retired `hasDismissedDataUsageNotification` key is deleted when
///   present and is never restored as `.alwaysAllow`.
/// - Durable writes always target the ternary key only — never write the retired bool.
/// - No security, streaming, or URL logic here. UI presentation of the alert remains on the
///   host (`ViewController`), which observes expensive-path samples from
///   `DirectStreamingPlayer.onNetworkPathChange` (engine owns the sole free-running path monitor).
///
/// - Important: Do not reintroduce writes or preference reads of
///   `hasDismissedDataUsageNotification`. Keep the purge so leftover installs lose the
///   retired key on the next launch.
/// - SeeAlso: `ViewController` path observation / expensive-path prompt presentation;
///   `DirectStreamingPlayer.onNetworkPathChange`;
///   `CODING_AGENT.md` (canonical citations — use production key/method names only).
@MainActor
final class CellularPermissionManager {

    // MARK: - Permission States (public for any future settings surface)

    /// Ternary cellular data preference stored under `cellularDataPermission`.
    enum CellularDataPermission: String {
        case ask
        case alwaysAllow
        case sessionAllow
    }

    // MARK: - Private Keys

    /// `UserDefaults.standard` keys. Ternary is the only durable write target; the retired
    /// boolean is purge-only and is removed on launch when present.
    private enum UserDefaultsKeys {
        static let cellularDataPermission = "cellularDataPermission"
        /// Retired pre-ternary "Don't show again" flag. Never read as a preference; purged on launch.
        static let hasDismissedDataUsageNotification = "hasDismissedDataUsageNotification"
    }

    // MARK: - Observable State (read-only to callers; mutated only via the explicit setters + reset)

    private(set) var currentPermission: CellularDataPermission = .ask
    private(set) var hasAllowedThisSession = false
    private(set) var hasPromptedThisLaunch = false

    // MARK: - Initialization

    init() {
        loadPersistedPermission()
        // Per-launch flags start false (explicit resetPerLaunchFlags() is called by owner at launch time
        // for clarity; the stored properties default to false and load only touches persisted permission).
    }

    // MARK: - Load + retired-key purge (called once at init)

    /// Loads `cellularDataPermission`, defaulting to `.ask` when the key is absent or unknown.
    ///
    /// - Postcondition: `currentPermission` reflects the ternary key, or `.ask`. Any present
    ///   retired dismissed key is removed. The retired boolean is not consulted.
    private func loadPersistedPermission() {
        let ud = UserDefaults.standard

        if let raw = ud.string(forKey: UserDefaultsKeys.cellularDataPermission),
           let perm = CellularDataPermission(rawValue: raw) {
            currentPermission = perm
        } else {
            currentPermission = .ask
        }

        // Retired boolean is leftover residue. Delete it; do not seed Always Allow from it.
        removeLegacyDismissedFlagIfPresent(from: ud)
    }

    /// Removes `hasDismissedDataUsageNotification` when present.
    ///
    /// - Note: Called after ternary load and from `setAlwaysAllow()` so leftover installs
    ///   clean up without waiting for a reinstall. Safe no-op when the key is already absent.
    private func removeLegacyDismissedFlagIfPresent(from ud: UserDefaults) {
        guard ud.object(forKey: UserDefaultsKeys.hasDismissedDataUsageNotification) != nil else { return }
        ud.removeObject(forKey: UserDefaultsKeys.hasDismissedDataUsageNotification)
    }

    // MARK: - Launch-time reset (owner calls this early, e.g. viewDidLoad before network monitoring)

    /// Resets the in-memory per-launch guards so that:
    /// - .ask users see the prompt again on next cold launch while on cellular.
    /// - .sessionAllow users get exactly one prompt opportunity per launch.
    func resetPerLaunchFlags() {
        hasAllowedThisSession = false
        hasPromptedThisLaunch = false
    }

    // MARK: - Decision (called from the expensive-network branch inside the path handler)

    /// Returns whether the 3-choice alert should be presented for the current expensive path event.
    /// The caller is responsible for also calling `markPromptedThisLaunch()` immediately before/after showing.
    func shouldShowPrompt(isConnected: Bool, isExpensive: Bool) -> Bool {
        guard isConnected && isExpensive else { return false }
        if hasPromptedThisLaunch { return false }

        switch currentPermission {
        case .alwaysAllow:
            return false
        case .sessionAllow:
            return !hasAllowedThisSession
        case .ask:
            return true
        }
    }

    func markPromptedThisLaunch() {
        hasPromptedThisLaunch = true
    }

    // MARK: - User Choice Recorders (called from alert action handlers in owner)

    /// Persists `.alwaysAllow` to the ternary key only (no write of the retired bool).
    ///
    /// - Postcondition: `cellularDataPermission == alwaysAllow`; retired dismissed key is absent.
    func setAlwaysAllow() {
        currentPermission = .alwaysAllow
        let ud = UserDefaults.standard
        ud.set(CellularDataPermission.alwaysAllow.rawValue, forKey: UserDefaultsKeys.cellularDataPermission)
        // Single durable write path is the ternary. Drop any residual retired flag; do not write it.
        removeLegacyDismissedFlagIfPresent(from: ud)
        hasAllowedThisSession = false // irrelevant for always
    }

    func setSessionAllow() {
        currentPermission = .sessionAllow
        UserDefaults.standard.set(CellularDataPermission.sessionAllow.rawValue, forKey: UserDefaultsKeys.cellularDataPermission)
        hasAllowedThisSession = true
    }

    func setAsk() {
        currentPermission = .ask
        UserDefaults.standard.set(CellularDataPermission.ask.rawValue, forKey: UserDefaultsKeys.cellularDataPermission)
        // hasAllowedThisSession remains as-is (will be cleared on next reset or not relevant)
    }
}
