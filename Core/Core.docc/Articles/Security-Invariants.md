# Security Invariants

@Metadata {
    @TechnologyRoot
}

This document defines the **required security invariants** of the Lutheran Radio application. These rules are enforced in code and must not be weakened, bypassed, or duplicated outside the `Core` framework.

## Core Principles

- **Security requirements take precedence.** All other concerns (performance, convenience, code size) are secondary.
- The `Core` framework is the **single source of truth** for every security decision.
- No security logic may be duplicated in the main app target, widget extension, or tests (except test seams explicitly marked `#if DEBUG`).

## Invariant 1: Security Model Validation (DNS TXT)

- The app **must** successfully validate that its embedded `expectedSecurityModel` appears in the comma-separated TXT record returned by a host in ``SecurityConfiguration/securityModelDomains`` (ordered: `securitymodels.siikkari.net` → `securitymodels.lutheranradio.eu` → `securitymodels.lutheranradio.sk`) before any streaming is allowed.
- The query uses `kDNSServiceFlagsValidate` (strict, not `ValidateOptional`). `dns_sd.h` may deliver the TXT RRset and the DNSSEC status in **separate** callbacks. A status callback is `kDNSServiceFlagsValidate` + `kDNSServiceFlagsAdd` with **zero-length rdata**; that callback is the validation signal, not an empty RRset. The Validate bit means status is available. ``SecurityModelValidator`` buffers the parsed TXT set and **accepts it only when `kDNSServiceFlagsSecure` is set**. Insecure, bogus, indeterminate, expired, and missing status are transient failures (never trusted). An empty set accepted under `kDNSServiceFlagsSecure` is still an authoritative answer.
- Validation is performed exclusively by ``SecurityModelValidator``.
- **Ordered host walk** (``SecurityModelValidator`` / ``securityModelDomains`` — do not weaken):
  1. **Authoritative answer** = DNSSEC-validated TXT rdata accepted by the callback (including an empty set), or a TXT RRset that ``DNSSECWalk`` verified from DNS wire data when the system query produced **zero callbacks**. A callback that already delivered Insecure, Bogus, Indeterminate, expired, or Validate-without-a-status-code is **not** replaced by that local verification. A missing TXT RRset is not a verified empty set: ``DNSSECWalk/txtModels(name:)`` returns failure, there is no NSEC or NSEC3 proof of absence, and the host walk treats that failure as transient. A present RRset whose text parses to no names is still an authoritative empty set. A signature or chain failure drops that walk, including its cached messages, and ``DNSSECResolverWalk`` starts a new ``DNSSECWalk`` bound to the next ``pinnedDoHResolvers`` entry alone. A verified RRset stops, including a present RRset that omits `expectedSecurityModel`. The resolvers' RRsets are not merged. Order is `security.cloudflare-dns.com`, then `dns.quad9.net` alone as the last walk. Each ``PinnedDoHFetcher`` reuses one ephemeral URLSession per resolver host for that walk. ``DNSSECResolverWalk`` finishes those sessions when the attempt returns, before the next fetcher runs. The hosts do not share a session. `requiresDNSSECValidation` stays unset. Cache and credential storage are nil. A pin, transport, or message-shape failure still skips to the next resolver inside one query. The DoH `AD` bit is not an input.
  2. **Contains expected model** → success; **stop** (later hosts not queried).
  3. **Does not contain it** → permanent fail; **stop** (no fall-through).
  4. **Transient** (error, timeout, missing or non-Secure DNSSEC status, etc.) → next host; that host is **fully trusted** if it returns an authoritative allow-list containing the expected model.
- On **permanent failure** (model not present in a *validated* TXT record), streaming is **permanently disabled** for the lifetime of the process. The only recovery is installing a new app build with an updated model.
- On **transient failure** (network, timeout, *or DNSSEC validation not asserted*), the app may retry, but must eventually succeed or fall back to a safe error state.
- An RRSIG is accepted only while the device clock is inside its inception and expiration, inclusive. ``maxAllowedTimeSkew`` does not extend that window. When a well-formed signature is rejected only for that reason, and the `Date` header on the same DNS-over-HTTPS response is inside the signature and more than ``maxAllowedTimeSkew`` from the device clock, verification still fails. ``SecurityModelValidator/deviceClockDisagreesWithSignature`` records that fact for the listening screen (`status_check_date_time`). A missing `Date`, or a `Date` that is also outside the signature, does not set the flag. A DoH SPKI mismatch or a trust failure that never returns a `Date` stays `status_no_internet`. The signature is not accepted. ``CertificateValidator`` does not set this flag. The same listening-screen word is also the grace-period certificate refusal in Invariant 4. Success, a permanent TXT omission, and the next fresh validation still clear this flag.
- Successful validations (validated response + model present) are cached for exactly 1 hour in `UserDefaults`. The pair is `lastSecurityValidation` (`Date`) and `lastSecurityValidationModel` (the embedded name that succeeded). The cache applies **only** to successes, and only for that name. A `Date` with no name, or a different name, is not a hit and is removed. The TXT rdata is not stored.
- A stored success timestamp **ahead of the device clock** is discarded and is not a cache hit. A negative age must not extend trust until that future instant. A matching timestamp that is still in the past and younger than one hour stays a hit, including after a backward clock step inside that hour.
- ``ValidationState/failedPermanent`` clears the success pair. For the rest of the process, that state is not returned to success by a timestamp that still falls inside the original hour.
- The validator is an `actor` and all mutation of validation state is isolated.

The informational TXT at ``SecurityConfiguration/serviceStatusDomain`` (`servicestatus.siikkari.net`) is **not** part of this invariant. ``ServiceStatusLookup`` may query that name only after a terminal playback failure is already visible. Its result cannot stop, block, delay, cancel, or retry playback, and it cannot change the allow-list walk, the success cache, or `expectedSecurityModel`. See [`docs/Service-Status-TXT.md`](https://github.com/jarilammi/lutheran.radio/blob/HEAD/docs/Service-Status-TXT.md).

## Invariant 2: DNSSEC-protected name resolution for streaming hosts

- All `URLSession` instances created for contacting protected streaming hosts under **any** apex in ``SecurityConfiguration/preferredStreamingDomainSuffixes`` (today `*.siikkari.net` only — media streaming via resource loader, proactive certificate HEAD checks, and cluster latency pings) are configured through ``SecurityConfiguration/makeSecureEphemeralConfiguration()`` (or the equivalent `applySecureNetworkingRequirements(to:)`).
- Host membership is decided solely by ``SecurityConfiguration/hostRequiresDNSSECValidation(_:)`` / ``SecurityConfiguration/isProtectedStreamingHost(_:)``. Call sites must not hard-code apex strings. Leading and trailing dots are removed before the comparison, so an absolute name such as `livestream.siikkari.net.` stays on the DNSSEC session and the certificate check. An empty name, or a name that is only dots, is not protected. A name that only contains the apex text, or that continues past the apex, is not protected.
- When ``SecurityConfiguration/requiresDNSSECValidationForStreaming`` is true (the default), `URLSessionConfiguration.requiresDNSSECValidation` is set. This causes the system resolver to be asked for DNSSEC-validated answers; unvalidated answers cause the session task to fail.
- DNSSEC validation failures at this layer are **transient** (see `StreamErrorType` classification and player recovery paths). This keeps the requirement "opt-in safe".
- This layer authenticates the mapping from hostname to IP address **before** TLS is attempted and before ``CertificateValidator`` sees any server trust object.
- The low-level `kDNSServiceFlagsValidate` query and `kDNSServiceFlagsSecure` status check in ``SecurityModelValidator`` remain the TXT policy path. Local verification (``DNSSECWalk``, pinned HTTPS wire transport, ``SecurityConfiguration/ianaRootTrustAnchors``) runs only when that query delivers zero callbacks. It does not trust a DoH `AD` bit. An RSA modulus shorter than 2048 bits verifies only when the RRSIG signer is `eu` (the 1024-bit `.eu` zone-signing key). A modulus shorter than 1024 bits fails for every signer. Leading zero octets in the RFC 3110 modulus do not count: those octets are removed before the key is built, so padding a short modulus out to 256 bytes does not meet the 2048-bit floor. An RRSIG Labels value may equal the owner label count, or be one less when the signed name is a single wildcard label: `*.example` covers `www.example` and does not cover `a.b.example`. A wider gap is rejected. The signed name must be in the RRSIG signer zone. This walker does not evaluate NSEC, so it does not treat that wider gap as a deeper match. When more than one key in the set being checked shares an RRSIG key tag and algorithm, each of those keys is tried. The RRset fails only after every one of them fails. A key that was not in that set is not added. The root-anchor retirement check still passes the revoked key alone. ``DNSSECLocalVerification/verifiedAddresses(forHost:)`` uses the same resolver rule as the TXT walk: a signature or chain failure starts a new ``DNSSECWalk`` on the next pinned resolver alone, and a verified address set stops. That walk reuses one ephemeral URLSession per resolver host and finishes it when the attempt returns. `requiresDNSSECValidation` stays unset.
- ``requiresDNSSECValidationForStreaming`` stays true. ``makeSecureEphemeralConfiguration()`` still sets the flag. ``makeVerifiedAddressRetryConfiguration()`` is the only factory that clears it, and only for one retry after `NSURLErrorDomain` -1001 with stream domain 4 / code -2102 when local A/AAAA verification of that host just succeeded. The retry connects only to those addresses. The TLS peer name stays the hostname. A redirect to another host starts a new DNSSEC-on request and does not reuse the address set. Cache and credential storage stay nil. The runtime leaf pin is unchanged. The verified-address verify callback copies the peer certificates into a private `SecTrust` and blocks its queue at most ``SecurityConfiguration/verifiedAddressPinEvaluationLimit`` (10 s). Expiry rejects that handshake. A result that arrives later does not accept it. ``SecurityConfiguration/pinnedMediaLeafSPKISHA256Base64`` is then compared with the leaf SPKI for a host under ``preferredStreamingDomainSuffixes``. An empty match set fails closed. That comparison does not read `Bundle.main`. The app `Info.plist` `NSPinnedDomains` entry stays equal to the same constant, and ATS still enforces it on URLSession. The leaf pin still runs after the SPKI match. This bound is not the 5 s DNS TXT watchdog.

## Invariant 3: Certificate Pinning (Runtime Full-Chain)

- Runtime certificate validation is performed exclusively by ``CertificateValidator``.
- The validator performs **full-certificate SHA-256 DER digest pinning** against ``SecurityConfiguration/pinnedFingerprintDigests`` (``CertificateFingerprint`` values).
- Comparison uses ``CertificateFingerprint/constantTimeMatches(_:)``; runtime code must not compare colon-hex strings.
- App Transport Security (ATS) SPKI pinning in the app `Info.plist` provides the baseline. The same bytes are ``SecurityConfiguration/pinnedMediaLeafSPKISHA256Base64``. ``CertificateValidator/urlSession(_:task:didReceive:)`` and the Icecast resource loader (``StreamingSessionDelegate``) both pass `challenge.protectionSpace.host` into ``validateStreamingServerTrust(_:host:)``. A missing host fails closed: the resource loader cancels that challenge and does not finish the loading request from the challenge handler. The SPKI check accepts the leaf only when that constant matches and the host is under ``preferredStreamingDomainSuffixes``. It does not read `Bundle.main`. The runtime validator adds the leaf DER digest as a second, independent layer. The resource-loader session follows redirects, and ATS `NSPinnedDomains` covers only the media apex, so a host outside that list fails the SPKI check before transition-window leniency. A rejected resource-loader challenge finishes the loading request with `URLError.serverCertificateUntrusted`.
- ``SecurityConfiguration/pinnedFingerprintDigests`` is the authoritative acceptance list (sole production leaf: live preferred-apex `*.siikkari.net`). ``pinnedLeafFingerprintDigest`` is that digest; ``pinnedSiikkariLeafFingerprintDigest`` is an alias for the same value; ``pinnedLeafFingerprint``, ``pinnedSiikkariLeafFingerprint``, and ``pinnedFingerprints`` are derived colon-hex views for operators and docs only. Never duplicate or override digest values elsewhere. Do not leave retired leaves on the acceptance list — obsolete pins enlarge the set of certificates the runtime will accept.
- Successful **pin matches** are cached for exactly ``SecurityConfiguration/certificateValidationCacheDuration`` (**10 minutes** / 600 s). A hit may skip ``SecTrustEvaluateWithError`` only when ``CertificateValidator/validateCertificateChain(serverTrust:)`` matches ``pinnedFingerprintDigests`` on the trust just passed in. A different leaf is not a hit: evaluation continues, including the transition window and the one-way leniency latch, and the cached `true` is not returned. A transition-window leniency accept is not a cache hit. A cached timestamp ahead of the device clock is not reused. This duration is **independent** of the DNS TXT model success cache (``modelCacheDuration`` = 1 hour). Call sites (including the streaming engine’s periodic HEAD timer) must read the configuration constant rather than hard-coding 600.

## Invariant 4: Transition Window & Time-Skew Protection

- A transition window exists before preferred-apex leaf expiry (currently **2027-01-01 00:00:00 GMT** through **2027-02-10 23:59:59 GMT**, end aligned with live `*.siikkari.net` `notAfter`; start is a deliberate calendar lead-in on 2027-01-01).
- Those instants are **Gregorian GMT** (``SecurityConfiguration/transitionWindowStart`` / ``transitionWindowEnd``). They must not be built with ``Calendar.current``: a non-Gregorian device calendar reinterprets year 2027 and moves the window.
- During the window, a fingerprint mismatch is tolerated (falls back to ATS trust) **only if**:
  - `allowTransitionLeniency` remains `true`, **and**
  - Device time vs. HTTP `Date` header skew is ≤ 5 minutes (`maxAllowedTimeSkew`).
- Any detected time manipulation or window mismatch **permanently disables** leniency for the remainder of the process. The latch is one-way: a later `Date` header inside the skew limit must not set `allowTransitionLeniency` back to `true`.
- When ``CertificateValidator/noteServerDateForTransitionLeniency(serverDate:)`` latches ``allowTransitionLeniency`` off, ``CertificateValidator/transitionLeniencyLatchedOffByClockObservation`` records that fact for the process. Both reasons count: skew greater than ``maxAllowedTimeSkew``, and the device clock inside the window while the server `Date` is outside. A later in-skew `Date` does not clear the record and does not turn leniency back on. The HEAD that first observes that `Date` still returns the challenge result it already accepted. This record is not ``SecurityModelValidator/deviceClockDisagreesWithSignature``.
- The next refusal that meets every condition below sets ``CertificateValidator/unpinnedLeafRefusedForLatchedTransitionLeniency`` for that `false` result. The caller reads it before another validation runs. The listening screen reuses `status_check_date_time`. The handshake stays rejected. A pinned leaf is still accepted after the latch. Home-screen widgets and Live Activities do not read that key.
  - ``currentDate`` is inside ``transitionWindowStart``…``transitionWindowEnd``
  - system trust already accepted the leaf
  - the media SPKI matches (``validateStreamingServerTrust(_:host:)`` returns before the leaf pin on a miss)
  - the leaf digest is not on ``pinnedFingerprintDigests``
  - ``transitionLeniencyLatchedOffByClockObservation`` is set, so ``allowTransitionLeniency`` is off
- That refusal is the branch in ``CertificateValidator/validateServerTrust(_:)`` where an unpinned leaf would have used ``allowTransitionLeniency``. System trust failure (including not-yet-valid or expired), an SPKI miss, and a pin miss outside the window stay an ordinary certificate failure (`status_security_failed`). They do not set the refusal fact.
- A leniency accept is **not** a pin-result cache hit. ``CertificateValidator`` caches digest matches only, for ``certificateValidationCacheDuration``. Every challenge re-checks the leaf, including a call inside the 10-minute pin interval. A latch that drops during that window takes effect on the next challenge. A leaf that is not on ``pinnedFingerprintDigests`` does not inherit an earlier pin match.
- Outside the window (before start or after end), fingerprint mismatches cause **hard failure** regardless of ATS result. That failure does not use the listening-screen clock word.

## Invariant 5: Configuration Centralization

All of the following values exist **only** inside ``SecurityConfiguration`` and are never hard-coded elsewhere:

- `expectedSecurityModel` (the embedded name). History columns for that name stay in the README Security Model History table, not in this list.
- `pinnedLeafFingerprintDigest` (sole production 32-byte pin — live `*.siikkari.net`; ``CertificateFingerprint``)
- `pinnedSiikkariLeafFingerprintDigest` (alias of the sole live preferred-apex pin)
- `pinnedFingerprintDigests` (acceptable digests for ``CertificateValidator`` — sole live siikkari leaf; append only during deliberate rotation overlap)
- `pinnedLeafFingerprint` / `pinnedSiikkariLeafFingerprint` / `pinnedFingerprints` (derived colon-hex; operator and README parity only)
- `transitionWindowStart` / `transitionWindowEnd`
- `maxAllowedTimeSkew`
- `modelCacheDuration` (DNS TXT success cache only — 1 hour)
- `certificateValidationCacheDuration` (runtime pin-result cache — 10 minutes; never reuse `modelCacheDuration`)
- DNS TXT host list (`securityModelDomains` — siikkari primary, lutheranradio.eu secondary, sk backup; independent of media preference)
- Streaming media apex (`preferredStreamingDomainSuffixes` — sole apex `siikkari.net`; use ``streamingHostCandidates(leadingLabel:)`` for host construction)
- `ianaRootTrustAnchors` (current IANA root KeyDigests only). KSK-2024, key tag 38696, signs the root DNSKEY set as of 11 October 2026 and has no compiled end. KSK-2017, key tag 20326, remains listed. Its stored digest stays trusted until ``DNSSECWalk`` observes a self-signed revoked form of that key, or until that anchor's `trustUntil`. The revoked rdata does not match the digest, and the array still contains it after that. 11 January 2027 is not the signal. `trustUntil` on 20326 is 2027-03-22 00:00:00 UTC: at that instant and after, the anchor does not match, including when the store is empty. Signing role, `validFrom`, and `trustUntil` live on ``SecurityConfiguration/ianaRootTrustAnchors``.
- `pinnedDoHResolvers` (pinned DNS-over-HTTPS hosts and SPKI pins)
- `pinnedMediaLeafSPKISHA256Base64` (media leaf SPKI, base64; same bytes as the app `Info.plist` `siikkari.net` `SPKI-SHA256-BASE64`; not a `pinnedDoHResolvers` pin)
- `makeVerifiedAddressRetryConfiguration()` (the only session factory that clears `requiresDNSSECValidation`)
- `verifiedAddressPinEvaluationLimit` (verified-address TLS verify wait, 10 s; expiry rejects the handshake; not the 5 s DNS TXT watchdog and not `certificateValidationCacheDuration`)

**Media vs TXT separation:** Production media uses only `siikkari.net` (`european` / `livestream` / language hosts). DNS TXT allow-list queries use ordered `securityModelDomains` (`securitymodels.siikkari.net` primary → `securitymodels.lutheranradio.eu` → `securitymodels.lutheranradio.sk`) and are **independent** of the media apex list. Preserve the four-point ordered host walk in Invariant 1 when reordering hosts. Hosts outside `preferredStreamingDomainSuffixes` are not protected streaming hosts in this binary.

## Invariant 6: No Bypass Paths

- There is no build-time or runtime flag that disables DNS TXT validation, certificate fingerprint checking, or time-skew detection.
- Debug/test seams (`_test_*` methods and `currentDate` injection) are compiled out of Release builds and have zero effect on production behavior.
- The `Core` module is linked into both the main app and the widget extension; both must obey the same rules.

## Enforcement

These invariants are primarily enforced by:

- ``SecurityConfiguration`` — constants and policy (including ``requiresDNSSECValidationForStreaming`` and the secure session factory)
- ``SecurityModelValidator`` — DNS TXT actor (its own `kDNSServiceFlagsValidate` path)
- ``CertificateFingerprint`` — digest type, hashing, constant-time equality
- ``CertificateValidator`` — runtime pinning actor
- `DirectStreamingPlayer` + `StreamingSessionDelegate` — consumption of secure configurations for the data plane (must not bypass the Core factory)

Any proposed change that touches these files, the DNS TXT record contents, the pinned digest(s), or the transition dates requires explicit security review.

## References

- ``<doc:Architecture>`` — How the three components interact
- README.md — "Security Model Validation", "Certificate Pinning", and "Why DNS TXT Records?" sections
- AGENTS.md / CODING_AGENT.md — Permanent rules for all contributors and AI agents

> Note: Changes that weaken any invariant above are treated as a security regression and are not accepted.
