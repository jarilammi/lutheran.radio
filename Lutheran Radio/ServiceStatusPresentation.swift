//
//  ServiceStatusPresentation.swift
//  Lutheran Radio
//
//  Created by Jari Lammi on 26.12.2026.
//
//  Main-app mapping from an informational ``ServiceStatus`` to one catalog line.
//  The DNS record never contributes display text. A nil status leaves today's
//  failure wording unchanged. Widget and Live Activity do not read this.
//
//  The lookup never gates Play. Play does not wait for, or read, this line.
//
//  - SeeAlso: ``ServiceStatus``, ``ServiceStatusLookup``, ``PlayerViewModel``,
//    ``RadioPlayerCoordinator/handleStatusChange(_:reasonKey:)``,
//    docs/Service-Status-TXT.md
//

import Foundation
import Core
import WidgetSurface

/// Catalog mapping for the informational failure line on the main player window.
enum ServiceStatusPresentation {
    /// Localizable key for one of the three states. Nil stays nil.
    static func localizationKey(for status: ServiceStatus?) -> String? {
        switch status {
        case .security:
            return "service_status_security"
        case .outage:
            return "service_status_outage"
        case .closed:
            return "service_status_closed"
        case nil:
            return nil
        @unknown default:
            return nil
        }
    }

    /// Localized line for the main window. Nil leaves the failure UI unchanged.
    static func line(for status: ServiceStatus?) -> String? {
        switch status {
        case .security:
            return String(localized: "service_status_security", table: "Localizable")
        case .outage:
            return String(localized: "service_status_outage", table: "Localizable")
        case .closed:
            return String(localized: "service_status_closed", table: "Localizable")
        case nil:
            return nil
        @unknown default:
            return nil
        }
    }

    /// Failure pill text plus an optional extra line.
    ///
    /// A nil status returns `existingFailureText` unchanged.
    static func displayedFailure(
        existingFailureText: String,
        status: ServiceStatus?
    ) -> (pill: String, extraLine: String?) {
        (existingFailureText, line(for: status))
    }
}

/// When the main player may start the informational lookup.
///
/// The lookup starts only after a terminal failure the listener already sees.
/// Launch, play, background, widget, App Intents, Siri, and Live Activity do
/// not start it.
enum ServiceStatusLookupTrigger {
    /// Listener-visible terminal failure keys. Recovery-window ICY noise is excluded
    /// by ``shouldStartLookup(reasonKey:isInInitialRecoveryWindow:isApplicationActive:isUITestMode:visualState:)``.
    static let terminalFailureReasonKeys: Set<String> = [
        "status_failed",
        "status_security_failed",
        "status_stream_unavailable",
        "status_no_internet",
        "status_crowded",
        "status_resource",
        "status_ssl_transition",
        "status_check_date_time",
    ]

    /// Catalog key for a classified stream failure the informational trigger can match.
    ///
    /// ``StreamErrorType/statusString`` is localized display text. The trigger
    /// matches exact keys such as `status_failed`.
    static func terminalReasonKey(for errorType: StreamErrorType) -> String {
        switch errorType {
        case .securityFailure:
            return "status_security_failed"
        case .permanentFailure:
            return "status_failed"
        case .transientFailure, .unknown:
            return "status_failed"
        @unknown default:
            return "status_failed"
        }
    }

    /// Keys and visuals that mean playback recovered, so the line must disappear.
    ///
    /// `status_stopped` does not clear: failure teardown emits that key after the
    /// listener already sees the failure. Connecting / `.prePlay` also do not
    /// clear, so a leftover Connecting paint cannot hide a still-visible failure.
    /// `.userPaused` does not clear: failure chrome and an explicit pause share
    /// that glyph. Playing, privacy clear, and a delivered `status_paused` hide
    /// the line. The pause control itself does not emit `status_paused`;
    /// ``SharedPlayerManager/stop()`` hides the line on listener pause.
    /// Path loss uses ``SharedPlayerManager/stopForNetworkPathLoss()`` and
    /// leaves a still-visible no-internet line in place.
    static func shouldClear(
        reasonKey: String?,
        visualState: PlayerVisualState?
    ) -> Bool {
        switch reasonKey {
        case "status_playing", "status_paused", "status_paused_call":
            return true
        default:
            break
        }
        switch visualState {
        case .playing, .cleared:
            return true
        default:
            return false
        }
    }

    /// True when the main-window pill is already showing a terminal failure.
    ///
    /// Connecting (`.prePlay`), playing, thermal pause, and privacy clear are
    /// not that chrome. Grey `.userPaused` is the failure pause, the clock
    /// word, and Crowded / Resource. `.securityLocked` is the security lock.
    /// A later Connecting paint must not hide a line that is already showing;
    /// that clear rule stays on ``shouldClear(reasonKey:visualState:)``.
    static func isFailureChromeVisible(_ visualState: PlayerVisualState?) -> Bool {
        switch visualState {
        case .userPaused, .securityLocked:
            return true
        default:
            return false
        }
    }

    /// True only after a terminal failure is already visible on the active main window.
    ///
    /// A matching key while chrome is still Connecting does not start the lookup.
    /// The same visible-failure gate applies to every start key, including
    /// `status_security_failed` and `status_check_date_time`.
    static func shouldStartLookup(
        reasonKey: String?,
        isInInitialRecoveryWindow: Bool,
        isApplicationActive: Bool,
        isUITestMode: Bool,
        visualState: PlayerVisualState?
    ) -> Bool {
        guard isApplicationActive, !isUITestMode, let reasonKey else { return false }
        guard terminalFailureReasonKeys.contains(reasonKey) else { return false }
        guard isFailureChromeVisible(visualState) else { return false }
        if isInInitialRecoveryWindow,
           reasonKey == "status_failed" || reasonKey == "status_stream_unavailable" {
            return false
        }
        return true
    }
}
