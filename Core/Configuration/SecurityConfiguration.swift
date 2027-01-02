//
//  SecurityConfiguration.swift
//  Core
//
//  Single source of truth for every security constant and networking policy.
//
//  This file owns:
//  - The embedded `expectedSecurityModel` ("hopeisland")
//  - Authoritative certificate fingerprints (DER digest form)
//  - Transition window + time-skew parameters
//  - Distinct cache durations: `modelCacheDuration` (DNS TXT success, 1 h) and
//    `certificateValidationCacheDuration` (runtime pin-result success, 10 min)
//  - Streaming media apex list (`preferredStreamingDomainSuffixes` — sole active
//    apex: `siikkari.net`) and DNS TXT security-model host list
//  - DNSSEC streaming policy (`requiresDNSSECValidationForStreaming`)
//  - The factory `makeSecureEphemeralConfiguration()` used by all streaming paths.
//    Protected sessions require TLS 1.3 (`tlsMinimumSupportedProtocolVersion`).
//    No maximum version is set.
//  - IANA root KeyDigest anchors, compiled IANA root hints, and pinned DoH resolver SPKIs
//  - Iterative authoritative-walk caps (UDP timeout, host budget, name servers, queries)
//  - The media leaf SPKI (`pinnedMediaLeafSPKISHA256Base64`) for hosts under
//    `preferredStreamingDomainSuffixes`. The app Info.plist ATS entry must
//    equal it. It is not a DoH resolver pin.
//  - `makeVerifiedAddressRetryConfiguration()`, the only factory that clears
//    `requiresDNSSECValidation`, and only for addresses local verification accepted.
//    It does not call `applySecureNetworkingRequirements`. It still requires TLS 1.3.
//  - `verifiedAddressPinEvaluationLimit`, the cap on that retry's TLS verify wait
//
//  AGENT NOTE: Any new security constant, DNS policy knob, streaming-domain
//  preference, or secure-session helper must be added here (never duplicated in
//  DirectStreamingPlayer or elsewhere). Consumers obtain policy exclusively via
//  `SecurityConfiguration.current` or the static factory methods. Never point
//  certificate caching at `modelCacheDuration`.
//
//  Media vs TXT separation:
//  - Media / ping / resource-loader hosts use preferredStreamingDomainSuffixes only
//    (`siikkari.net`). Production data plane is european.siikkari.net /
//    livestream.siikkari.net and language hosts.
//  - securityModelDomains remains an independent ordered list for DNS TXT allow-list
//    queries (`securitymodels.siikkari.net` primary, then
//    `securitymodels.lutheranradio.eu`, then `securitymodels.lutheranradio.sk` backup).
//    Transient DNS failures advance the list (existing validator policy). Streaming
//    apex and TXT query hosts are separate SSOTs — do not assume they share apexes.
//
//  - SeeAlso: <doc:Security-Invariants>, <doc:Architecture>, SecurityModelValidator,
//    CertificateValidator, DirectStreamingPlayer (urlWithOptimalServer + resource loader)
//
//  Created by Jari Lammi on 18.3.2026.
//

import Foundation
// `tls_protocol_version.TLSv13` is a Security member. Member import visibility
// requires this import anywhere that floor is named.
import Security

/// One compiled IANA root server. Addresses are routing data, not trust anchors.
///
/// - SeeAlso: ``SecurityConfiguration/ianaRootHints``,
///   ``SecurityConfiguration/ianaRootTrustAnchors``
struct IANARootHint: Sendable, Equatable {
    var name: String
    var ipv4: String
    var ipv6: String
}

public struct SecurityConfiguration: Sendable {
    
    // MARK: - Security Model (DNS TXT validated)
    
    /// The embedded security model this app build enforces.
    ///
    /// This string **must** appear as a whole token in the comma-separated TXT
    /// record returned by ``securityModelDomains`` (queried by ``SecurityModelValidator``).
    /// Older names stay in the README Security Model History table and must not be reused.
    /// That table is the only record of Valid From, Valid Until, and App Version
    /// Introduced. Do not copy those cells into this comment. Valid From and Valid
    /// Until stay `(pending)` until the App Store publication commit for this name.
    /// App Version Introduced may already name the marketing version that first
    /// contains this string. Filling that cell does not publish the row. A DNS
    /// listing is not Valid From.
    ///
    /// If validation fails permanently, streaming is disabled for the lifetime of the process.
    ///
    /// - SeeAlso: ``<doc:Security-Invariants>``, ``SecurityModelValidator/validateSecurityModel()``,
    ///   README Security Model History
    public let expectedSecurityModel: String = "hopeisland"
    
    /// Primary domain queried for TXT record containing valid models (comma-separated).
    ///
    /// First entry in ``securityModelDomains``. Aligns with the media apex brand
    /// (`siikkari.net`). Live production allow-list is published here (DNSSEC-signed
    /// TXT + RRSIG). Transient DNS-SD failure / no-record responses still advance
    /// ``SecurityModelValidator`` down ``securityModelDomains`` without changing
    /// permanent-vs-transient semantics.
    ///
    /// Independent of ``preferredStreamingDomainSuffixes`` (media hosts vs TXT hosts
    /// are separate SSOTs even when both use the siikkari brand).
    let primarySecurityModelDomain: String = "securitymodels.siikkari.net"
    
    /// Secondary DNS TXT host (transient-only redundancy).
    ///
    /// Queried on **transient** failure of the primary only (existing validator
    /// policy — no permanent failure falls through). Mirrors the primary allow-list
    /// for resilience across apexes. The allow-list is published on
    /// `lutheranradio.eu` (DNSSEC-signed TXT + RRSIG).
    let secondarySecurityModelDomain: String = "securitymodels.lutheranradio.eu"
    
    /// Final backup domain for redundancy (different TLD / apex).
    ///
    /// Queried only on transient failure of earlier hosts (see ``SecurityModelValidator``).
    /// Long-standing DNS TXT backup — not a streaming media apex.
    let backupSecurityModelDomain: String = "securitymodels.lutheranradio.sk"
    
    /// DNS TXT security-model hosts in query priority order (primary → secondary → backup).
    ///
    /// Computed property to avoid Swift property initializer ordering issues.
    /// This list is **not** the same as ``preferredStreamingDomainSuffixes``: TXT
    /// validation hosts and media host preference are separate SSOTs.
    ///
    /// Transient DNS errors (including unimplemented / empty primary) advance to the
    /// next entry; an authoritative “model not in TXT” on a responding domain remains
    /// permanent and does **not** continue the list (existing validator contract).
    ///
    /// - SeeAlso: ``preferredStreamingDomainSuffixes``, ``SecurityModelValidator``
    var securityModelDomains: [String] {
        [
            primarySecurityModelDomain,
            secondarySecurityModelDomain,
            backupSecurityModelDomain
        ]
    }

    /// Informational service-status TXT owner.
    ///
    /// Independent of ``securityModelDomains`` and ``preferredStreamingDomainSuffixes``.
    /// ``ServiceStatusLookup`` queries this one name after a terminal playback failure
    /// the listener already sees. The answer never gates, delays, or retries playback.
    /// The zone must be DNSSEC-signed. Absence of the record is normal.
    ///
    /// - SeeAlso: ``ServiceStatusLookup``, ``ServiceStatus``, docs/Service-Status-TXT.md
    public let serviceStatusDomain: String = "servicestatus.siikkari.net"
    
    // MARK: - Streaming Domain Preference (media apex SSOT)
    
    /// Apex domain suffixes for media / ping / certificate-validation hosts.
    ///
    /// Sole active media apex (production data plane confirmed on
    /// `european.siikkari.net`, `livestream.siikkari.net`, and language hosts):
    /// 1. `siikkari.net` — SSL streaming apex for this app build
    ///
    /// The list remains ordered so a future second apex can be added as an
    /// explicit preference without call-site rewrites. Streaming uses
    /// `siikkari.net` only. DNS TXT allow-list hosts stay on ``securityModelDomains``
    /// (`securitymodels.lutheranradio.eu` / `.lutheranradio.sk`) and are unrelated.
    ///
    /// **Security Invariant:** Host matching for DNSSEC session policy
    /// (``hostRequiresDNSSECValidation(_:)`` / ``isProtectedStreamingHost(_:)``)
    /// must cover **every** suffix in this list. Do not hard-code apex strings in
    /// `DirectStreamingPlayer`, resource loader, or tests — read this SSOT.
    ///
    /// **Operational requirements** for the media apex: leaf (or multi-SAN) coverage
    /// for `*.siikkari.net`, ``pinnedMediaLeafSPKISHA256Base64`` (the same bytes
    /// as the `NSPinnedDomains` SPKI for that apex in the app Info.plist), and
    /// the live leaf DER in ``pinnedFingerprintDigests``.
    ///
    /// - SeeAlso: ``securityModelDomains``, ``hostRequiresDNSSECValidation(_:)``,
    ///   ``streamingHostCandidates(leadingLabel:)``, ``<doc:Security-Invariants>``
    public var preferredStreamingDomainSuffixes: [String] {
        [
            "siikkari.net"
        ]
    }
    
    /// Active streaming apex (first element of ``preferredStreamingDomainSuffixes``).
    ///
    /// Today identical to the only list entry (`siikkari.net`). Prefer
    /// ``streamingHostCandidates(leadingLabel:)`` when building hosts so callers
    /// stay list-driven if a second apex is ever re-added.
    public var preferredStreamingDomainSuffix: String {
        // SAFETY: The ordered list is a compile-time constant with ≥1 entry; first is defined.
        preferredStreamingDomainSuffixes[0]
    }
    
    /// Whether `host` is a bare apex or subdomain under any preferred streaming suffix.
    ///
    /// Leading and trailing `.` are removed before the comparison. The resource loader
    /// reads `URL.host`, which keeps a trailing dot on an absolute name, and passes that
    /// string to ``hostRequiresDNSSECValidation(_:)``. Without this trim the name missed
    /// the DNSSEC session and the certificate check.
    ///
    /// An empty name, or a name that is only dots, is not protected. A label that merely
    /// ends with the apex text (`evil-siikkari.net`) or that continues past it
    /// (`siikkari.net.evil.example`) is not protected, with or without a trailing dot.
    ///
    /// - Parameter host: Hostname. Comparison is case-insensitive after the dot trim.
    /// - Returns: `true` if the host is covered by streaming DNSSEC / secure-session policy.
    /// - Important: The media public-key check trims the same characters before it calls
    ///   this method. Keep the two trims identical. An empty host is not the DNS root.
    /// - SeeAlso: ``hostRequiresDNSSECValidation(_:)``, ``preferredStreamingDomainSuffixes``,
    ///   ``<doc:Security-Invariants>``
    public func isProtectedStreamingHost(_ host: String) -> Bool {
        // SECURITY: Same leading/trailing "." trim as AppTransportSecurityPins
        // (CharacterSet of "." only). No shared helper. Blank or dots-only stays
        // unprotected. Do not reuse DNSName: an empty presentation name is the DNS root.
        let normalized = host.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !normalized.isEmpty else { return false }
        let h = normalized.lowercased()
        for suffix in preferredStreamingDomainSuffixes {
            if h == suffix || h.hasSuffix("." + suffix) {
                return true
            }
        }
        return false
    }
    
    /// Candidate hostnames for a single leading label under each preferred apex, in order.
    ///
    /// Example: `leadingLabel` `"english-eu"` → `["english-eu.siikkari.net"]`.
    ///
    /// Use this when building stream / ping / HEAD URLs so callers stay list-driven
    /// without hard-coding domain strings.
    ///
    /// - Parameter leadingLabel: Subdomain label(s) before the apex (no trailing dot).
    /// - Returns: Host strings in ``preferredStreamingDomainSuffixes`` order.
    /// - Precondition: `leadingLabel` is non-empty and does not include a scheme or path.
    public func streamingHostCandidates(leadingLabel: String) -> [String] {
        preferredStreamingDomainSuffixes.map { suffix in
            "\(leadingLabel).\(suffix)"
        }
    }
    
    /// Cache duration for **successful** DNS TXT security-model validation only.
    ///
    /// After this interval, ``SecurityModelValidator`` re-queries the TXT record.
    /// Failures are never cached. This value must **not** be reused for certificate
    /// validation — use ``certificateValidationCacheDuration`` instead.
    ///
    /// - Important: Distinct from runtime certificate pin-result caching. Coupling the
    ///   two previously caused a 1-hour cert cache while permanent docs specified 10 minutes.
    /// - SeeAlso: ``SecurityModelValidator``, ``certificateValidationCacheDuration``,
    ///   ``<doc:Security-Invariants>``
    let modelCacheDuration: TimeInterval = 3_600  // 1 hour
    
    
    // MARK: - Certificate Pinning (runtime full-chain validation)
    
    /// How long a **successful** runtime full-certificate pin result may skip system trust evaluation.
    ///
    /// ``CertificateValidator`` may skip ``SecTrustEvaluateWithError`` for this
    /// interval only when the leaf just presented still matches
    /// ``pinnedFingerprintDigests``. A different leaf is evaluated again, including
    /// the transition window. Failures and transition-window leniency accepts are
    /// not reused as a pin match. Periodic HEAD revalidation in the streaming
    /// engine (``DirectStreamingPlayer``) uses the same duration so proactive
    /// checks and challenge-path caching stay aligned.
    ///
    /// - Note: Independent of ``modelCacheDuration`` (DNS TXT success cache = 1 hour).
    /// - Important: Never hard-code 600 / 10 minutes at call sites; read this constant.
    /// - SeeAlso: ``CertificateValidator``, ``modelCacheDuration``, ``<doc:Security-Invariants>``,
    ///   ``<doc:Architecture>``
    public let certificateValidationCacheDuration: TimeInterval = 600  // 10 minutes

    /// How long the verified-address TLS verify callback waits for the pin check.
    ///
    /// ``VerifiedAddressHTTPSProtocol`` blocks `radio.lutheran.verified-address` until
    /// ``CertificateValidator/validateStreamingServerTrust(_:host:)`` finishes or this
    /// interval elapses. `sec_protocol_verify_complete_t` is non-escaping and wider
    /// than a pointer, so the callback cannot store it and resume later. Expiry
    /// rejects that handshake. The peer certificates are copied into a private
    /// `SecTrust` before the wait. A result that arrives after expiry does not
    /// accept the handshake.
    ///
    /// Ten seconds is inside the shortest flag-off request timeout
    /// (``ProtectedHostHTTPS/defaultRetryTimeout``, 15 s). `stopLoading` uses the
    /// same serial queue as the verify callback, so the wait has to end first.
    /// Streaming retries use a longer request timeout. This value is not the 5 s
    /// DNS TXT watchdog in ``SecurityModelValidator`` and not
    /// ``certificateValidationCacheDuration``.
    ///
    /// - Important: Do not lengthen this to match a 60 s streaming request timeout.
    ///   The queue stays blocked for this long.
    /// - SeeAlso: ``makeVerifiedAddressRetryConfiguration()``,
    ///   ``certificateValidationCacheDuration``, ``<doc:Security-Invariants>`` Invariant 2
    public let verifiedAddressPinEvaluationLimit: TimeInterval = 10
    
    /// Live leaf DER SHA-256 for the sole production media apex (`CN=*.siikkari.net`).
    ///
    /// Verified against `european.siikkari.net` and `livestream.siikkari.net` (same wildcard leaf).
    /// This is the **only** runtime full-certificate pin in production. The retired
    /// leaf (`CC:F7:…:3D:CC`) is intentionally **not** accepted.
    /// Keeping a retired leaf on the acceptance list would enlarge the set of valid certificates
    /// without operational need.
    ///
    /// Operator verify:
    /// ```bash
    /// openssl s_client -connect livestream.siikkari.net:443 -servername livestream.siikkari.net < /dev/null 2>/dev/null \
    /// | openssl x509 -outform DER | openssl dgst -sha256
    /// ```
    /// Expected lowercase hex: `32825e978cf71ff10cf6809d2d15c81daa856528f467d6e51b6f7a5fb21870cd`
    ///
    /// - SeeAlso: ``pinnedFingerprintDigests``, ``preferredStreamingDomainSuffixes``,
    ///   ``pinnedMediaLeafSPKISHA256Base64``
    private static let pinnedLeafFingerprintHex =
        "32:82:5E:97:8C:F7:1F:F1:0C:F6:80:9D:2D:15:C8:1D:AA:85:65:28:F4:67:D6:E5:1B:6F:7A:5F:B2:18:70:CD"
    
    /// SHA-256 digest of the sole production leaf certificate DER (`*.siikkari.net`).
    ///
    /// - Important: Never duplicate or override this value elsewhere in the codebase.
    /// - Note: ``CertificateValidator`` accepts **any** digest in ``pinnedFingerprintDigests``.
    ///   Today the list is a single entry (this digest). Prefer that list for membership checks
    ///   so rotation can append a new leaf without call-site rewrites.
    /// - SeeAlso: ``pinnedFingerprintDigests``, ``<doc:Security-Invariants>``
    let pinnedLeafFingerprintDigest: CertificateFingerprint = {
        // SAFETY: `pinnedLeafFingerprintHex` is a compile-time constant validated at first access.
        guard let digest = CertificateFingerprint(colonHexUppercase: pinnedLeafFingerprintHex) else {
            fatalError("Invalid pinnedLeafFingerprintHex in SecurityConfiguration")
        }
        return digest
    }()
    
    /// Alias for the sole live preferred-apex leaf pin (same value as ``pinnedLeafFingerprintDigest``).
    ///
    /// Retained so operator docs and SeeAlso links that name the siikkari-specific symbol still resolve.
    /// Do not reintroduce a second, distinct digest here without a coordinated rotation.
    ///
    /// - SeeAlso: ``pinnedFingerprintDigests``, ``pinnedLeafFingerprintDigest``
    var pinnedSiikkariLeafFingerprintDigest: CertificateFingerprint {
        pinnedLeafFingerprintDigest
    }
    
    /// Colon-hex view of ``pinnedLeafFingerprintDigest`` (documentation / external tooling).
    public var pinnedLeafFingerprint: String {
        pinnedLeafFingerprintDigest.colonHexUppercase
    }
    
    /// Colon-hex view of ``pinnedSiikkariLeafFingerprintDigest`` (operator / openssl parity).
    ///
    /// Identical to ``pinnedLeafFingerprint`` while the sole production pin is the siikkari leaf.
    public var pinnedSiikkariLeafFingerprint: String {
        pinnedSiikkariLeafFingerprintDigest.colonHexUppercase
    }
    
    /// Acceptable leaf certificate SHA-256 digests used by ``CertificateValidator``.
    ///
    /// Production acceptance is **only** the live preferred streaming apex leaf
    /// (``pinnedLeafFingerprintDigest`` / ``pinnedSiikkariLeafFingerprintDigest`` —
    /// `*.siikkari.net`). Retired leaves must not remain on this list:
    /// that would accept certificates the media plane no longer serves and expand
    /// the MITM target set without benefit.
    ///
    /// Exposed as an array (not a `Set`) so comparison walks pins without hash short-circuits
    /// and a future rotation can **append** the next leaf for a deliberate overlap window
    /// without removing the current pin during that window. Drop retired digests once the old leaf
    /// is no longer operationally required.
    ///
    /// **Security Invariant:** Runtime validation must succeed against this list for media hosts
    /// under ``preferredStreamingDomainSuffixes``. Do not hard-code digests outside this file.
    ///
    /// - SeeAlso: ``CertificateValidator/validateServerTrust(_:)``, ``<doc:Security-Invariants>``,
    ///   ``preferredStreamingDomainSuffixes``
    var pinnedFingerprintDigests: [CertificateFingerprint] {
        [
            pinnedLeafFingerprintDigest
        ]
    }
    
    /// Colon-hex fingerprints (derived from ``pinnedFingerprintDigests``).
    ///
    /// - SeeAlso: ``<doc:Security-Invariants>``, ``CertificateValidator/validateServerTrust(_:)``
    public var pinnedFingerprints: Set<String> {
        Set(pinnedFingerprintDigests.map(\.colonHexUppercase))
    }
    
    
    // MARK: - Certificate Transition Window
    
    /// Start of the grace period before the next preferred-apex leaf expiry/rotation.
    ///
    /// During this window: runtime pinning failures may be lenient (fall back to ATS),
    /// subject to ``maxAllowedTimeSkew`` and ``CertificateValidator`` process flags.
    ///
    /// **Anchored to live `*.siikkari.net` leaf** (`CN=*.siikkari.net` on
    /// `livestream.siikkari.net` / `european.siikkari.net`):
    /// - `notAfter` = **2027-02-10 23:59:59 GMT** (operator verify via openssl)
    /// - Window start is intentionally **2027-01-01 00:00:00 GMT** (calendar-month
    ///   lead-in before expiry, slightly longer than a strict 30-day window)
    ///
    /// The instant is Gregorian GMT, built in this file and not with ``Calendar.current``.
    /// A non-Gregorian device calendar would reinterpret year 2027.
    ///
    /// Outside this window, ``pinnedFingerprintDigests`` membership is the
    /// normal acceptance path; leniency is only needed when rotating to a leaf
    /// not yet on the pin list (or when ATS SPKI still matches during rotation).
    ///
    /// - SeeAlso: ``transitionWindowEnd``, ``isInTransitionWindow``, ``<doc:Security-Invariants>``,
    ///   README “Streaming Media Apex and Certificate Pins”
    let transitionWindowStart: Date = gregorianGMTDate(
        year: 2027, month: 1, day: 1,
        hour: 0, minute: 0, second: 0,
        fallback: .distantFuture
    )
    
    /// End of the transition window (inclusive), aligned with live leaf `notAfter`.
    ///
    /// After this date: strict runtime pinning enforcement (no ATS leniency on pin mismatch).
    /// Must stay in sync with the current preferred-apex certificate expiry
    /// (`*.siikkari.net` → 2027-02-10 23:59:59 GMT until the next rotation).
    /// Same Gregorian GMT rule as ``transitionWindowStart``.
    ///
    /// - SeeAlso: ``transitionWindowStart``, ``isInTransitionWindow``
    let transitionWindowEnd: Date = gregorianGMTDate(
        year: 2027, month: 2, day: 10,
        hour: 23, minute: 59, second: 59,
        fallback: .distantPast
    )
    
    /// Whether `date` falls inside the certificate transition grace period.
    ///
    /// Bounds are the absolute Gregorian GMT instants ``transitionWindowStart`` and
    /// ``transitionWindowEnd``, not the device calendar or local time zone.
    ///
    /// - Parameter date: Device or server instant to test. Callers that compare
    ///   device time with an HTTP `Date` header must pass each instant explicitly
    ///   so both sides use the same bounds.
    /// - Returns: `true` when `date` is inside the inclusive window.
    /// - SeeAlso: ``isInTransitionWindow``, ``<doc:Security-Invariants>`` Invariant 4
    public func isInTransitionWindow(at date: Date) -> Bool {
        date >= transitionWindowStart && date <= transitionWindowEnd
    }
    
    /// Whether the current device date falls inside the certificate transition grace period.
    ///
    /// During this window, ``CertificateValidator`` may (under strict additional conditions)
    /// accept a certificate whose fingerprint does not match ``pinnedFingerprintDigests``.
    ///
    /// The window is defined by ``transitionWindowStart`` and ``transitionWindowEnd``
    /// (currently **2027-01-01** through **2027-02-10** GMT, keyed to the live
    /// `*.siikkari.net` leaf expiry). Time-skew protection (``maxAllowedTimeSkew``)
    /// can disable leniency even inside the window.
    ///
    /// - SeeAlso: ``isInTransitionWindow(at:)``, ``<doc:Security-Invariants>``, ``CertificateValidator``
    public var isInTransitionWindow: Bool {
        isInTransitionWindow(at: Date())
    }
    
    /// Gregorian GMT instant for transition-window bounds.
    ///
    /// ``Calendar.current`` follows the device calendar identifier. Buddhist,
    /// Japanese, Hebrew, Islamic, and Chinese calendars reinterpret year 2027
    /// and move this window by centuries, so leniency would not match the
    /// documented GMT lead-in. The time zone is GMT so the instant does not
    /// follow the device zone either.
    ///
    /// `fallback` is fail-closed: a missing start uses ``Date.distantFuture`` and
    /// a missing end uses ``Date.distantPast``, which keeps the window empty.
    private static func gregorianGMTDate(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        second: Int,
        fallback: Date
    ) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        let gmt = TimeZone(secondsFromGMT: 0) ?? TimeZone.gmt
        calendar.timeZone = gmt
        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = gmt
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        return calendar.date(from: components) ?? fallback
    }
    
    
    // MARK: - Time Skew Protection
    
    /// Maximum allowed difference between device time and server Date header (seconds).
    /// If exceeded → disable transition leniency even inside window (anti-clock-manipulation).
    let maxAllowedTimeSkew: TimeInterval = 300  // ±5 minutes
    
    
    // MARK: - DNSSEC-Protected Streaming Resolution (requiresDNSSECValidation)
    
    /// When true, URLSession-based streaming, proactive certificate validation, and server-selection
    /// pings require that DNS resolutions for protected hosts are DNSSEC-validated.
    ///
    /// This is applied at the `URLSessionConfiguration` level via `requiresDNSSECValidation`.
    /// It provides authenticated DNS resolution (integrity + origin of the A/AAAA answers)
    /// before any TLS handshake or certificate pinning occurs.
    ///
    /// - Session-level only: the flag lives on the configuration, not individual requests.
    ///   All streaming-related sessions are short-lived or task-specific, so this is the
    ///   appropriate and Apple-recommended granularity (see WWDC guidance on DNS security).
    /// - Opt-in safe: the flag can be observed; when the local resolver cannot supply a
    ///   validated answer the affected `URLSession` task fails. Callers (e.g. DirectStreamingPlayer)
    ///   treat such failures as transient (retry / server failover) rather than permanent.
    /// - Complements, does not replace:
    ///   - `SecurityModelValidator` (low-level `kDNSServiceFlagsValidate` query; accept TXT only when `kDNSServiceFlagsSecure` is set)
    ///   - ATS SPKI pinning (Info.plist)
    ///   - `CertificateValidator` runtime full-DER pinning
    ///
    /// All production sessions that talk to protected streaming hosts
    /// (any apex in ``preferredStreamingDomainSuffixes``) for media or validation
    /// must be configured through the helpers below.
    ///
    /// - SeeAlso: ``applySecureNetworkingRequirements(to:)``, ``makeSecureEphemeralConfiguration()``,
    ///   ``preferredStreamingDomainSuffixes``, ``<doc:Security-Invariants>``,
    ///   DirectStreamingPlayer (resource loader + pings), CertificateValidator (HEAD validation path)
    public let requiresDNSSECValidationForStreaming: Bool = true
    
    /// Returns whether the supplied host is covered by streaming DNSSEC policy.
    ///
    /// Used by call sites to decide whether to obtain a secure session configuration.
    /// Matches bare apex and any subdomain under **every** entry of
    /// ``preferredStreamingDomainSuffixes`` (today `siikkari.net` only).
    /// ``isProtectedStreamingHost(_:)`` removes leading and trailing dots first, so an
    /// absolute hostname still takes the DNSSEC session. Never hard-code apex strings
    /// at call sites.
    ///
    /// - Parameter host: A hostname. Comparison is case-insensitive after the dot trim.
    /// - Returns: `true` for hosts whose DNS answers should be required to be DNSSEC-validated.
    /// - SeeAlso: ``isProtectedStreamingHost(_:)``, ``preferredStreamingDomainSuffixes``,
    ///   ``<doc:Security-Invariants>``
    public static func hostRequiresDNSSECValidation(_ host: String?) -> Bool {
        guard let h = host else { return false }
        return current.isProtectedStreamingHost(h)
    }
    
    /// Applies the current secure networking policy (TLS 1.3 floor, DNSSEC requirement, and cache/credential hardening)
    /// to an existing `URLSessionConfiguration`.
    ///
    /// Call this (or use the factory) for every session that will contact protected streaming hosts.
    /// Safe to call on any configuration; the method is intentionally side-effecting on the passed object
    /// because `URLSessionConfiguration` is a mutable bag of properties.
    ///
    /// Effects when ``requiresDNSSECValidationForStreaming`` is true:
    /// - `configuration.requiresDNSSECValidation = true`
    ///
    /// Always applied for sessions we create for protected hosts:
    /// - `tlsMinimumSupportedProtocolVersion = .TLSv13` (floor only; no maximum version, cipher suite, or other TLS option)
    /// - `urlCache = nil`
    /// - `requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData`
    /// - `urlCredentialStorage = nil`
    ///
    /// - Parameter configuration: The configuration that will be used to create a `URLSession`.
    ///   Typically an `.ephemeral` instance supplied by the caller so that per-call timeouts
    ///   and other tunables can still be set after this call.
    ///
    /// - Important: After calling this, further customize timeouts etc. Do not clear
    ///   `requiresDNSSECValidation` on this configuration. The only session that clears it is
    ///   ``makeVerifiedAddressRetryConfiguration()``, after local A/AAAA verification, for the
    ///   single DNSSEC-not-completed retry. That factory does not call this method, so it
    ///   sets the same TLS 1.3 floor on its own. Do not fold it back into this method:
    ///   doing so would turn DNSSEC on for the retry.
    ///
    /// - SeeAlso: ``makeSecureEphemeralConfiguration()``, ``makeVerifiedAddressRetryConfiguration()``,
    ///   ``hostRequiresDNSSECValidation(_:)``
    public func applySecureNetworkingRequirements(to configuration: URLSessionConfiguration) {
        // Cache and credential hardening (defense-in-depth for security-sensitive sessions).
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCredentialStorage = nil
        // Floor only. TLS 1.2 is refused. No maximum version is set.
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv13

        if requiresDNSSECValidationForStreaming {
            configuration.requiresDNSSECValidation = true
        }
    }
    
    /// Returns a fresh ephemeral `URLSessionConfiguration` with the current secure networking
    /// policy already applied.
    ///
    /// This is the recommended single place to obtain a baseline configuration for any
    /// networking that touches livestream or security model hosts.
    ///
    /// Callers are expected to layer additional settings (timeouts, connection limits, etc.)
    /// on the returned value before creating the `URLSession`.
    ///
    /// Example (typical streaming data session):
    /// ```swift
    /// let config = SecurityConfiguration.makeSecureEphemeralConfiguration()
    /// config.timeoutIntervalForRequest = 60
    /// config.timeoutIntervalForResource = 120
    /// let session = URLSession(configuration: config, delegate: myDelegate, delegateQueue: q)
    /// ```
    ///
    /// - Returns: An ephemeral configuration with `requiresDNSSECValidation` (when enabled),
    ///   a TLS 1.3 minimum (`tlsMinimumSupportedProtocolVersion`), and cache-disabling policy set.
    ///   No maximum TLS version is set. The verified-address retry does not use this factory.
    ///
    /// - SeeAlso: ``applySecureNetworkingRequirements(to:)``
    public static func makeSecureEphemeralConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        current.applySecureNetworkingRequirements(to: config)
        return config
    }

    /// Ephemeral configuration for the one verified-address retry.
    ///
    /// SECURITY: `requiresDNSSECValidation` is false only here. This factory does not call
    /// ``applySecureNetworkingRequirements(to:)`` and must stay that way: that method is what
    /// turns DNSSEC on. The TLS 1.3 floor is set on this configuration directly. No maximum
    /// version is set. Callers may use this
    /// after ``ProtectedHostHTTPS/allowsFlagOffRetry(error:verifiedAddressCount:alreadyRetried:)``
    /// accepted the error and local verification returned the addresses bound to the request.
    /// Cache and credential storage stay nil. ``requiresDNSSECValidationForStreaming`` is unchanged.
    ///
    /// - Returns: A configuration whose protocol list connects only to a verified address set,
    ///   with `tlsMinimumSupportedProtocolVersion` of TLS 1.3.
    /// - SeeAlso: ``makeSecureEphemeralConfiguration()``, ``<doc:Security-Invariants>`` Invariant 2
    public static func makeVerifiedAddressRetryConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCredentialStorage = nil
        config.requiresDNSSECValidation = false
        // Not via applySecureNetworkingRequirements: that call would set requiresDNSSECValidation.
        // Floor only. No maximum version is set.
        config.tlsMinimumSupportedProtocolVersion = .TLSv13
        config.protocolClasses = [VerifiedAddressHTTPSProtocol.self]
        return config
    }

    /// Current IANA root KeyDigests (DS SHA-256). Not the DNSKEY public keys.
    ///
    /// KSK-2024, key tag 38696, signs the root DNSKEY set as of 11 October 2026.
    /// That anchor has no compiled end. KSK-2017, key tag 20326, stopped signing
    /// that day. A self-signed revoked form still retires it early. The digest
    /// stays in this array after that. The revoked rdata does not match this
    /// digest: the REVOKE bit changes the flags, so the key tag and the digest
    /// of the published rdata differ from the stored anchor. 11 January 2027
    /// is not the signal. `trustUntil` on 20326 is the later backstop: at
    /// 2027-03-22 00:00:00 UTC and after, that anchor does not match, including
    /// when the store is empty.
    ///
    /// `validFrom` is still only the first instant the digest may be used:
    /// 2 February 2017 UTC for 20326, and 18 July 2024 UTC for 38696. It is not
    /// the signing-role change and it is not the retirement signal. `trustUntil`
    /// is not moved by ``maxAllowedTimeSkew`` or the certificate transition window.
    /// Root RRSIG inception and expiration are fetched live and are not recorded
    /// here. An RRSIG is not extended by those either.
    ///
    /// - SeeAlso: ``DNSSECTrustAnchor``, ``<doc:Security-Invariants>`` Invariant 1,
    ///   ``<doc:Security-Invariants>`` Invariant 5
    public let ianaRootTrustAnchors: [DNSSECTrustAnchor] = [
        DNSSECTrustAnchor(
            keyTag: 20326, // KSK-2017. Stopped signing the root DNSKEY set on 11 October 2026.
            algorithm: 8,
            digestType: 2,
            digest: Data([
                0xE0, 0x6D, 0x44, 0xB8, 0x0B, 0x8F, 0x1D, 0x39,
                0xA9, 0x5C, 0x0B, 0x0D, 0x7C, 0x65, 0xD0, 0x84,
                0x58, 0xE8, 0x80, 0x40, 0x9B, 0xBC, 0x68, 0x34,
                0x57, 0x10, 0x42, 0x37, 0xC7, 0xF8, 0xEC, 0x8D,
            ]),
            validFrom: 1_485_993_600, // 2017-02-02 00:00:00 UTC
            trustUntil: 1_805_673_600 // 2027-03-22 00:00:00 UTC. KSK-2017 leaves the root zone. Not 11 January 2027.
        ),
        DNSSECTrustAnchor(
            keyTag: 38696, // KSK-2024. Signs the root DNSKEY set as of 11 October 2026.
            algorithm: 8,
            digestType: 2,
            digest: Data([
                0x68, 0x3D, 0x2D, 0x0A, 0xCB, 0x8C, 0x9B, 0x71,
                0x2A, 0x19, 0x48, 0xB2, 0x7F, 0x74, 0x12, 0x19,
                0x29, 0x8D, 0x0A, 0x45, 0x0D, 0x61, 0x2C, 0x48,
                0x3A, 0xF4, 0x44, 0xA4, 0xC0, 0xFB, 0x2B, 0x16,
            ]),
            validFrom: 1_721_260_800 // 2024-07-18 00:00:00 UTC
        ),
    ]

    /// Pinned DNS-over-HTTPS resolvers used when the system TXT query produces zero callbacks.
    ///
    /// Order is the walk order. The first fetcher posts to every host. Each later
    /// fetcher is that one host alone, so ``dns.quad9.net`` is the last walk.
    /// SPKI values are SHA-256 of SubjectPublicKeyInfo, base64, measured the same way as
    /// ``pinnedMediaLeafSPKISHA256Base64``. They are not that media pin and not a
    /// substitute for ``pinnedFingerprintDigests``. One pin per host. A leaf that
    /// keeps its key does not change the pin. A new key fails that resolver's
    /// handshake, and the walk continues with the next host.
    ///
    /// The first pin is the leaf `security.cloudflare-dns.com` presented on
    /// 6 December 2026 (notBefore 23 September 2026 00:12:36 GMT, notAfter
    /// 9 April 2027 00:12:36 GMT). That hostname is Cloudflare's malware-blocking
    /// resolver. A blocked TXT is REFUSED, so the fetcher skips that host inside
    /// the same query. A blocked address is NOERROR `0.0.0.0` with no RRSIG, so
    /// verification fails and that walk ends. This key is not the
    /// `cloudflare-dns.com` leaf.
    ///
    /// The Quad9 pin is the leaf `dns.quad9.net` presented on 6 December 2026
    /// (notAfter 31 January 2027 23:59:59 GMT). That hostname is Quad9's
    /// threat-blocking resolver. A policy block is a well-formed DNS message, so
    /// the walk verifies it instead of skipping that host inside the same query.
    ///
    /// - SeeAlso: ``PinnedDoHResolver``, ``PinnedDoHFetcher/resolverWalkFetchers()``,
    ///   ``<doc:Security-Invariants>`` Invariant 1
    public let pinnedDoHResolvers: [PinnedDoHResolver] = [
        PinnedDoHResolver(
            host: "security.cloudflare-dns.com",
            spkiSHA256Base64: "Su51ohCrlXwuCq9mOfGiEyEpqQnUbmRy3putgs3+Iys="
        ),
        PinnedDoHResolver(
            host: "dns.quad9.net",
            spkiSHA256Base64: "i2kObfz0qIKCGNWt7MjBUeSrh0Dyjb0/zWINImZES+I="
        ),
    ]

    /// SHA-256 of the media leaf SubjectPublicKeyInfo, base64.
    ///
    /// This is the streaming public key for every host under
    /// ``preferredStreamingDomainSuffixes`` (`*.siikkari.net`, including the
    /// bare apex). It is the same bytes ATS stores as `SPKI-SHA256-BASE64` for
    /// `siikkari.net` in the app `Info.plist`. Those two copies must stay equal.
    /// ATS still reads the plist. ``AppTransportSecurityPins`` reads this
    /// constant and does not read `Bundle.main`. The widget bundle has no
    /// `NSPinnedDomains`.
    ///
    /// This key is not an entry of ``pinnedDoHResolvers`` and it is not
    /// ``pinnedFingerprintDigests``. A leaf reissue that keeps this public key
    /// does not change this value. A new public key does.
    ///
    /// - Important: Do not substitute a DoH resolver pin for this value.
    /// - SeeAlso: ``pinnedDoHResolvers``, ``preferredStreamingDomainSuffixes``,
    ///   ``CertificateValidator/validateStreamingServerTrust(_:host:)``,
    ///   ``<doc:Security-Invariants>`` Invariant 2
    public let pinnedMediaLeafSPKISHA256Base64: String = "7J4okayjKUOwgtAfSzN/iLvm/cUyoajGABocw7CkRWE="

    /// Compiled IANA root hints. Routing data only; trust stays ``ianaRootTrustAnchors``.
    ///
    /// Addresses come from IANA `named.root`, last update 22 December 2026,
    /// related root zone 2026122201. The app does not download `named.root` at
    /// runtime. A stale or unreachable hint can make the walk fail. It cannot
    /// make an unsigned or wrongly signed allow-list succeed. Refresh is an
    /// owner-reviewed change to this list, with the `named.root` date in this
    /// comment.
    ///
    /// - SeeAlso: ``ianaRootTrustAnchors``, ``AuthoritativeDNSFetcher``,
    ///   ``<doc:Security-Invariants>`` Invariant 1
    let ianaRootHints: [IANARootHint] = [
        IANARootHint(name: "a.root-servers.net", ipv4: "198.41.0.4", ipv6: "2001:503:ba3e::2:30"),
        IANARootHint(name: "b.root-servers.net", ipv4: "170.247.170.2", ipv6: "2801:1b8:10::b"),
        IANARootHint(name: "c.root-servers.net", ipv4: "192.33.4.12", ipv6: "2001:500:2::c"),
        IANARootHint(name: "d.root-servers.net", ipv4: "199.7.91.13", ipv6: "2001:500:2d::d"),
        IANARootHint(name: "e.root-servers.net", ipv4: "192.203.230.10", ipv6: "2001:500:a8::e"),
        IANARootHint(name: "f.root-servers.net", ipv4: "192.5.5.241", ipv6: "2001:500:2f::f"),
        IANARootHint(name: "g.root-servers.net", ipv4: "192.112.36.4", ipv6: "2001:500:12::d0d"),
        IANARootHint(name: "h.root-servers.net", ipv4: "198.97.190.53", ipv6: "2001:500:1::53"),
        IANARootHint(name: "i.root-servers.net", ipv4: "192.36.148.17", ipv6: "2001:7fe::53"),
        IANARootHint(name: "j.root-servers.net", ipv4: "192.58.128.30", ipv6: "2001:503:c27::2:30"),
        IANARootHint(name: "k.root-servers.net", ipv4: "193.0.14.129", ipv6: "2001:7fd::1"),
        IANARootHint(name: "l.root-servers.net", ipv4: "199.7.83.42", ipv6: "2001:500:9f::42"),
        IANARootHint(name: "m.root-servers.net", ipv4: "202.12.27.33", ipv6: "2001:dc3::35"),
    ]

    /// Seconds to wait for one iterative UDP attempt.
    ///
    /// A timeout still uses this bound. No route, connection refused, or an
    /// immediate port-53 rejection fails that server without waiting it out.
    let iterativeUDPTimeout: TimeInterval = 1.5

    /// Seconds allowed for one host's iterative walk, including priming,
    /// referrals, name-server subqueries, and the TCP retry.
    ///
    /// Separate from the 5 s DNS-SD watchdog. That watchdog is not lengthened.
    let iterativeWalkBudget: TimeInterval = 8

    /// Name servers tried per zone on the iterative walk. Order is shuffled.
    let iterativeNameServersPerZone: Int = 3

    /// Iterative queries allowed in one host walk, including priming, referrals,
    /// glue misses, and TCP retries. Separate from ``DNSSECWalk`` `fetchCap`.
    let iterativeQueryCap: Int = 64

    /// Referral cuts allowed while walking toward one QNAME.
    let iterativeReferralDepth: Int = 16

    /// Nested name-server address lookups allowed while resolving out-of-zone NS names.
    let iterativeNameServerChaseDepth: Int = 8

    /// UDP and TCP port used for iterative authoritative queries.
    let iterativeDNSPort: UInt16 = 53

    /// Seconds allowed for one fresh allow-list check, from the first host
    /// query until the check returns.
    ///
    /// The bound covers the three-host DNS-SD and pinned DoH walk plus one
    /// iterative walk. When it fires, the check returns the existing transient
    /// failure. It does not accept an unverified set, and it does not lengthen
    /// the 5 s DNS-SD watchdog. A success-cache hit does not start this bound.
    ///
    /// - SeeAlso: ``SecurityModelValidator/validateSecurityModel()``,
    ///   ``iterativeWalkBudget``, ``<doc:Security-Invariants>`` Invariant 1
    let allowListCheckCeiling: TimeInterval = 48

    // MARK: - Convenience / Current Instance
    
    /// The canonical, shared instance of the security policy.
    ///
    /// All production code should obtain configuration via `SecurityConfiguration.current`
    /// rather than constructing new instances. This ensures a single source of truth
    /// for every security constant and policy decision.
    ///
    /// - SeeAlso: ``<doc:Security-Invariants>``
    public static let current = SecurityConfiguration()
}
