//
//  CertificateValidator.swift
//  Lutheran Radio
//
//  Created by Jari Lammi on 24.6.2025.
//

import Foundation
@unsafe @preconcurrency import Security

/// Actor responsible for runtime full-certificate SHA-256 DER fingerprint pinning.
///
/// `CertificateValidator` provides an independent security layer on top of App Transport
/// Security (ATS). It validates the exact leaf certificate presented by the server
/// against the authoritative fingerprints stored in ``SecurityConfiguration``.
///
/// ## Key Responsibilities
/// - Performs system trust evaluation, then the leaf DER pin. URLSession applies ATS
///   before that challenge. ``validateStreamingServerTrust(_:host:)`` checks
///   ``SecurityConfiguration/pinnedMediaLeafSPKISHA256Base64`` first. `NWConnection`
///   does not apply ATS, and this delegate passes the challenge host into that
///   method so the check does not read `Bundle.main`.
/// - Verifies the leaf certificate's full DER SHA-256 fingerprint.
/// - Caches **pin matches** for ``SecurityConfiguration/certificateValidationCacheDuration``
///   (10 minutes). A hit may skip ``SecTrustEvaluateWithError`` only when the leaf
///   just presented matches ``SecurityConfiguration/pinnedFingerprintDigests``.
///   A different leaf is evaluated again, including the transition window and the
///   one-way leniency latch. A leniency accept is not a cache hit. This cache is
///   separate from the 1-hour DNS TXT model cache
///   (``SecurityConfiguration/modelCacheDuration``). A cached pin timestamp ahead
///   of the device clock is not reused.
/// - Enforces the certificate transition window with device/server time-skew protection
///   (see ``<doc:Security-Invariants>``). ``allowTransitionLeniency`` starts `true` and
///   latches `false` for the rest of the process; a later `Date` header must not turn it back on.
///   ``transitionLeniencyLatchedOffByClockObservation`` records that latch.
///   ``unpinnedLeafRefusedForLatchedTransitionLeniency`` is set only when the next
///   in-window refusal of an unpinned leaf is that latch. The listening screen
///   reuses `status_check_date_time` for that refusal. This is not
///   ``SecurityModelValidator/deviceClockDisagreesWithSignature``.
///
/// ## Concurrency
/// The validator is an `actor`, making all state mutations (cache, leniency flag) isolated.
/// The `URLSessionTaskDelegate` conformance uses the modern `async` challenge handler.
///
/// ## Usage
/// Access the shared instance via ``shared``. Call ``validateServerCertificate(for:)``
/// for proactive HEAD-based checks (used by `DirectStreamingPlayer`) or rely on
/// automatic challenge handling when the validator is installed as a `URLSession` delegate.
///
/// - SeeAlso: ``<doc:Architecture>``, ``<doc:Security-Invariants>``, ``SecurityConfiguration``
public actor CertificateValidator: NSObject, URLSessionTaskDelegate {
    /// The shared singleton instance.
    ///
    /// All production code must use this instance. The validator maintains internal
    /// caches and transition state that would be lost with additional instances.
    public static let shared = CertificateValidator()
    
    /// Process-lifetime latch for transition-window ATS fallback.
    ///
    /// Starts `true`. ``noteServerDateForTransitionLeniency(serverDate:)`` sets it
    /// `false` when device/server skew exceeds ``SecurityConfiguration/maxAllowedTimeSkew``
    /// or the device clock is inside the window while the server clock is not.
    /// Nothing sets it back to `true`. Invariant 4 in ``<doc:Security-Invariants>``.
    var allowTransitionLeniency: Bool = true

    /// Process-lifetime record that a clock observation latched transition leniency off.
    ///
    /// Set in the same turn as ``allowTransitionLeniency`` becomes `false`.
    /// Both latch reasons count: skew greater than
    /// ``SecurityConfiguration/maxAllowedTimeSkew``, and the device clock inside
    /// the transition window while the server `Date` is outside. A later in-skew
    /// `Date` does not clear this and does not turn leniency back on.
    ///
    /// This is not ``SecurityModelValidator/deviceClockDisagreesWithSignature``.
    /// The listening-screen word is chosen from
    /// ``unpinnedLeafRefusedForLatchedTransitionLeniency``, which is the next
    /// refusal of an unpinned leaf, not this record by itself.
    ///
    /// - SeeAlso: ``noteServerDateForTransitionLeniency(serverDate:)``,
    ///   ``unpinnedLeafRefusedForLatchedTransitionLeniency``,
    ///   ``<doc:Security-Invariants>`` Invariant 4
    private(set) var transitionLeniencyLatchedOffByClockObservation = false

    /// Whether the latest trust evaluation refused an unpinned leaf for the clock latch.
    ///
    /// `true` only when ``validateServerTrust(_:)`` is inside
    /// ``SecurityConfiguration/transitionWindowStart``…
    /// ``SecurityConfiguration/transitionWindowEnd``, system trust already
    /// accepted the leaf, the leaf digest is not on
    /// ``SecurityConfiguration/pinnedFingerprintDigests``, and
    /// ``transitionLeniencyLatchedOffByClockObservation`` is set so
    /// ``allowTransitionLeniency`` is off. That is the branch where the unpinned
    /// leaf would have used transition leniency.
    ///
    /// ``validateStreamingServerTrust(_:host:)`` checks
    /// ``SecurityConfiguration/pinnedMediaLeafSPKISHA256Base64`` before that
    /// branch. An SPKI miss, a system-trust failure (including not-yet-valid or
    /// expired), a pin miss outside the window, and a pinned leaf leave this
    /// `false`. A pinned leaf is still accepted after the latch.
    ///
    /// Cleared at the start of each trust evaluation. The caller reads it with
    /// that call's `false` result, before another validation runs. The HEAD that
    /// first observes the skewed `Date` still returns the challenge result it
    /// already accepted; this fact belongs to the next refusal.
    ///
    /// The listening screen reuses `status_check_date_time`. The handshake stays
    /// rejected. Home-screen widgets and Live Activities do not read that key.
    ///
    /// - SeeAlso: ``transitionLeniencyLatchedOffByClockObservation``,
    ///   ``validateServerTrust(_:)``, ``<doc:Security-Invariants>`` Invariant 4
    public private(set) var unpinnedLeafRefusedForLatchedTransitionLeniency = false
    
    /// Timestamp of the last **pin-match** cache entry (or of a hard failure).
    ///
    /// A leniency accept does not refresh this. Combined with ``lastValidationResult``,
    /// ``validateServerTrust(_:)`` may skip ``SecTrustEvaluateWithError`` only for a
    /// pin match whose age is in `0 ..< certificateValidationCacheDuration` and whose
    /// leaf digest still matches the trust just passed in.
    private var lastValidationTime: Date?
    
    /// How long a pin match may skip ``SecTrustEvaluateWithError``.
    ///
    /// The leaf digest is still compared on every call. A miss is not a hit.
    /// AGENT NOTE: Single source of truth is
    /// ``SecurityConfiguration/certificateValidationCacheDuration``. Never point this at
    /// ``SecurityConfiguration/modelCacheDuration`` (DNS TXT only).
    private var validationInterval: TimeInterval {
        SecurityConfiguration.current.certificateValidationCacheDuration
    }
    
    /// `true` only after a leaf digest matched ``SecurityConfiguration/pinnedFingerprintDigests``.
    ///
    /// Leniency accepts leave this `false` so they cannot satisfy the pin-result cache.
    private var lastValidationResult: Bool = false
    
    /// Outcome of the most recent ``validateServerTrust(_:)`` call, including leniency.
    ///
    /// ``validateServerCertificate(for:)`` must read this rather than ``lastValidationResult``.
    /// The HEAD `Date` header is not available until after the challenge, and a leniency
    /// accept is intentionally absent from the pin-result cache.
    private var lastChallengeAccepted = false

    #if DEBUG
    /// Whether the latest ``validateServerTrust(_:)`` returned from the pin-match
    /// cache after the presented leaf matched ``pinnedFingerprintDigests``.
    ///
    /// Compiled out of Release. A miss, a full evaluation, and a leniency accept
    /// all leave this `false`, including while the cached interval is still open.
    ///
    /// - SeeAlso: ``validateServerTrust(_:)``, ``<doc:Security-Invariants>`` Invariant 3
    var _test_lastChallengeServedFromPinCache = false
    #endif
    
    /// Formatter for parsing HTTP Date headers (RFC 7231 format: "EEE, dd MMM yyyy HH:mm:ss zzz").
    private lazy var httpDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()
    
    /// Internal initializer to enforce singleton pattern.
    internal override init() {
        super.init()
    }
    
    /// Creates a validator for use in unit tests (DEBUG builds only).
    ///
    /// This initializer allows injection of a custom date provider so that transition
    /// window and time-skew logic can be tested deterministically without waiting for
    /// real-world clock changes.
    ///
    /// - Parameter currentDate: A closure that returns the "current" date for all
    ///   time-based decisions inside the validator.
    ///
    /// - Important: This initializer is compiled out of Release builds and has no
    ///   effect on production behavior.
    #if DEBUG
    public init(currentDate: @escaping @Sendable () -> Date = { Date() }) {
        self.currentDate = currentDate
        super.init()
    }
    #endif
    
    /// Injectable closure for the current date, used for testing time-dependent logic (e.g., transition periods).
    ///
    /// Defaults to system date. A fresh test validator takes the clock in
    /// ``init(currentDate:)``. The shared validator used by the Icecast
    /// resource loader is moved with ``_test_setCurrentDate(_:)``.
    /// - Important: Do not change in production.
    internal var currentDate: @Sendable () -> Date = { Date() }

    #if DEBUG
    /// Points ``currentDate`` at `provider` for tests of the shared validator.
    ///
    /// Cross-module assignment of this actor property does not compile.
    /// Compiled out of Release. Does not change ``allowTransitionLeniency``,
    /// the pin list, or the transition-window dates.
    ///
    /// - Parameter provider: Device clock for later trust decisions on this actor.
    /// - SeeAlso: ``currentDate``, ``<doc:Security-Invariants>`` Invariant 6
    public func _test_setCurrentDate(_ provider: @escaping @Sendable () -> Date) {
        currentDate = provider
    }
    #endif
    
    /// Validates a server trust object received during a URL authentication challenge.
    ///
    /// This is the primary entry point used by `URLSession` delegate challenge handlers.
    /// It performs the full security evaluation (system trust + fingerprint pinning)
    /// while respecting the current transition window and time-skew policy.
    ///
    /// Pin matches are cached for ``SecurityConfiguration/certificateValidationCacheDuration``
    /// (10 minutes). A hit may skip ``SecTrustEvaluateWithError`` only when
    /// ``validateCertificateChain(serverTrust:)`` matches
    /// ``SecurityConfiguration/pinnedFingerprintDigests`` on `serverTrust`.
    /// A different leaf falls through to system trust evaluation, the transition
    /// window, and the one-way leniency latch. The cached `true` is not returned
    /// for that leaf. Transition-window leniency accepts are not cached. The device
    /// clock is ``currentDate`` (production: `Date()`), including for the window test
    /// ``SecurityConfiguration/isInTransitionWindow(at:)``. The method is safe to call
    /// from any context; all state access is actor-isolated.
    ///
    /// When the device clock is inside the transition window, system trust has
    /// accepted the leaf, the digest is not pinned, and
    /// ``transitionLeniencyLatchedOffByClockObservation`` is set, the leaf is
    /// rejected and ``unpinnedLeafRefusedForLatchedTransitionLeniency`` is set
    /// for that `false` result. A pinned leaf stays accepted. The media SPKI
    /// check is ``validateStreamingServerTrust(_:host:)``, which returns before
    /// this method on a miss.
    ///
    /// - Parameter serverTrust: The `SecTrust` from an `NSURLAuthenticationMethodServerTrust` challenge.
    /// - Returns: `true` if the server should be trusted, `false` if the connection must be rejected.
    ///
    /// - SeeAlso: ``validateCertificateChain(serverTrust:)``, ``validateServerCertificate(for:)``,
    ///   ``unpinnedLeafRefusedForLatchedTransitionLeniency``,
    ///   ``<doc:Security-Invariants>`` Invariant 3 and 4, ``SecurityConfiguration/certificateValidationCacheDuration``
    public func validateServerTrust(_ serverTrust: SecTrust) async -> Bool {
        #if DEBUG
        _test_lastChallengeServedFromPinCache = false
        #endif
        // The caller reads the refusal fact with this call's result. A previous
        // refusal must not survive a pin hit, a trust failure, or a different leaf.
        unpinnedLeafRefusedForLatchedTransitionLeniency = false
        // `currentDate` is the device clock for this actor (production: `Date()`).
        // A negative age means the cached instant is ahead of that clock; reusing it
        // would stretch the 10-minute pin cache until the clock catches up.
        let now = currentDate()
        if let lastTime = lastValidationTime {
            let age = now.timeIntervalSince(lastTime)
            if age >= 0, age < validationInterval, lastValidationResult {
                // The cached accept names one leaf. Skip system trust evaluation
                // only when this trust still carries that pin. Any other leaf
                // continues below so the transition window and the leniency
                // latch see it. Returning the cached true here would accept a
                // certificate the pin list does not name.
                if validateCertificateChain(serverTrust: serverTrust) {
                    #if DEBUG
                    print("[CertificateValidator] Using cached pin match from \(lastTime)")
                    _test_lastChallengeServedFromPinCache = true
                    #endif
                    lastChallengeAccepted = true
                    return true
                }
            }
        }
        
        var error: CFError?
        if unsafe !SecTrustEvaluateWithError(serverTrust, &error) {
            #if DEBUG
            print("[CertificateValidator] System trust evaluation failed: \(error?.localizedDescription ?? "Unknown error")")
            #endif
            lastValidationTime = now
            lastValidationResult = false
            lastChallengeAccepted = false
            return false
        }
        
        let isPinnedValid = validateCertificateChain(serverTrust: serverTrust)
        let config = SecurityConfiguration.current
        
        let isValid: Bool
        
        if now > config.transitionWindowEnd {
            isValid = isPinnedValid
            #if DEBUG
            if !isPinnedValid {
                print("[CertificateValidator] Fingerprint validation failed after transition window at \(now).")
            }
            #endif
        } else if config.isInTransitionWindow(at: now) {
            if !isPinnedValid {
                #if DEBUG
                print("[CertificateValidator] Fingerprint mismatch during transition window at \(now). " +
                      "Leniency: \(allowTransitionLeniency ? "allowed (ATS fallback)" : "disabled")")
                #endif
                isValid = allowTransitionLeniency
                // System trust already succeeded. The digest is not pinned.
                // The media SPKI, when this call came from
                // validateStreamingServerTrust, already matched. The handshake
                // stays rejected. The listening screen reads the fact below.
                if !isValid && transitionLeniencyLatchedOffByClockObservation {
                    unpinnedLeafRefusedForLatchedTransitionLeniency = true
                }
            } else {
                isValid = true
            }
        } else {
            isValid = isPinnedValid
            #if DEBUG
            if !isPinnedValid {
                print("[CertificateValidator] Fingerprint validation failed before transition window at \(now).")
            }
            #endif
        }
        
        lastChallengeAccepted = isValid
        if isPinnedValid {
            // Invariant 3: cache pin matches only. A leniency accept must be
            // re-checked on the next challenge so a latched-off flag takes effect
            // inside the 10-minute window.
            lastValidationTime = now
            lastValidationResult = true
        } else {
            lastValidationResult = false
            if !isValid {
                lastValidationTime = now
            }
        }
        
        #if DEBUG
        print("[CertificateValidator] Certificate validation \(isValid ? "succeeded" : "failed") at \(now)")
        #endif
        
        return isValid
    }

    /// Media SPKI pin, then the leaf pin, for a connection that may bypass ATS.
    ///
    /// `NWConnection` does not apply `NSPinnedDomains`. An empty pin list for `host`
    /// fails closed, including a missing host. The SPKI bytes are
    /// ``SecurityConfiguration/pinnedMediaLeafSPKISHA256Base64``, not `Bundle.main`.
    /// The app `Info.plist` keeps the same bytes so ATS still enforces them on
    /// URLSession. This method checks that constant before
    /// ``validateServerTrust(_:)``. A pin-cache hit inside that call still requires
    /// the leaf just presented to match ``pinnedFingerprintDigests``.
    ///
    /// The verified-address path passes a private trust copied from the handshake
    /// certificates. This method sets the SSL policy on that object. It does not
    /// borrow Network.framework's trust. A caller that already rejected the handshake
    /// on ``SecurityConfiguration/verifiedAddressPinEvaluationLimit`` still lets this
    /// method finish, so a real pin match can refresh the 10-minute cache. That
    /// late result does not accept the handshake that already completed with false.
    ///
    /// - Parameters:
    ///   - serverTrust: Private trust copied from the TLS verify callback, or the
    ///     trust object of a path that still owns it for the whole call.
    ///   - host: TLS peer name. The SSL policy is bound to this name.
    /// - Returns: `true` when the SPKI pin matches and ``validateServerTrust(_:)`` accepts the leaf.
    ///
    /// An SPKI miss clears ``unpinnedLeafRefusedForLatchedTransitionLeniency``
    /// and returns before the leaf pin. That refusal is not the grace-period
    /// clock word.
    ///
    /// - SeeAlso: ``validateServerTrust(_:)``, ``unpinnedLeafRefusedForLatchedTransitionLeniency``,
    ///   ``<doc:Security-Invariants>`` Invariant 2, 3, and 4
    public func validateStreamingServerTrust(_ serverTrust: SecTrust, host: String) async -> Bool {
        // An SPKI miss must not inherit a previous grace-period refusal.
        unpinnedLeafRefusedForLatchedTransitionLeniency = false
        let policy = SecPolicyCreateSSL(true, host as CFString)
        // SAFETY: SecTrustSetPolicies replaces the policy set on this trust object
        // before evaluation. The verified-address caller passes a private copy.
        // The hostname is the URL host, not the connected address.
        SecTrustSetPolicies(serverTrust, [policy] as CFArray)
        guard AppTransportSecurityPins.matches(trust: serverTrust, host: host) else {
            return false
        }
        return await validateServerTrust(serverTrust)
    }
    
    /// Performs proactive certificate validation for a stream URL using a HEAD request.
    ///
    /// This method is used by `DirectStreamingPlayer` for initial validation before playback
    /// and for periodic re-validation on the cadence of
    /// ``SecurityConfiguration/certificateValidationCacheDuration`` (10 minutes).
    ///
    /// The HEAD request goes through ``ProtectedHostHTTPS/data(for:host:configureFirst:delegate:delegateQueue:retryTimeout:)``.
    /// The first attempt uses ``SecurityConfiguration/makeSecureEphemeralConfiguration()``
    /// (``requiresDNSSECValidationForStreaming`` stays on). A DNSSEC-not-completed error may
    /// retry once through verified addresses. This actor remains the trust delegate.
    /// The call is fully asynchronous and non-blocking.
    ///
    /// DNS resolution for the target host is authenticated via DNSSEC (when the policy is enabled)
    /// before the TLS challenge is even delivered to this validator.
    ///
    /// When the response carries an HTTP `Date` header, that instant is applied to the
    /// one-way leniency latch. The returned bool is the challenge outcome. A latched-off
    /// flag does not by itself reject a leaf that matched ``pinnedFingerprintDigests``.
    /// The `Date` that latches leniency off does not change that outcome.
    /// ``unpinnedLeafRefusedForLatchedTransitionLeniency`` is the next refusal of
    /// an unpinned leaf, read with a `false` return before another validation runs.
    /// A failure that never presents a trust object leaves that fact `false`.
    ///
    /// - Parameter url: The HTTPS URL of the audio stream (must use HTTPS).
    /// - Returns: `true` if the server certificate is acceptable under current policy.
    ///
    /// - SeeAlso: ``validateServerTrust(_:)``, ``<doc:Security-Invariants>``,
    ///   ``SecurityConfiguration/applySecureNetworkingRequirements(to:)``,
    ///   ``SecurityConfiguration/certificateValidationCacheDuration``
    public func validateServerCertificate(for url: URL) async -> Bool {
        // A transport failure before any challenge must not reuse the previous
        // grace-period refusal. The challenge handler sets the fact again when
        // this request's leaf is the latched unpinned refusal.
        unpinnedLeafRefusedForLatchedTransitionLeniency = false
        // Apple 2026 non-main delegate queue (utility QoS + serial for strict concurrency)
        // This is the exact pattern used in Music/Podcasts 2026 betas for async delegates.
        let delegateQueue = OperationQueue()
        delegateQueue.qualityOfService = .utility
        delegateQueue.name = "radio.lutheran.certificate-validator"
        delegateQueue.maxConcurrentOperationCount = 1
        
        // Obtain configuration through Core single source of truth so that DNSSEC requirement
        // (and future secure networking policy) is applied uniformly for the HEAD validation
        // of the streaming endpoint.
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        
        do {
            // First attempt keeps the secure factory (DNSSEC on, default 60 s request timeout).
            // A DNSSEC-not-completed error may retry once through verified addresses.
            let (_, response) = try await ProtectedHostHTTPS.data(
                for: request,
                host: url.host,
                configureFirst: { _ in },
                delegate: self,
                delegateQueue: delegateQueue,
                retryTimeout: 60
            )
            
            // Challenge outcome, including a one-shot leniency accept. Do not read
            // `lastValidationResult` here: that flag is pin-match cache state and
            // stays false when leniency allowed this handshake.
            let challengeAccepted = lastChallengeAccepted
            
            if challengeAccepted, let httpResponse = response as? HTTPURLResponse,
               let dateStr = httpResponse.value(forHTTPHeaderField: "Date"),
               let serverDate = self.httpDateFormatter.date(from: dateStr) {
                _ = self.noteServerDateForTransitionLeniency(serverDate: serverDate)
            }
            
            #if DEBUG
            print("[CertificateValidator] HEAD request completed for \(url). Valid: \(challengeAccepted)")
            #endif
            return challengeAccepted
            
        } catch {
            #if DEBUG
            print("[CertificateValidator] HEAD request failed: \(error.localizedDescription)")
            #endif
            return false
        }
    }
    
    // MARK: - Modern async delegate (WWDC 2025 / Swift 6 recommendation)
    
    /// Handles server trust authentication challenges (modern async `URLSessionTaskDelegate`).
    ///
    /// Passes ``URLProtectionSpace/host`` into ``validateStreamingServerTrust(_:host:)``.
    /// That checks ``SecurityConfiguration/pinnedMediaLeafSPKISHA256Base64``, then
    /// the leaf digest. An empty host cancels the challenge. A challenge that is
    /// not server trust keeps default handling. ATS still enforces the same SPKI
    /// from the app `Info.plist` on this session.
    ///
    /// - Note: This method is `nonisolated` because it is part of the `URLSessionTaskDelegate`
    ///   protocol contract, but it immediately hops to the actor via the `await` call.
    /// - SeeAlso: ``validateStreamingServerTrust(_:host:)``, ``<doc:Security-Invariants>`` Invariant 2
    public nonisolated func urlSession(_ session: URLSession,
                                task: URLSessionTask,
                                didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }

        // An empty host is not a protected streaming name. Fail closed rather
        // than accepting the leaf pin with no SPKI host check.
        let host = challenge.protectionSpace.host
        guard !host.isEmpty else {
            return (.cancelAuthenticationChallenge, nil)
        }

        let isValid = await validateStreamingServerTrust(serverTrust, host: host)
        if isValid {
            return (.useCredential, URLCredential(trust: serverTrust))
        } else {
            return (.cancelAuthenticationChallenge, nil)
        }
    }
    
    // MARK: - Internal Methods
    
    /// Applies one HTTP `Date` observation to the process-lifetime leniency latch.
    ///
    /// Leniency starts enabled. Skew above ``SecurityConfiguration/maxAllowedTimeSkew``,
    /// or a device clock inside the transition window while the server clock is
    /// outside, sets ``allowTransitionLeniency`` to `false` and
    /// ``transitionLeniencyLatchedOffByClockObservation`` to `true`. Later
    /// observations never set leniency back to `true` and never clear that
    /// record (Invariant 4). This method does not set
    /// ``unpinnedLeafRefusedForLatchedTransitionLeniency``: the challenge result
    /// already accepted is unchanged. The next unpinned refusal inside the
    /// window records that fact.
    ///
    /// The device instant is ``currentDate``, not a second `Date()` call, so the
    /// skew comparison and ``SecurityConfiguration/isInTransitionWindow(at:)``
    /// share one clock.
    ///
    /// This does not set ``SecurityModelValidator/deviceClockDisagreesWithSignature``.
    ///
    /// - Parameter serverDate: Parsed HTTP `Date` header.
    /// - Returns: `allowTransitionLeniency` after this observation.
    /// - SeeAlso: ``transitionLeniencyLatchedOffByClockObservation``,
    ///   ``<doc:Security-Invariants>`` Invariant 4, ``validateServerCertificate(for:)``
    func noteServerDateForTransitionLeniency(serverDate: Date) -> Bool {
        guard allowTransitionLeniency else { return false }
        
        let config = SecurityConfiguration.current
        let deviceDate = currentDate()
        let skew = abs(deviceDate.timeIntervalSince(serverDate))
        if skew > config.maxAllowedTimeSkew {
            #if DEBUG
            print("[CertificateValidator] Device time manipulation suspected (diff: \(skew)s)...")
            #endif
            allowTransitionLeniency = false
            transitionLeniencyLatchedOffByClockObservation = true
            return false
        }
        
        let deviceInTransition = config.isInTransitionWindow(at: deviceDate)
        let serverInTransition = config.isInTransitionWindow(at: serverDate)
        if deviceInTransition && !serverInTransition {
            #if DEBUG
            print("[CertificateValidator] Transition period mismatch detected " +
                  "(device in window, server not) → disabling leniency")
            #endif
            allowTransitionLeniency = false
            transitionLeniencyLatchedOffByClockObservation = true
        }
        return allowTransitionLeniency
    }
    
    /// Validates the certificate chain by checking the leaf certificate's fingerprint.
    ///
    /// Focuses on the leaf (server) certificate at index 0.
    /// Computes the SHA-256 fingerprint of its DER data and compares to the pinned value.
    ///
    /// - Parameter serverTrust: The `SecTrust` chain to validate.
    /// - Returns: True if the computed fingerprint matches the pinned fingerprint.
    internal func validateCertificateChain(serverTrust: SecTrust) -> Bool {
        // Focus on leaf certificate (index 0) as per SSL pinning document
        guard let certificateChain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate],
              !certificateChain.isEmpty,
              let leafCertificate = certificateChain.first else {
            #if DEBUG
            print("[CertificateValidator] Failed to get leaf certificate from chain")
            #endif
            return false
        }
        
        let config = SecurityConfiguration.current
        guard let certDigest = computeCertificateFingerprintDigest(for: leafCertificate) else {
            return false
        }
        // Compare every configured pin (no short-circuit on match) — see SecurityConfiguration pinning notes.
        var isValid = false
        for pin in config.pinnedFingerprintDigests {
            isValid = isValid || certDigest.constantTimeMatches(pin)
        }
        #if DEBUG
        if !isValid {
            print("[CertificateValidator] Fingerprint mismatch detected")
        }
        #endif
        return isValid
    }
    
    /// Computes the SHA-256 digest of a certificate's DER representation.
    ///
    /// - Parameter certificate: The `SecCertificate` to fingerprint.
    /// - Returns: Raw 32-byte digest, or nil on failure.
    internal func computeCertificateFingerprintDigest(for certificate: SecCertificate) -> CertificateFingerprint? {
        guard let certData = SecCertificateCopyData(certificate) as Data? else {
            #if DEBUG
            print("[CertificateValidator] Failed to get certificate data")
            #endif
            return nil
        }
        return CertificateFingerprint.sha256DERDigest(of: certData)
    }
    
    /// OpenSSL-style colon-hex fingerprint (tests and operator tooling only).
    internal func computeCertificateFingerprint(for certificate: SecCertificate) -> String? {
        computeCertificateFingerprintDigest(for: certificate)?.colonHexUppercase
    }
}
