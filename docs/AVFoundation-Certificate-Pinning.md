# SSL Certificate Pinning with iOS AVFoundation

## Overview

Lutheran Radio streams over HTTPS using AVFoundation (`DirectStreamingPlayer`). Runtime full-certificate pinning lives in `Core/`, not in the player. App Transport Security (ATS) SPKI pinning in `Info.plist` is the TLS baseline; `CertificateValidator` adds an independent DER digest check.

Minimum deployment is iOS 26.2. Agents validate on Xcode 27.2 with the iOS 27.2 simulator SDK (`iphonesimulator27.2`).

Do not duplicate pin values outside `SecurityConfiguration`. Do not keep retired pre-cutover leaves on the acceptance list.

## Two complementary layers

### 1. Media SPKI pinning

- Swift source of truth: `SecurityConfiguration.pinnedMediaLeafSPKISHA256Base64`. `AppTransportSecurityPins` compares the leaf SPKI with that constant for a host under `preferredStreamingDomainSuffixes`. An empty match set fails closed. The check does not read `Bundle.main`.
- The app `Info.plist` keeps the same bytes under `NSAppTransportSecurity > NSPinnedDomains` (`NSIncludesSubdomains` is true) so ATS enforces them on URLSession. The widget plist has no `NSPinnedDomains`.
- Sole media apex: `siikkari.net` (covers `european.siikkari.net`, `livestream.siikkari.net`, language hosts).
- `CertificateValidator.urlSession(_:task:didReceive:)` and `StreamingSessionDelegate` (Icecast resource loader) both pass the challenge host into `validateStreamingServerTrust(_:host:)`. A missing host fails closed. The resource loader cancels an empty host. A pin failure there finishes the loading request with `URLError.serverCertificateUntrusted`. The session follows redirects, and ATS `NSPinnedDomains` covers only `siikkari.net`, so a host outside `preferredStreamingDomainSuffixes` fails the SPKI check before transition-window leniency.
- Current SPKI-SHA256-BASE64: `7J4okayjKUOwgtAfSzN/iLvm/cUyoajGABocw7CkRWE=`
- DoH resolver pins in `pinnedDoHResolvers` are different keys. Do not reuse one as the media pin.

Verify (copy-paste):

```bash
openssl s_client -connect livestream.siikkari.net:443 -servername livestream.siikkari.net < /dev/null 2>/dev/null \
  | openssl x509 -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64
```

Expected: `7J4okayjKUOwgtAfSzN/iLvm/cUyoajGABocw7CkRWE=` (`pinnedMediaLeafSPKISHA256Base64` and the app `Info.plist` entry).

### 2. Runtime full-certificate DER pinning (`CertificateValidator`)

- Authoritative acceptance list: `SecurityConfiguration.pinnedFingerprintDigests` (array of 32-byte `CertificateFingerprint` values).
- Sole production leaf: live `*.siikkari.net` via `pinnedLeafFingerprintDigest` / `pinnedSiikkariLeafFingerprintDigest` (alias).
- Colon-hex (operator / docs only; never compared at runtime):
  `32:82:5E:97:8C:F7:1F:F1:0C:F6:80:9D:2D:15:C8:1D:AA:85:65:28:F4:67:D6:E5:1B:6F:7A:5F:B2:18:70:CD`
- Comparison: `CertificateFingerprint.constantTimeMatches` (constant-time). Colon-hex strings are never used for runtime decisions.
- Success cache: `certificateValidationCacheDuration` (10 minutes). A hit skips system trust evaluation only when the leaf just presented matches `pinnedFingerprintDigests`. A different leaf is evaluated again. Independent of DNS TXT `modelCacheDuration` (1 hour).
- Call sites: `StreamingSessionDelegate` (per-request trust via `validateStreamingServerTrust(_:host:)`) and `DirectStreamingPlayer` (initial + periodic HEAD revalidation using the same cache duration). The resource loader does not call `validateServerTrust(_:)` directly.

Verify leaf DER SHA-256 (copy-paste):

```bash
openssl s_client -connect livestream.siikkari.net:443 -servername livestream.siikkari.net < /dev/null 2>/dev/null \
  | openssl x509 -outform DER | openssl dgst -sha256
```

Match against `pinnedSiikkariLeafFingerprintDigest` / `pinnedFingerprintDigests` in `SecurityConfiguration` (openssl prints lowercase hex without colons).

## Transition window and time skew

Authoritative dates: `SecurityConfiguration.transitionWindowStart` / `transitionWindowEnd`.

- Window: **2027-01-01 00:00:00 GMT** through **2027-02-10 23:59:59 GMT**.
- End aligns with live `*.siikkari.net` leaf `notAfter` on `livestream.siikkari.net`; start is a deliberate calendar lead-in.
- The instants are Gregorian GMT. They are not derived from `Calendar.current`.
- During the window, if the runtime pin list rejects the leaf, the validator may still trust ATS evaluation **only when** `allowTransitionLeniency` remains true **and** device vs HTTP `Date` skew is ≤ 5 minutes (`maxAllowedTimeSkew`).
- Any detected time manipulation or window mismatch permanently disables leniency for the remainder of the process. A later in-skew `Date` header does not turn the latch back on and does not clear the record of that clock observation. Both reasons count: skew greater than five minutes, and the device clock inside the window while the server `Date` is outside.
- The HEAD that first observes that `Date` still returns the challenge result it already accepted. The next refusal of an unpinned leaf inside the window, after system trust and the media SPKI match, shows the existing listening-screen word `status_check_date_time`. The handshake stays rejected. A pinned leaf still plays. System trust failure, an SPKI miss, and a pin miss outside the window stay `status_security_failed`. Home-screen widgets and Live Activities do not read that key. This is not the DNS-signature clock flag.
- A leniency accept is not a 10-minute pin-cache hit. The next challenge re-checks the leaf.
- Outside the window, fingerprint mismatches are hard failures regardless of ATS. That failure does not use the clock word.

Review and update the window on each leaf rotation via app release.

## Stream control

- Initial runtime validation runs before playback.
- Periodic HEAD checks reuse `certificateValidationCacheDuration`. A failed HEAD still stops the stream. Inside the window, the latched unpinned-leaf refusal notifies with `status_check_date_time`. Every other certificate refusal, including a pin failure outside the window, notifies with `status_security_failed`. Transient connection issues (server reboot, DNSSEC name-resolution failure) remain classified as non-security errors with recovery / alternate-server fallback.
- Streaming hosts use `preferredStreamingDomainSuffixes` (`siikkari.net` only). Media apex and DNS TXT hosts (`securityModelDomains`) are independent lists.

## What this is not

- There is no `currentCertHash` string. Runtime pins are `CertificateFingerprint` digests in `pinnedFingerprintDigests`.
- The media SPKI comparison in Swift reads `pinnedMediaLeafSPKISHA256Base64`. Do not read `Bundle.main` for that pin. ATS still enforces the matching app `Info.plist` entry.
- Retired pre-cutover leaves (for example former `CC:F7:…:3D:CC`) are **not** on the acceptance list. Obsolete pins enlarge the set of certificates the runtime will accept.

## Earlier approach (historical)

Per-request SPKI and certificate-hash pinning inside `StreamingSessionDelegate` was overly restrictive, carried complex custom transition logic, and used custom URL-scheme workarounds. That path was replaced by centralized `CertificateValidator` plus ATS SPKI.

## See also

- ``<doc:Security-Invariants>`` (Invariants 2–4)
- ``<doc:Architecture>``
- `Core/Configuration/SecurityConfiguration.swift`
- `Core/Security/CertificateValidator.swift`
- `Core/Security/CertificateFingerprint.swift`
- README.md “Current Security Snapshot”, “Certificate Pinning”, “Media Apex Cutover”
- `CODING_AGENT.md` (never bypass full-certificate fingerprint pinning; never weaken Info.plist SPKI)
