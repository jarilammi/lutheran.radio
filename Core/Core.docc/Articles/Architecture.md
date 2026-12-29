# Architecture

@Metadata {
    @TechnologyRoot
}

This article documents two complementary layers of Lutheran Radio architecture:

1. **Security layering inside `Core/`** — the mandatory, auditable module for DNS TXT validation and certificate pinning.
2. **Event-driven player architecture outside `Core/`** — the canonical `PlayerEvent` vocabulary, emission surfaces, replay contract, and consumer model.

Security decisions never flow through player events. Player state never duplicates security policy. The boundary is deliberate and permanent.

## Security Layering (`Core`)

The `Core` framework isolates all security policy and validation logic into a small, auditable module. This separation is intentional and mandatory.

## Layered Design

The framework is deliberately split into three subdirectories, each with a single responsibility:

| Layer                        | Location                        | Responsibility                                      | Concurrency Model      |
|-----------------------------|---------------------------------|-----------------------------------------------------|------------------------|
| **Configuration**           | `Core/Configuration/`           | Single source of truth for all constants and policy | Plain struct           |
| **Actors**                  | `Core/Actors/`                  | DNS TXT security model validation                   | `actor` (strict isolation) |
| **Security**                | `Core/Security/`                | Runtime full-certificate fingerprint pinning, local DNSSEC chain checks, and the verified-address retry | `actor` + URLSession delegate |

### Why This Split?

- **Configuration** owns every magic number, date, fingerprint, and domain. No other file is allowed to contain these values.
- **Actors** provide the strong isolation guarantees required for security state machines that must not race.
- **Security** owns certificate validation (caching, time-skew detection, transition leniency) and local DNSSEC verification used when the system resolver delivers zero callbacks. Both stay inside this layer so they remain testable without duplicating policy.

This design makes security review, testing, and future rotation of certificates or models straightforward and localized.

## Key Components

### SecurityConfiguration

A plain `struct` (value type) that exposes only the minimal public surface required by consumers:

- `expectedSecurityModel`
- `pinnedLeafFingerprintDigest` / `pinnedSiikkariLeafFingerprintDigest` / `pinnedFingerprintDigests` (authoritative runtime pins; sole production leaf is live `*.siikkari.net`; siikkari symbol is an alias)
- `pinnedLeafFingerprint` / `pinnedSiikkariLeafFingerprint` / `pinnedFingerprints` (derived colon-hex)
- `isInTransitionWindow` / `isInTransitionWindow(at:)` (Gregorian GMT bounds; not `Calendar.current`)
- `preferredStreamingDomainSuffixes` / `preferredStreamingDomainSuffix` (sole media apex: `siikkari.net`)
- `isProtectedStreamingHost(_:)` / `hostRequiresDNSSECValidation(_:)` / `streamingHostCandidates(leadingLabel:)` (DNSSEC host membership + host construction; no hard-coded apexes at call sites). Leading and trailing dots are ignored. An empty name, or a name that is only dots, is not protected.
- `requiresDNSSECValidationForStreaming` + `makeSecureEphemeralConfiguration()` / `applySecureNetworkingRequirements(to:)` (the single place that turns on `URLSessionConfiguration.requiresDNSSECValidation` and related hardening for streaming hosts)
- `ianaRootTrustAnchors` and `pinnedDoHResolvers` (root KeyDigests and DoH SPKI pins for local verification). KSK-2024, key tag 38696, signs the root DNSKEY set as of 11 October 2026 and has no compiled end. KSK-2017 stays in that list. A self-signed revoked form of the key still retires it early. `validFrom` is the first instant a digest may be used. `trustUntil` on KSK-2017 is 2027-03-22 00:00:00 UTC, the later instant that anchor stops matching, including when the store is empty. Those dates on ``SecurityConfiguration/ianaRootTrustAnchors`` are not the revoke signal.
- `pinnedMediaLeafSPKISHA256Base64` (media leaf SPKI for hosts under `preferredStreamingDomainSuffixes`). The app `Info.plist` `NSPinnedDomains` entry must stay equal so ATS enforces the same key. The Swift check does not read `Bundle.main`. This value is not a `pinnedDoHResolvers` pin.
- `makeVerifiedAddressRetryConfiguration()` (the only factory that clears `requiresDNSSECValidation`, after a verified address set)
- `verifiedAddressPinEvaluationLimit` (10 s cap on that retry's TLS verify wait; expiry rejects; the peer certificates are evaluated on a private `SecTrust`)
- `current` (the canonical instance)

DNS TXT allow-list hosts (`securityModelDomains`) remain an **independent** ordered list (`securitymodels.siikkari.net` primary, then `securitymodels.lutheranradio.eu`, then `securitymodels.lutheranradio.sk`) and are not assumed to share apexes with media preference.

``serviceStatusDomain`` (`servicestatus.siikkari.net`) is a third, informational name. ``ServiceStatusLookup`` may query it only after a terminal playback failure is already visible. The answer never gates playback and is not part of the allow-list.

All other properties are internal by design. The struct is deliberately not an actor because it contains only immutable policy after initialization.

Callers outside Core (DirectStreamingPlayer, CertificateValidator) obtain secure `URLSessionConfiguration` values exclusively through these APIs. This is the "one place to configure secure networking". Media host strings should be derived from ``preferredStreamingDomainSuffixes`` / ``streamingHostCandidates(leadingLabel:)`` rather than literal apexes.

### SecurityModelValidator

An `actor` that:

- Performs DNS-SD TXT queries with `kDNSServiceFlagsValidate` against the configured domains.
- In the C callback: buffers TXT rdata until a separate DNSSEC status callback (`kDNSServiceFlagsValidate` + `kDNSServiceFlagsAdd`, zero-length rdata) and accepts the buffered set only when `kDNSServiceFlagsSecure` is set. The Validate bit means status is available, not that validation succeeded. Parses length-prefixed TXT rdata with `Span<UInt8>` and `UTF8Span` (zero-copy borrow of dns_sd `rdata` while the session mutex is held).
- Implements a one-hour success-only cache persisted in `UserDefaults` (`lastSecurityValidation` plus `lastSecurityValidationModel`). A hit requires the stored name to equal the embedded name. A `Date` with no name is not a hit. A timestamp ahead of the device clock is discarded. `.failedPermanent` clears that pair and is not revived by the cache.
- Distinguishes **permanent** failures (model not in *validated* TXT → streaming must stay disabled) from **transient** failures (network/DNS/DNSSEC-unvalidated → safe to retry). A well-formed RRSIG outside the device clock stays a transient failure. When that response's `Date` is still inside the signature and more than ``maxAllowedTimeSkew`` from the device clock, ``deviceClockDisagreesWithSignature`` is set and the signature is still rejected. Ordered host walk is the four-point contract in ``<doc:Security-Invariants>`` Invariant 1 (authoritative answer stops; only transient advances). A watchdog with zero callbacks verifies the TXT RRset locally from DNS wire data over pinned HTTPS. Order is `security.cloudflare-dns.com`, then `dns.quad9.net` alone as the last walk. A signature or chain failure drops that walk and starts another bound to the next pinned DoH resolver alone. Each fetcher reuses one ephemeral URLSession per resolver host for that walk and finishes it before the next fetcher runs. `requiresDNSSECValidation` stays unset on that session. Cache and credential storage are nil. A verified TXT set stops, including one that omits the expected model. A missing TXT RRset stays a temporary failure: local verification does not prove absence. A delivered non-Secure status is not replaced. An RSA modulus shorter than 2048 bits verifies only when the RRSIG signer is `eu`. Leading zero octets in that modulus do not count. An RRSIG Labels value may equal the owner label count, or be one less for a single wildcard label. A wider gap is rejected, and the signed name must be in the signer zone. When more than one key in the set being checked shares an RRSIG key tag and algorithm, each of those keys is tried. The RRset fails only after every one of them fails. A key that was not in that set is not added. The root-anchor retirement check still passes the revoked key alone. The 5 s watchdog is not lengthened.
- Exposes a tiny set of test seams under `#if DEBUG` that have zero production impact.

The actor uses a carefully constructed non-isolated static C callback + `Unmanaged` context to satisfy Swift 6 strict concurrency while still using the classic `dnssd` API.

The C callback (`radio.lutheran.dnssd`) and the 5 s watchdog (global queue) cannot be actor-isolated. `QueryContext` holds a `Mutex` (`import Synchronization`) over a `~Copyable` session. Data callbacks buffer parsed TXT names and do not finish the session. The first of watchdog, DNSSEC status callback, transport error, or setup-failure to claim the session wins; losers no-op. `DNSServiceRefDeallocate` and `continuation.resume` run **outside** the lock (the mutex is not recursive; deallocate may deliver work on the dns_sd queue). dns_sd `DNSServiceRef` / `Unmanaged` uses are marked `unsafe` (SE-0458); `// SAFETY:` comments at those sites. `Mutex` is not a replacement for the actor — cache, `validationState`, and in-flight coalescing stay actor-isolated.

### ServiceStatusLookup

An `actor` that looks up the informational TXT at ``SecurityConfiguration/serviceStatusDomain`` after a terminal failure the listener already sees. It reuses DNSSEC verification primitives and does not change ``SecurityModelValidator``. The only output is ``ServiceStatus`` or nil. Record text is never shown. The result is in-memory only and queried at most once per 10 minutes. The system query waits 5 seconds; a zero-callback result may continue with pinned DoH, and each of those HTTPS requests is bounded at 4 seconds. Successful playback hides the line; a later visible failure inside that window may reuse the in-memory result without a second query. Play never awaits this actor. See [`docs/Service-Status-TXT.md`](https://github.com/jarilammi/lutheran.radio/blob/HEAD/docs/Service-Status-TXT.md).

### CertificateFingerprint

A `Sendable` value type that:

- Holds the raw 32-byte SHA-256 digest of a certificate DER encoding.
- Computes digests via stack-local storage and `Data.span` (see `sha256DERDigest(of:)`).
- Exposes constant-time equality for runtime pinning (`constantTimeMatches`) via borrowed `Span<UInt8>` views (tuple → `withUnsafeBytes` boundary only).
- Materializes OpenSSL-style colon-hex only for documentation and operator tooling.

### CertificateValidator

An `actor` that:

- Implements `URLSessionTaskDelegate` for modern async challenge handling. The handler passes the challenge host into ``validateStreamingServerTrust(_:host:)``. A missing host fails closed. That path checks ``SecurityConfiguration/pinnedMediaLeafSPKISHA256Base64`` before the leaf digest. The Icecast resource loader uses the same host check.
- Performs full SHA-256 DER leaf certificate digest validation against ``SecurityConfiguration/pinnedFingerprintDigests``.
- Maintains a **pin-match** cache for ``SecurityConfiguration/certificateValidationCacheDuration`` (**10 minutes**). A hit skips system trust evaluation only when the leaf just presented matches ``SecurityConfiguration/pinnedFingerprintDigests``. Any other leaf is evaluated again, including the transition window. Leniency accepts are not cached. This constant is separate from ``SecurityConfiguration/modelCacheDuration`` (DNS TXT success cache = 1 hour). A cached pin timestamp ahead of the device clock is not reused.
- Implements the transition window + device/server time-skew protection logic. `allowTransitionLeniency` latches off for the process and is never turned back on. A clock observation that latches it off is recorded for the process. The next in-window refusal of an unpinned leaf, after system trust and the media SPKI match, is the listening-screen clock word. That record is not ``deviceClockDisagreesWithSignature``.
- Live challenges go through ``validateStreamingServerTrust(_:host:)`` (media SPKI, then ``validateServerTrust(_:)``). ``validateServerCertificate(for:)`` is the periodic HEAD check on the same 10-minute cadence.

## Integration Points

- `DirectStreamingPlayer` calls both validators and embeds the security model in stream URLs.
- `StreamingSessionDelegate` passes the Icecast challenge host into ``CertificateValidator/validateStreamingServerTrust(_:host:)``. An empty host cancels that challenge.
- The widget extension links the same `Core` module and is subject to identical rules.

## Testing Strategy

- Production code paths contain **zero** test-only logic.
- All test seams are guarded by `#if DEBUG` and are compiled out of Release builds.
- `SecurityModelValidator` and `CertificateValidator` both accept injectable time providers in DEBUG builds.
- The TXT record parser is exposed via a static `_test_` method so that parsing logic can be exercised without network or DNS.
- `QueryContext` claim-once (`claimFinish`) is exposed via DEBUG `_test_queryContextClaimFinishIsOnce` / `_test_queryContextConcurrentClaimWinnerCount` (no live `DNSServiceRef`).
- DEBUG `_test_systemTXT`, `_test_wireFetcher`, and `_test_trustAnchors` exercise the zero-callback path without opening DoH. `_test_setTXTFetcher` clears those seams. `_test_timeoutKind(after:)` classifies silence versus a timeout after callbacks and does not call `handleTimeout`. Fixture chains in `DNSSECLocalVerificationTests` are self-signed and do not embed live RRSIGs.

## Documentation & Invariants

All security invariants are documented in ``<doc:Security-Invariants>``. This article is the authoritative reference and is linked from both the source code and the project README.

High-level operational details (DNSSEC status, certificate rotation procedures, cache behavior) live in the main `README.md` under the "Security Model Validation" and "Certificate Pinning" sections.

## Future Evolution

Any new security mechanism (additional pinning layers, OCSP, certificate transparency, stricter DNS requirements, etc.) must be added inside the appropriate subdirectory of `Core/` and exposed through the existing public types. Duplication outside `Core` is not permitted.

The DNSSEC requirement for streaming (`requiresDNSSECValidationForStreaming`) is deliberately centralised here so that future changes have exactly one place to update. The system resolver stays first. Local verification uses wire data over pinned HTTPS and does not trust the `AD` bit. `makeVerifiedAddressRetryConfiguration()` is the only factory that clears the session flag, and only for addresses that verification just accepted. That retry's TLS verify callback copies the peer certificates into a private trust and waits at most `verifiedAddressPinEvaluationLimit`. Expiry rejects the handshake.

---

## Event-Driven Player Architecture (Outside `Core`)

Player-domain state transitions are expressed through a typed event vocabulary that lives **outside** `Core/`. `SharedPlayerManager` is the sole authoritative emitter. Security actors (`SecurityModelValidator`, `CertificateValidator`) remain deliberately excluded from this surface.

### Why Player Events Are Outside `Core`

| Concern | Location | Rationale |
|---------|----------|-----------|
| DNS TXT validation, certificate pinning, time-skew protection | `Core/` | Security invariants; single auditable module |
| Playback intent, visual state, stream verbs, widget snapshots | Cross-target shared sources under the main app target | Widget/Live Activity presentation; no certificate or DNS logic |
| `PlayerEvent` vocabulary | `PlayerVisualState.swift` | Compiled into main app **and** widget extension; pure `Sendable` types only |

Mixing player presentation events into `Core/` would couple widget compilation to security internals and blur the security review boundary. The split preserves the rule that **all security decisions flow exclusively through `Core/Configuration/`, `Core/Actors/`, and `Core/Security/`**.

### Governing Principles

- **Nothing is forced.** Event emission and observation are strictly additive. Imperative paths (direct `setPlaying()`, `stop()`, snapshot writes, `refreshIfNeeded`, widget optimistic writes) remain the primary mechanism everywhere.
- **Emit after mutation.** Every `PlayerEvent` is yielded from `SharedPlayerManager` only after the corresponding in-actor state change completes.
- **Per-actor streams, not a global bus.** `SharedPlayerManager` owns one long-lived `AsyncStream<PlayerEvent>`. A higher-level typed event bus wrapping multiple domain actors is not used. Clear ownership, process guards, and independent replay are preserved.
- **Main-app emission only.** `emit(_:)` guards against widget-process yields. Widget extensions perform optimistic snapshot writes for instant feedback but never originate authoritative events.

### `PlayerEvent` Vocabulary

`PlayerEvent` is the single source of truth for player-domain events. It is a pure `Sendable` enum with no side effects. All associated values use existing SSOT types (`PlaybackIntent`, `PlayerVisualState`, `StreamProgramMetadata`, `DirectStreamingPlayer.StreamErrorType`).

| Case | Meaning | Typical emission surface |
|------|---------|--------------------------|
| `playbackIntentChanged` | Authoritative intent changed | `updatePlaybackIntent(to:)` |
| `streamDidStart` | Audio successfully rendering | `setPlaying()`, engine recovery |
| `streamDidPause` | Entered paused state | `setUserPaused()`, `markAsUserPaused()` |
| `streamDidStop` | Terminal stop | `stop()` |
| `streamDidFail` | Classified stream failure | `markPlaybackStoppedByStreamFailure(_:)` |
| `metadataDidUpdate` | ICY program metadata changed or cleared | `didUpdateStreamMetadata(_:)`, metadata clears |
| `visualStateDidChange` | In-memory visual state changed | `applyVisualState` / `setVisualState` |
| `persistedWidgetStateDidUpdate` | Session widget snapshot written | After `savePersistedWidgetState` |

**Security invariant:** Do not add certificate, DNS, or security-model cases to `PlayerEvent`. Security events stay inside `Core/`.

### Authoritative Emitter: `SharedPlayerManager`

`SharedPlayerManager` is an actor and the **single source of truth** for both player state and event emission.

```
┌─────────────────────────────────────────────────────────────┐
│                    SharedPlayerManager (actor)              │
│                                                             │
│  Canonical mutations (setPlaying, stop, saveCurrentState…)  │
│           │                                                 │
│           ▼                                                 │
│      emit(_:)  ──guard──▶  events: AsyncStream<PlayerEvent> │
│           │                      │                          │
│           │                      ├──▶ WidgetRefreshManager  │
│           │                      ├──▶ main-app chrome       │
│           │                      │    (replay multi-cast)   │
│           │                      └──▶ test observers (DEBUG)│
│           │                                                 │
│      currentState ──▶ PlayerCurrentState snapshot           │
│      makeEventsStreamWithReplay() ──▶ prefix + live forward │
└─────────────────────────────────────────────────────────────┘
```

All production emission routes through internal `emit(_:)`. The `events` stream is created once per manager lifetime. Access requires `await SharedPlayerManager.shared.events`.

### Stream Surfaces

Three complementary surfaces serve different subscriber needs:

| Surface | Purpose | Late-subscriber support |
|---------|---------|-------------------------|
| `events` | Live `AsyncStream<PlayerEvent>` | Events after subscription only |
| `currentState` | `PlayerCurrentState` snapshot | Full present state at read time |
| `makeEventsStreamWithReplay()` | Per-subscriber replaying stream | Four synthesized prefix events, then live forward |

#### Replay contract (finalized)

`makeEventsStreamWithReplay()` yields exactly four prefix events synthesized from `currentState`:

1. `.visualStateDidChange`
2. `.playbackIntentChanged`
3. `.metadataDidUpdate`
4. `.persistedWidgetStateDidUpdate`

Stream transition verbs (`streamDidStart`, `streamDidPause`, `streamDidStop`, `streamDidFail`) are **not** synthesized during replay. Terminal conditions (including permanent errors) are expressed through `PlayerCurrentState` fields — especially `hasError` and the convenience accessors `isActivelyPlaying`, `isBlockedByStickyIntent`, and `isInPermanentError`.

Each replay stream forwards subsequent live emissions from the authoritative `events` stream. `makeEventsStreamWithReplay()` materializes the live stream while already actor-isolated and yields before returning so forwarding iterators attach before callers drive mutations.

### Error and Recovery Contract

Failures and recovery use the established vocabulary without additional cases:

- **Failure:** `streamDidFail(StreamErrorType)` with classifications `transientFailure`, `permanentFailure`, `securityFailure`, and `unknown`.
- **Recovery:** A subsequent `streamDidStart` after successful engine recovery.
- **Late subscribers:** `PlayerCurrentState.hasError` supplies the terminal error condition in replay prefixes.

`markPlaybackStoppedByStreamFailure(_:)` preserves `currentPlaybackIntent` for transient failures (auto-resume semantics). Explicit user pause (`setUserPaused()`) sets sticky `.userPaused` intent. Replay distinguishes these paths even when both show grey `.userPaused` visual state.

### Consumers

Tier 2 observers consume events additively. Imperative snapshot and refresh paths remain primary.

| Consumer | Observes | Behavior |
|----------|----------|----------|
| `WidgetRefreshManager` | `SharedPlayerManager.events` (main app only) | Sole mutation-path timeline driver; derives refresh parameters and routes through `refreshIfNeeded(..., trigger: .playerEvent)`. Imperative triggers use other ``WidgetRefreshTrigger`` cases. |
| `RadioPlayerCoordinator/beginObservingVisualStateForChrome()` | `makeEventsStreamWithReplay()` multi-cast | Primary durable main-app chrome paint on ``visualStateDidChange`` via ``updateUI(for:)``; status path is demoted race lead + errors only |
| `RadioLiveActivityManager` | `Activity.contentUpdates` (attribute events) | Aligns `lastPushedContent`, diff-suppresses redundant `update(using:)`, self-heals on dismissal |
| `WidgetEventObserver` | Generic `AsyncSequence` helper | Shared cancel-before-start, main-actor handoff, and task lifetime for both `PlayerEvent` and Live Activity attribute streams |

`WidgetRefreshManager` applies privacy gating (`hasActiveLutheranWidgets`), session-teardown suppression (`isSessionTeardownInProgress`), debouncing, and coalescing inside `refreshIfNeeded`. The event observer and direct call sites share the identical public surface.

### Cross-Process Reality

Widget extension processes (home widget, Control Center widget, Live Activity UI) **cannot** observe `SharedPlayerManager.events`:

- Emission is guarded to the main app process.
- Extensions read `loadPersistedWidgetState()` and call `refreshVisualStateFromPersistence()` at provider entry points.
- Widget and Live Activity intents use ``persistOptimisticWidgetSnapshot(_:language:)`` for optimistic instant feedback before Darwin round-trips.

Cross-process presentation therefore relies on snapshot reads plus main-app-driven `WidgetCenter.reloadTimelines` and Live Activity attribute updates. This is permanent architecture.

### Relationship to Imperative Paths

Direct mutation and snapshot writes remain primary for engine and App Group state. **Main-app mutation-path widget timeline reloads** are driven by the Tier 2 ``PlayerEvent`` observer (``WidgetRefreshTrigger/playerEvent``). **Imperative** ``refreshIfNeeded`` remains for lifecycle (foreground), teardown/post-stop/termination, widget-extension optimistic intents, and optional ``refreshAllMediaSurfaces(widgetRefresh:)`` — surfaces without a usable event stream. Both families share the public ``refreshIfNeeded`` surface and its privacy/teardown/debounce gates; dual fire is expected at some edges and soft-observed under DEBUG. Full dual-path inventory: `docs/Event-Driven-Refactor-Roadmap.md` Tier 4 §2 and `docs/Widget-Functionality-Roadmap.md` Tier 3. Permanent cross-process surfaces include ``persistOptimisticWidgetSnapshot(_:language:)`` for optimistic widget writes and `forceStaleLivenessTimestampForTermination()` for the termination liveness sentinel.

### Cross-Target Shared Sources

These files are compiled into both the main app and `LutheranRadioWidgetExtension` (File System Synchronized Group with membership exceptions):

- `SharedPlayerManager.swift`
- `PlayerVisualState.swift` (`PlayerEvent`, `PlayerCurrentState`, `PlaybackIntent`, `PlayerVisualState`)
- `WidgetRefreshManager.swift`
- `WidgetEventObserver.swift`
- `StreamProgramMetadata.swift`
- `LutheranRadioLiveActivityAttributes.swift`

Security logic is **never** placed in this cross-target set.

### Testing

Emitter and consumer contracts are protected by 71 event-driven unit tests (as of 2026-07-09):

- `SharedPlayerManagerEventTests` — emission order, replay prefix, live stream delivery, privacy gate
- `SharedPlayerManagerMediaSurfaceTests` / `SharedPlayerManagerColdLaunchHygieneTests` / `SharedPlayerManagerMediaTransportLatencyTests` — session teardown, media surfaces, cold-launch hygiene, DEBUG latency timeline
- `WidgetRefreshManagerEventTests` — derivation matrix, event-path gates, debounce/coalesce timing
- `WidgetEventObserverTests` — delivery, termination, cancel, restart
- `RadioLiveActivityManagerTests` — attribute-events (`contentUpdates`) via DEBUG synthetic seams
- `RadioPlayerChromeVisualResolverTests` — main-app chrome SSOT observation + pure resolver

Tests use fast/reliable patterns documented in `CODING_AGENT.md`: UITestMode short-circuits for DNS/streaming/ActivityKit IPC, subscribe-before-action collection on `AsyncStream`, and a DEBUG notification seam posted from `emit(_:)` for deterministic emission-order assertions. Replay live-forwarding in the XCTest host is best-effort only; primary contracts gate on the DEBUG seam and replay prefix.

Canonical test files live under `Lutheran RadioTests/` (`SharedPlayerManagerEventTests.swift` plus media-surface / cold-launch / latency sibling suites, `WidgetRefreshManagerEventTests.swift`, `WidgetEventObserverTests.swift`, and the attribute-events subset in `RadioLiveActivityManagerTests.swift`). The Tier 5 checklist in `docs/Event-Driven-Refactor-Roadmap.md` records the protected contracts.

## See Also

### Security (`Core`)

- ``<doc:Security-Invariants>``
- ``SecurityConfiguration``
- ``SecurityModelValidator``
- ``CertificateFingerprint``
- ``CertificateValidator``

### Event-driven player architecture (outside `Core`)

- `PlayerEvent` and `PlayerCurrentState` in `PlayerVisualState.swift`
- `SharedPlayerManager` — `events`, `currentState`, `makeEventsStreamWithReplay()`, `emit(_:)`
- `WidgetEventObserver`, `WidgetRefreshManager`, ``RadioPlayerCoordinator/beginObservingVisualStateForChrome()``
- `docs/Event-Driven-Refactor-Roadmap.md` — authoritative backlog, architectural evaluation, and Tier 5 test checklist
- `docs/Widget-Presentation-Dataflow.md` — widget and Live Activity data flow
- `Lutheran RadioTests/SharedPlayerManagerEventTests.swift` — canonical emission-order and replay usage; collectors in `Support/PlayerEventTestSupport.swift`
- `CODING_AGENT.md` — Single Source of Truth Principles, cross-target shared files, test execution patience
