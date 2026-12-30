[![CodeQL](https://github.com/jarilammi/lutheran.radio/actions/workflows/codeql-analysis.yml/badge.svg)](https://github.com/jarilammi/lutheran.radio/actions/workflows/codeql-analysis.yml)

# Lutheran Radio

📱 [Available on the App Store](https://apps.apple.com/fi/app/lutheran-radio/id6738301787?l=fi)

Listen to Lutheran Radio on iOS.

Siri Shortcuts and voice control are supported out of the box ("Hey Siri, play Lutheran Radio", "Play Lutheran Radio in Finnish", "Pause Lutheran Radio", "Toggle Lutheran Radio", "Set a 30 minute sleep timer in Lutheran Radio"). Play, pause, toggle, and language-switch phrases are localized for every UI language in `AppShortcuts.xcstrings` (Apple-required table; not `Localizable.xcstrings`), including Estonian. The spoken toggle reads the player's visual state and plays or pauses. The home-widget toggle stays on the widget. Finnish, Estonian, Swedish, and Danish say play or pause, so those phrases are not the start of the language-switch phrase. A link from another app can only open Lutheran Radio. Play, pause, toggle, and play in one of the five streams are Shortcuts actions. Sleep-timer phrases are native in English, German, Finnish, Swedish, and Estonian; Siri may not speak Estonian yet, and those phrases are registered for when it does. The shortcuts appear automatically in the Shortcuts app and Spotlight with zero configuration.

## Contents

- [Localizations](#localizations)
- [Local Development and Contributing](#local-development-and-contributing)
  - [AI Coding Instructions](#ai-coding-instructions)
  - [Agent Verification Commands](#agent-verification-commands)
  - [Prerequisites](#prerequisites)
  - [Swift Build Settings](#swift-build-settings)
  - [Troubleshooting](#troubleshooting)
    - [Low disk after Xcode betas or a physical iPhone](#low-disk-after-xcode-betas-or-a-physical-iphone)
- [Security Policy](SECURITY.md)
- [Security Implementation](#security-implementation)
  - [Certificate Pinning](#certificate-pinning)
  - [Memory Safety (Compile-Time and Runtime)](#memory-safety-compile-time-and-runtime)
  - [Xcode Security Settings](docs/xcode-security-settings.md)
  - [Security Model Validation](#security-model-validation)
  - [Informational service-status TXT](#informational-service-status-txt)
  - [Single Sources of Truth — Key Files Agents Must Know Intimately](#single-sources-of-truth--key-files-agents-must-know-intimately)
  - [Security Model History](#security-model-history)

## Localizations
<table style="border: none;">
<tr>
<td width="40%" style="border: none;">

The app is fully localized in 68 languages:
- English (en)
- Afrikaans (af)
- Albanian (sq)
- Amharic (am)
- Bangla (bn)
- Belarusian (be)
- Bemba (bem)
- Bulgarian (bg)
- Catalan (ca)
- Chinese, Simplified (zh-Hans)
- Chinese, Traditional (zh-Hant)
- Croatian (hr)
- Czech (cs)
- Danish (da)
- Dutch (nl)
- Estonian (et)
- Faroese (fo)
- Finnish (fi)
- French (fr)
- Gagauz (gag)
- German (de)
- Greek (el)
- Hausa (ha)
- Hawaiian (haw)
- Hindi (hi)
- Hungarian (hu)
- Icelandic (is)
- Indonesian (id)
- Inari Sámi (smn)
- Italian (it)
- Japanese (ja)
- Kalaallisut (kl)
- Korean (ko)
- Latvian (lv)
- Lithuanian (lt)
- Macedonian (mk)
- Malagasy (mg)
- Malay (ms)
- Ndonga (ng)
- North Sámi (se)
- Norwegian Bokmål (nb)
- Norwegian Nynorsk (nn)
- Nyanja (ny)
- Odia (or)
- Oromo (om)
- Polish (pl)
- Portuguese (pt)
- Portuguese (Brazil) (pt-BR)
- Romanian (ro)
- Russian (ru)
- Serbian (sr)
- Skolt Sámi (sms)
- Slovak (sk)
- Slovenian (sl)
- Spanish (es)
- Swahili (sw)
- Swedish (sv)
- Tamil (ta)
- Telugu (te)
- Thai (th)
- Tigrinya (ti)
- Tongan (to)
- Tornedalen Finnish (fit)
- Turkish (tr)
- Ukrainian (uk)
- Vietnamese (vi)
- Yoruba (yo)
- Zulu (zu)

</td>
<td width="60%" style="border: none;">

![Geographic distribution of supported languages](docs/language-map.svg)

</td>
</tr>
</table>

Count strings (`%lld languages`, `sleep_timer_accessibility_remaining`, `accessibility_value_volume`, `volume_set_to`) use String Catalog `variations.plural` with the CLDR categories required by each locale (for example Polish/Russian/Ukrainian/Belarusian `one`/`few`/`many`/`other`, Croatian and Serbian `one`/`few`/`other`, Lithuanian `one`/`few`/`many`/`other`, Northern Sami, Inari Sámi, and Skolt Sámi `one`/`two`/`other`, Latvian `zero`/`one`/`other`, Slovak `one`/`few`/`many`/`other`). `CatalogPluralizationTests` gates **every** README Localizations language: source-catalog category sets plus compiled stringsdict formatting of integer probes (a wrong Slovak `few` fails CI). Call sites must pass the number through `String(localized:defaultValue:)` interpolation or `LocalizedStringResource` interpolation. `String(format: String(localized:), n)` resolves the catalog to `other` before the number is known and cannot inflect (“1 minutes remaining”).

Siri App Shortcut utterances (`Play / Start / Pause / Stop / Toggle ${applicationName}`, `Play ${applicationName} in ${language}`, `Switch ${applicationName} to ${language}`) live in [`Lutheran Radio/AppShortcuts.xcstrings`](Lutheran%20Radio/AppShortcuts.xcstrings) and are translated for every UI language, including Estonian. Finnish, Estonian, Swedish, and Danish toggle phrases say play or pause (`Toista tai keskeytä`, `Esita või peata`, `Spela eller pausa`, `Afspil eller sæt … på pause`) so they do not begin the language-switch utterance. Sleep-timer utterances (`Set a ${duration} sleep timer in ${applicationName}`, `Cancel the ${applicationName} sleep timer`) are native in English, German, Finnish, Swedish, and Estonian. Other UI languages fall back to the English sleep-timer phrase. Apple trains recognition from that dedicated table only — do not add those phrases to `Localizable.xcstrings`. Every utterance must keep `${applicationName}` (and `${language}` or `${duration}` when the phrase has that parameter). Play, pause, and language-switch titles and descriptions stay in `Localizable.xcstrings`. Sleep-timer titles reuse `sleep_timer_sheet_title` and `sleep_timer_cancel_timer` in that catalog and do not add keys.

The widget gallery **section** name is the extension `CFBundleDisplayName` in [`LutheranRadioWidget/InfoPlist.xcstrings`](LutheranRadioWidget/InfoPlist.xcstrings). WidgetKit does not read that key from `Localizable.xcstrings`. Keep every language in lockstep with `"lutheran_radio_title"`. The generated Info.plist fallback (`INFOPLIST_KEY_CFBundleDisplayName`) is `"Lutheran Radio"` — never the target identifier `LutheranRadioWidget`. Per-widget titles (`.configurationDisplayName` / Control `.displayName`) stay on `"lutheran_radio_title"` in `Localizable.xcstrings`.

## Local Development and Contributing

### AI Coding Instructions

All AI coding agents (Claude, Grok, Cursor, Aider, Windsurf, etc.) **must** follow [`CODING_AGENT.md`](CODING_AGENT.md) as their permanent system prompt / project instructions.

`CODING_AGENT.md` is the authoritative source. `AGENTS.md` is a symlink to that file, so tooling that looks for `AGENTS.md` loads the same text. Edit `CODING_AGENT.md`.

This ensures every single change respects the same required security model, localization rules, and build gates.

Cursor sessions and the Grok CLI should also read [`GROK_TOOLS.md`](GROK_TOOLS.md). It maps the shell, read, and edit tools for each host and contains Lutheran Radio-specific verification commands. The live session schema wins when a name differs.

**Reading order for security work (mandatory for agents):**

When performing work that touches security, certificates, DNS validation, streaming URLs, the `Core/` framework, or this README's security sections, read in this exact order:

1. [`CODING_AGENT.md`](CODING_AGENT.md) (permanent rules, build gates, Documentation & Comment Standards, defensive Swift practices, single-source-of-truth principles)
2. `Core/Core.docc/Articles/Security-Invariants.md` (formal invariants — best read as built DocC in Xcode)
3. `Core/Core.docc/Articles/Architecture.md` (layered design and component responsibilities)
4. This README (operational details, live verification commands, Security Model History table, cache/transition behavior)

**Agent checklist before any security-related edit:**
- Run: `find . -name "CertificateFingerprint.swift" -o -name "CertificateValidator.swift" -o -name "SecurityConfiguration.swift" -o -name "SecurityModelValidator.swift" | head -5` and confirm every result is under `./Core/`.
- Re-confirm current values via `SecurityConfiguration.current` (never hard-code).
- Use exact symbols: `expectedSecurityModel`, `pinnedLeafFingerprintDigest`, `pinnedSiikkariLeafFingerprintDigest` (alias of sole live leaf), `pinnedFingerprintDigests`, `isInTransitionWindow`, `pinnedLeafFingerprint`, `pinnedSiikkariLeafFingerprint`, `preferredStreamingDomainSuffixes`, `securityModelDomains`, `SecurityConfiguration.current`, `SecurityModelValidator`, `CertificateValidator`.
- After the change, the edited files (including docs) must be strictly more self-contained, with stronger "Why", explicit invariants, and cross-links than before.
- Run the clean build + test gates (see below) and include status in the PR.

See the "Documentation & Comment Standards for AI Coding Agents" section in `CODING_AGENT.md` — every edit must apply them (self-contained sections, "Why" over "what", `// SAFETY:` / `Security Invariant:` callouts, `- SeeAlso:`, consistent terminology).

### Agent Verification Commands

These commands are the minimum set agents (and humans) should run at the start of any session involving security, Core changes, or docs updates to this README. All blocks are copy-paste ready.

**1. Confirm you are reading the correct single source of truth (mandatory before any security edit):**

```bash
find . -name "CertificateFingerprint.swift" -o -name "CertificateValidator.swift" -o -name "SecurityConfiguration.swift" -o -name "SecurityModelValidator.swift" | head -5
```

Expected: All four results must be under `./Core/`. If not, stop and ask.

**2. Fetch current live security models (cross-check against snapshot and `expectedSecurityModel`):**

```bash
# Primary TXT host (live operational allow-list)
dig +short +dnssec TXT securitymodels.siikkari.net

# Full response with DNSSEC details and RRSIG (primary)
dig +dnssec TXT securitymodels.siikkari.net | grep -E "(^securitymodels|flags:|AD:|RRSIG)"

# Secondary (transient fallback mirror; keep consistent with primary)
dig +short +dnssec TXT securitymodels.lutheranradio.eu
```

**3. Verify pinned certificate material (SPKI for ATS + leaf for runtime parity):**

```bash
# SPKI (matches pinnedMediaLeafSPKISHA256Base64 and Info.plist NSPinnedLeafIdentities for siikkari.net)
openssl s_client -connect livestream.siikkari.net:443 -servername livestream.siikkari.net < /dev/null 2>/dev/null \
| openssl x509 -pubkey -noout \
| openssl pkey -pubin -inform pem -outform der \
| openssl dgst -sha256 -binary \
| base64
# Expected (live *.siikkari.net leaf SPKI): 7J4okayjKUOwgtAfSzN/iLvm/cUyoajGABocw7CkRWE=

# Leaf DER SHA-256 (matches pinnedSiikkariLeafFingerprintDigest — openssl lowercase hex)
openssl s_client -connect livestream.siikkari.net:443 -servername livestream.siikkari.net < /dev/null 2>/dev/null \
| openssl x509 -outform DER \
| openssl dgst -sha256
# Expected: 32825e978cf71ff10cf6809d2d15c81daa856528f467d6e51b6f7a5fb21870cd
# (colon-hex form in SecurityConfiguration: 32:82:5E:97:…:70:CD)

# Note: The authoritative runtime pin list is pinnedFingerprintDigests in SecurityConfiguration (see snapshot above). Colon-hex is for docs only.
```

**3a. Re-measure pinned DoH leaves** before the earliest date in [Pinned DNS-over-HTTPS certificates](#pinned-dns-over-https-certificates). Update that table when a date changes. Update `pinnedDoHResolvers` only when the SPKI changes.

**4. Run the mandatory build & test gates (execute sequentially; see CODING_AGENT.md for mechanical-work exceptions):**

First discover available simulators (use only a destination the listing actually prints; if the `OS=` and name pair is ambiguous, use `id=`). The gate SDK is the iOS 27.3 simulator (`-sdk iphonesimulator27.3`). `OS=` is the runtime that listing prints:
```bash
xcrun simctl list devices available
xcodebuild -scheme "Lutheran Radio" -showdestinations
```

**Required (Xcode 27.3 — contributors, agents, local gates, App Store archives):**
```bash
# Clean build (recommended reference)
xcodebuild -scheme "Lutheran Radio" -sdk iphonesimulator27.3 \
  -destination 'platform=iOS Simulator,OS=27.3,name=iPhone 18 Pro' clean build-for-testing
# Look for: ** TEST BUILD SUCCEEDED **

# Full test suite (default `Lutheran Radio.xctestplan` includes
# Lutheran RadioTests, Lutheran RadioUITests, CoreTests,
# WidgetSurfaceTests, and LutheranRadioWidgetTests)
xcodebuild -scheme "Lutheran Radio" -sdk iphonesimulator27.3 \
  -destination 'platform=iOS Simulator,OS=27.3,name=iPhone 18 Pro' test-without-building
# Look for: ** TEST EXECUTE SUCCEEDED **

# Fast path (Core / security / networking)
xcodebuild -scheme "Lutheran Radio" -sdk iphonesimulator27.3 \
  -destination 'platform=iOS Simulator,OS=27.3,name=iPhone 18 Pro' clean test -only-testing:CoreTests
# Look for: ** TEST SUCCEEDED **

# Widget unit tests only (extension-profile + pure WidgetSurface)
xcodebuild -scheme "Lutheran Radio" -sdk iphonesimulator27.3 \
  -destination 'platform=iOS Simulator,OS=27.3,name=iPhone 18 Pro' \
  test-without-building \
  -only-testing:LutheranRadioWidgetTests \
  -only-testing:WidgetSurfaceTests
# Look for: ** TEST EXECUTE SUCCEEDED **
```

Prefer `iPhone 18 Pro` when discovery lists it, and build with `-sdk iphonesimulator27.3`. Never invent a destination. The project minimum deployment target is iOS 26.2 (simulator OS is the run destination, not the deployment target). Do not use Xcode 26.6 / iOS 26.5 as a contributor, agent, or App Store gate. GitHub CodeQL remains on Xcode 26.6 and is not that gate. Canonical agent commands live in `CODING_AGENT.md`.

**5. (Optional but recommended for security work) Build DocC for the best invariants/architecture reading experience:**

```bash
# In Xcode: Product → Build Documentation, then search for "Lutheran Radio", "Core", or "Security-Invariants"
```

Cross-reference: "Current Security Snapshot" and "Single Sources of Truth — Key Files" tables above, the AI checklist, and the exact gates in [`CODING_AGENT.md`](CODING_AGENT.md).

### Prerequisites
 - Xcode 27.3 (language mode `SWIFT_VERSION = 6`) — required for contributors, agents, local gates, and App Store archives
 - Minimum deployment target: iOS 26.2 (required for EMTE + MIE hardened memory protections). Simulator OS is the run destination, not the deployment target.
 - Required run destination: iPhone 18 Pro with the iOS 27.3 simulator SDK (`-sdk iphonesimulator27.3`). Set `OS=` from `xcrun simctl list devices available` / `-showdestinations`; never invent a destination.
 - GitHub CodeQL remains on Xcode 26.6 (`macos-26`) and is not the contributor or App Store toolchain
 - The iOS App Store binary also runs on Apple Silicon Mac as Designed for iPhone / iPad (`ProcessInfo.processInfo.isiOSAppOnMac`). That host is the same iOS binary (`LSMinimumSystemVersion` 26.5). Live Activities are unavailable there — ``RadioLiveActivityManager`` skips ActivityKit IPC. Keyboard and menu Play/Pause (Space) and previous/next language (⌘[ / ⌘]) are inserted by ``AppDelegate/buildMenu(with:)`` and call ``userRequestedPlay()`` / ``stop()`` via ``handleTogglePlayback()`` and ``handleLanguageSelection(at:)`` via ``handleAdjacentLanguageSelection(offset:)``. Hardware MIE/EMTE remains an iPhone 17-class claim; do not describe equivalent memory tagging on Mac.

### Swift Build Settings

All targets (main app, widget extension, `Core` framework, `WidgetSurface` framework, and test bundles) use the same Swift hardening flags:

| Setting                                           | Value      | Purpose                                              |
|---------------------------------------------------|------------|------------------------------------------------------|
| `SWIFT_VERSION`                                   | `6`        | Swift 6 language mode                                |
| `SWIFT_STRICT_CONCURRENCY`                        | `complete` | Full data-race checking                              |
| `SWIFT_APPROACHABLE_CONCURRENCY`                  | `NO`       | No relaxed concurrency downgrade                     |
| `SWIFT_STRICT_MEMORY_SAFETY`                      | `YES`      | SE-0458 strict memory-safety checking (compile-time) |
| `SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY` | `YES`      | Explicit import visibility                           |

Compile-time Clang analyzer / warning catalog and Enhanced Security entitlement decisions live in [`docs/xcode-security-settings.md`](docs/xcode-security-settings.md). That file does not replace `Core/` DNS, certificate, or security-model policy.

Legacy Apple framework imports that still rely on `@preconcurrency` must be written as `@unsafe @preconcurrency import …` (currently `Security` in `Core` and streaming code, `AVFoundation` in the main app). This documents an existing concurrency boundary; it does not weaken runtime security.

Clean builds should produce **zero Swift compiler warnings**. If enabling a new checker surfaces warnings, fix or explicitly annotate them in the same PR — do not leave new warnings behind.

To ensure a smooth development experience, follow these steps before contributing:

First run `xcrun simctl list devices available` and `xcodebuild -scheme "Lutheran Radio" -showdestinations` to confirm a suitable simulator.

**Required path (Xcode 27.3):**
1. **Verify Project Build:** ```xcodebuild -scheme "Lutheran Radio" -sdk iphonesimulator27.3 -destination 'platform=iOS Simulator,OS=27.3,name=iPhone 18 Pro' clean build```
   Ensure the output includes: **```** BUILD SUCCEEDED **```**

2. **Run Test Suite:** ```xcodebuild -scheme "Lutheran Radio" -sdk iphonesimulator27.3 -destination 'platform=iOS Simulator,OS=27.3,name=iPhone 18 Pro' clean test```
   Check that the output includes: **```** TEST SUCCEEDED **```**

3. **Run Core Module Tests Only (Fast Path):** ```xcodebuild -scheme "Lutheran Radio" -sdk iphonesimulator27.3 -destination 'platform=iOS Simulator,OS=27.3,name=iPhone 18 Pro' clean test -testPlan Core```
   Check that the output includes: **```** TEST SUCCEEDED **```**

Canonical sequential gates (`build-for-testing` then `test-without-building`) are in `CODING_AGENT.md`.

By verifying these steps on your local machine, you'll help maintain a consistent development environment for the project.

### Troubleshooting

Pick the matching cause. `xcodebuild clean` without a scheme does not fix a wrong toolchain, a full disk, or an ActivityKit stall.

**Wrong or missing Xcode.** If `xcodebuild` is missing or `-version` is the wrong major, point `xcode-select` at the Xcode.app you actually use, then confirm:

```bash
sudo xcode-select -s /Applications/Xcode.app
xcode-select -p
xcodebuild -version
xcrun simctl list devices available
```

Use a simulator the listing actually prints for that toolchain. Do not invent a destination. Confirm `xcodebuild -version` reports Xcode 27.3. The contributor / agent / App Store SDK/OS pair lives in [Prerequisites](#prerequisites) and `CODING_AGENT.md`; this section does not restate them. GitHub CodeQL on Xcode 26.6 is a separate static-analysis host, not a local gate.

**Broken or stale builds.** Wipe Derived Data, then re-run the scheme gates above (not a bare `xcodebuild clean`). This directory is per-Mac and shared by every Xcode project:

```bash
rm -rf ~/Library/Developer/Xcode/DerivedData
```

Derived Data is the right lever for corrupt indexes, lingering Swift modules, or a build that will not recover. It is **not** the usual sudden tens-of-gigabytes leak on this project.

#### Low disk after Xcode betas or a physical iPhone

Xcode keeps a full debug-symbol pack under `~/Library/Developer/Xcode/iOS DeviceSupport` **every time** a physical iPhone appears on a new iOS *build*. Successive betas of the same marketing version do not replace the previous folder; each leftover pack is typically ~6 GB. That is the sudden disk hog. Interface Builder preview devices (`UserData/IB Support`) are a smaller, regenerable second.

Inspect first (newest at the top):

```bash
du -sh ~/Library/Developer/Xcode/iOS\ DeviceSupport/* | sort -hr
ls -lt ~/Library/Developer/Xcode/iOS\ DeviceSupport
```

Keep one folder per **(device model, iOS marketing version)** you still debug on hardware. Names look like `MODEL MARKETING (BUILD)` — device model identifier, marketing version, and build. Delete older **build** folders that share the same model and marketing version (stacked betas of one OS). Never `rm -rf` the whole `iOS DeviceSupport` directory: the next device connect re-downloads several gigabytes. Never delete the simulator runtime you still use for the gates in this README / `CODING_AGENT.md`.

Copy the stale folder name from the inspect listing (spaces and parentheses must be escaped):

```bash
# Paste the exact name `ls` printed.
rm -rf ~/Library/Developer/Xcode/iOS\ DeviceSupport/MODEL\ MARKETING\ \(OLD_BUILD\)
```

Regenerable extras (IB previews, unavailable simulators/runtimes):

```bash
rm -rf ~/Library/Developer/Xcode/UserData/IB\ Support/Simulator\ Devices
xcrun simctl delete unavailable
xcrun simctl runtime delete unavailable
```

Those `simctl` commands do not erase the available simulator you still run tests on, and they do not fix ActivityKit hangs (next subsection).

**Test runs that appear to hang (especially after manual simulator use)**

`xcodebuild test` (and sometimes the initial app launch under the test host) can appear completely stuck for many minutes. This is most often caused by expensive calls to ActivityKit's system services against stale Live Activities that were left on the simulator by a previous streaming session.

- Allow the test process sufficient time (often well beyond 5 minutes on first runs). The fixes in commit `10e0e46f` (cheap sanitization in test setUp, deferral of `observeExistingActivities`, `withTaskGroup`-bounded collection from live streams, and UITestMode short-circuits) were designed so waits are bounded and the expensive paths are avoided.
- Prematurely terminating and restarting the process frequently makes the *next* run slower because more stale state accumulates.
- See the full agent guidance in [`CODING_AGENT.md`](CODING_AGENT.md) (section "Test Execution Patience and Fast, Reliable Test Patterns") and the reference implementations in `PlayerEventTestSupport.swift` / `SharedPlayerManagerEventTests.swift` (collectors + emission/replay usage) plus `RadioLiveActivityManager.swift`.

# Security Implementation

Vulnerability reports for the app follow [`SECURITY.md`](SECURITY.md).

> **For AI coding agents and security reviewers**  
> Read sources in this exact order before proposing or reviewing any change that touches security, DNS, certificates, streaming URLs, the `Core/` framework, or this README's security content (per [`CODING_AGENT.md`](CODING_AGENT.md)):
>
> 1. `CODING_AGENT.md` (permanent rules + Documentation & Comment Standards)
> 2. `Core/Core.docc/Articles/Security-Invariants.md` (formal invariants)
> 3. `Core/Core.docc/Articles/Architecture.md`
> 4. This README (operational details, verification commands, history table)
>
> **Security Invariant:** The `Core` framework (exactly three subdirectories) is the single source of truth for every security decision. No security logic, constants, or validation may be duplicated in the main app, widget, or tests (except narrow `#if DEBUG` test seams that are compiled out of Release). See the full table of invariants in ``<doc:Security-Invariants>``.

### Current Security Snapshot (Authoritative Values for Agents & Reviewers)

| Item                          | Value / Note                                                                                                                                                                                                 | Source (always use via `Core/`)                                                    |
|-------------------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------|
| `expectedSecurityModel`       | `"hopeisland"` (must be present in the live TXT for streaming to be allowed). | `SecurityConfiguration.swift` (via `SecurityConfiguration.current`)                |
| Live active models (DNS TXT)  | `dallas,montereypark,kailuakona,sunshinecoast,maryborough,goombungee,toowoomba,brisbane,woongoolba,pimpama,hopeisland` (live on primary; secondary/backup mirror for transient fallback).                                                                                | `dig +short +dnssec TXT securitymodels.siikkari.net`                               |
| Streaming media apex          | Sole apex: `siikkari.net` (`european.siikkari.net`, `livestream.siikkari.net`, language hosts). Use `preferredStreamingDomainSuffixes` / `streamingHostCandidates(leadingLabel:)` — never hard-code. | `SecurityConfiguration.current`                                                    |
| DNS TXT model hosts (order)   | `securitymodels.siikkari.net` → `securitymodels.lutheranradio.eu` → `securitymodels.lutheranradio.sk` (ordered host walk: authoritative answer stops; only transient advances — see Security Model Validation) | `securityModelDomains`                                                             |
| Informational service-status TXT | `servicestatus.siikkari.net` (optional; absence is normal). Looked up only after a terminal failure the listener already sees. Never gates playback. | `serviceStatusDomain`                                                              |
| Runtime leaf pins (authoritative) | `CertificateFingerprint` digests (raw 32-byte SHA-256 of leaf DER). Never compare hex strings at runtime. Validator accepts **any** entry in the list.                                                     | `pinnedFingerprintDigests`                                                         |
| Sole production leaf pin (`*.siikkari.net`) | Colon-hex: `32:82:5E:97:8C:F7:1F:F1:0C:F6:80:9D:2D:15:C8:1D:AA:85:65:28:F4:67:D6:E5:1B:6F:7A:5F:B2:18:70:CD` (same leaf on `european` / `livestream`)                                              | `pinnedLeafFingerprintDigest` / `pinnedSiikkariLeafFingerprintDigest` (alias) / colon-hex views |
| Acceptable digests for validator | `pinnedFingerprintDigests` = sole live siikkari leaf (retired leaves are **not** accepted)                                                                                                       | `SecurityConfiguration.current`                                                    |
| Transition window             | **2027-01-01 00:00:00 GMT** through **2027-02-10 23:59:59 GMT** (`isInTransitionWindow`). End = live `*.siikkari.net` leaf `notAfter`; start is a deliberate calendar lead-in (not a strict 30-day window). | `transitionWindowStart` / `transitionWindowEnd`                                    |
| Time-skew protection          | `maxAllowedTimeSkew = 300` seconds. Any device vs. server `Date` header skew > 5 min disables leniency even inside the window.                                                                               | `SecurityConfiguration`                                                            |
| Model validation cache        | 1 hour (3600 s), success-only, in `UserDefaults` (`modelCacheDuration`). A hit requires `lastSecurityValidationModel` to equal the embedded name. Failures always re-query. Distinct from certificate pin-result caching. | `SecurityConfiguration` + `SecurityModelValidator`                                 |
| Certificate validation cache  | 10 minutes (600 s) in `CertificateValidator` (`certificateValidationCacheDuration`). A hit skips system trust evaluation only when the leaf just presented matches `pinnedFingerprintDigests`. A different leaf is evaluated again. Periodic HEAD revalidation in `DirectStreamingPlayer` uses the same constant. | `SecurityConfiguration` + `CertificateValidator`                                   |
| Pinned DoH certificates       | Leaf valid-from and expiry for `security.cloudflare-dns.com` and `dns.quad9.net`. Refresh [Pinned DNS-over-HTTPS certificates](#pinned-dns-over-https-certificates) when a leaf is reissued. The pin changes only when the public key changes. | `pinnedDoHResolvers`                                                               |

**AGENT NOTE:** Obtain everything via `SecurityConfiguration.current`. Before editing any file listed in the "Single Sources of Truth" table below (or touching DNS TXT / certificate logic), re-run the `find` command from the AI checklist above and confirm results are inside `./Core/`. The embedded name is `expectedSecurityModel`. Older names stay in Security Model History and must not be reused. That table is the only record of which cells are `(pending)` and which are published. Do not restate the current row here. Valid From and Valid Until stay `(pending)` until that name's App Store publication commit. App Version Introduced may already show the marketing version. A DNS listing is not a Valid From date.

<a id="media-apex-cutover--ssl-certificate-rotation-siikkarinet"></a>

### Streaming Media Apex and Certificate Pins (siikkari.net)

Production media uses the sole apex **`siikkari.net`**. Streaming, ping, and certificate HEAD hosts are built from `preferredStreamingDomainSuffixes` / `streamingHostCandidates(leadingLabel:)` and are never hard-coded. DNS TXT allow-list queries use the independent ordered list `securityModelDomains`. Media hosts and TXT hosts are separate SSOTs even when both use the siikkari brand.

| Surface | Current production |
|---------|--------------------|
| Streaming / ping / HEAD hosts | **Sole media apex** `siikkari.net`: `european.siikkari.net`, `livestream.siikkari.net`, and language hosts such as `finnish-eu.siikkari.net`. Source: `preferredStreamingDomainSuffixes`. |
| ATS `NSPinnedDomains` | **`siikkari.net`** (includes subdomains). SPKI: `7J4okayjKUOwgtAfSzN/iLvm/cUyoajGABocw7CkRWE=`, equal to `pinnedMediaLeafSPKISHA256Base64`. |
| Runtime leaf pins | **`pinnedFingerprintDigests`** = sole live `*.siikkari.net` leaf `32:82:5E:97:…:70:CD` (`pinnedLeafFingerprintDigest` / `pinnedSiikkariLeafFingerprintDigest`). `livestream.siikkari.net` and `european.siikkari.net` present the same wildcard leaf (`CN=*.siikkari.net`, `notAfter` **2027-02-10 23:59:59 GMT**). Retired digest `CC:F7:…:3D:CC` is not accepted — an obsolete pin enlarges the accept set. |
| DNS TXT allow-list order | **`securitymodels.siikkari.net`** (live primary) → `securitymodels.lutheranradio.eu` → `securitymodels.lutheranradio.sk`. An authoritative answer stops the walk; only a transient failure advances. |
| Informational service-status TXT | **`servicestatus.siikkari.net`**. Independent of the allow-list. Looked up only after a visible terminal failure. Cannot stop playback. See [Informational service-status TXT](#informational-service-status-txt). |

**Why a single runtime pin:** Production media is solely `*.siikkari.net`. Keeping a retired leaf on `pinnedFingerprintDigests` would accept certificates the data plane no longer serves and enlarge the MITM target set. A later rotation should **append** the next leaf for a deliberate overlap window, then **drop** the old digest once that leaf is no longer operationally required.

**Why TXT secondary and backup still exist:** Primary TXT (`securitymodels.siikkari.net`) serves the live allow-list. Secondary (`securitymodels.lutheranradio.eu`) and backup (`securitymodels.lutheranradio.sk`) mirror the same list for **transient-only** fallback when no **authoritative** answer is obtained from an earlier host (Invariant 1 ordered walk). Those TXT hosts stay on `securityModelDomains` and serve only the allow-list.

**Operational verify (copy-paste):** SPKI + leaf DER commands under [Agent Verification Commands](#agent-verification-commands); live models via primary `dig` (and secondary/backup for parity). Confirm `european.siikkari.net` presents the same wildcard leaf as `livestream.siikkari.net`.

See also: ``<doc:Security-Invariants>`` (media vs TXT separation), ``<doc:Architecture>``, [`CODING_AGENT.md`](CODING_AGENT.md#documentation--comment-standards-for-ai-coding-agents) (Documentation Standards).

## Certificate Pinning

**Security Invariant:** Runtime full-certificate pinning is performed exclusively by `CertificateValidator` (in `Core/Security/`) against `SecurityConfiguration.pinnedFingerprintDigests` (sole production leaf: live preferred-apex `*.siikkari.net`). Comparison uses constant-time `CertificateFingerprint.constantTimeMatches`. ATS SPKI pinning in `Info.plist` provides the baseline; the runtime layer adds defense-in-depth. Colon-hex values are never used for runtime decisions. Do not keep retired leaves on the acceptance list.

The app implements certificate pinning to prevent man-in-the-middle (MITM) attacks. Key details:

1. **Domains:** Streaming hosts under ``preferredStreamingDomainSuffixes`` (sole apex ``siikkari.net``, including subdomains such as `european` / `livestream` / language hosts). ATS SPKI in `Info.plist` must cover every apex that is actively used for TLS; DNSSEC host policy matches via ``hostRequiresDNSSECValidation(_:)``. DNS TXT allow-list hosts are ordered separately (`securitymodels.siikkari.net` primary, then established fallbacks).
2. **Pinned Values (runtime):** SHA-256 digests of acceptable leaf certificate DERs (32 bytes each), stored as ```CertificateFingerprint``` values in ```Core/Configuration/SecurityConfiguration.swift``` as ```pinnedFingerprintDigests``` (sole production entry: live `*.siikkari.net` via ```pinnedLeafFingerprintDigest``` / ```pinnedSiikkariLeafFingerprintDigest``` alias)
3. **Pinned Values (operator / docs):** OpenSSL-style colon-hex (uppercase), derived from the digests —
   - Sole production leaf (`*.siikkari.net`): ```32:82:5E:97:8C:F7:1F:F1:0C:F6:80:9D:2D:15:C8:1D:AA:85:65:28:F4:67:D6:E5:1B:6F:7A:5F:B2:18:70:CD```
4. **Location:** Media SPKI base64 in ```SecurityConfiguration.pinnedMediaLeafSPKISHA256Base64```, with the same bytes in the app ```Info.plist``` (```NSAppTransportSecurity > NSPinnedDomains```) so ATS enforces them. The Swift check does not read `Bundle.main`. Runtime leaf digest policy stays in ```SecurityConfiguration```; comparison in ```Core/Security/CertificateValidator.swift``` via ```Core/Security/CertificateFingerprint.swift```.

See also: ``<doc:Security-Invariants>`` (Invariant 2), the "Current Security Snapshot" table, "Single Sources of Truth" table, and [`CODING_AGENT.md`](CODING_AGENT.md) (pinned fingerprint rules + never bypass full-certificate pinning).

### Dual Pinning Methods

For enhanced security, the app uses two complementary pinning approaches:

1. **SPKI Pinning (media public key)**:
   - Pins the SHA-256 fingerprint of the certificate's public key (SPKI) in Base64 format.
   - Swift source of truth: `SecurityConfiguration.pinnedMediaLeafSPKISHA256Base64`. `AppTransportSecurityPins` compares the leaf SPKI with that constant for a host under `preferredStreamingDomainSuffixes`. An empty match set fails closed. The check does not read `Bundle.main`.
   - The app `Info.plist` keeps the same bytes under `NSAppTransportSecurity > NSPinnedDomains` (`NSIncludesSubdomains` true) so ATS enforces them on URLSession. The widget plist has no `NSPinnedDomains`.
   - Sole media apex (`siikkari.net`) is pinned so the production data plane stays defendable at the TLS layer. DoH resolver SPKIs in `pinnedDoHResolvers` are different keys.
   - Allows certificate rotations without app updates, as long as the public key remains consistent.
   - Current media SPKI (`pinnedMediaLeafSPKISHA256Base64`, equal to the app `Info.plist` entry):
     - `siikkari.net` (streaming; includes `european.siikkari.net`, `livestream.siikkari.net`, language hosts):
       - `7J4okayjKUOwgtAfSzN/iLvm/cUyoajGABocw7CkRWE=`
   - Verification: Use `openssl s_client -connect livestream.siikkari.net:443 -servername livestream.siikkari.net < /dev/null | openssl x509 -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64` and match against the `siikkari.net` pin above.

2. **Full Certificate Fingerprint Pinning (via Core/Security/ - Runtime Validation)**:
   - Authoritative acceptance list: ```SecurityConfiguration.pinnedFingerprintDigests``` (array of 32-byte ```CertificateFingerprint``` values).
   - Sole production entry: live preferred-apex pin (```pinnedLeafFingerprintDigest``` / ```pinnedSiikkariLeafFingerprintDigest``` for `*.siikkari.net`). Retired leaf digests are not accepted.
   - ```CertificateValidator``` hashes the leaf DER with stack-local storage and compares digests using constant-time equality against **any** list entry (no runtime hex string comparison).
   - Colon-hex views (```pinnedLeafFingerprint```, ```pinnedSiikkariLeafFingerprint```, ```pinnedFingerprints```) exist for README, tests, and ```openssl``` parity only.
   - Performed at runtime with a 10-minute pin-match cache and transition support. A hit skips system trust evaluation only when the leaf just presented matches `pinnedFingerprintDigests`. A different leaf is evaluated again, including transition-window leniency. Complements SPKI with exact DER matches.

This dual approach provides defense-in-depth: SPKI handles baseline TLS security and rotations, while full pinning adds runtime enforcement. During the transition period (**2027-01-01 through 2027-02-10 GMT**, keyed to the live `*.siikkari.net` leaf expiry), runtime validation may allow pinning mismatches to fall back to ATS/SPKI (subject to time-skew protection) so a coordinated leaf rotation can complete without hard-stopping streams.

The app also detects potential device time manipulation by comparing the device time with the server's Date header during validation. If a significant discrepancy (beyond 5 minutes) is detected, or if the device is in the transition period but the server is not, transition leniency is disabled for the rest of the process. That clock observation is recorded for the process. A later `Date` header inside the skew limit does not turn leniency back on and does not clear the record. The HEAD that first observes the skewed `Date` still returns the challenge result it already accepted. The next refusal of an unpinned leaf inside the window, after system trust and the media SPKI have accepted it, shows the existing listening-screen word `status_check_date_time` ("Clock"). The handshake stays rejected. A pinned leaf still plays. System trust failure, an SPKI miss, and a pin miss outside the window stay `status_security_failed`. This record is not the DNS-signature clock flag. A leniency accept is not stored in the 10-minute pin-result cache, so the next challenge re-checks the leaf. This mitigates risks of exploiting the transition window through time manipulation, ensuring stricter enforcement when anomalies are present.

This check enhances security without additional dependencies, while protecting app users and preserving a seamless streaming experience under normal conditions.

See also: ``<doc:Security-Invariants>`` (Invariant 3 — Transition Window & Time-Skew Protection), `CertificateValidator`, and the snapshot table above.

### Certificate Renewal Strategy

To ensure uninterrupted service during SSL certificate renewals, the app includes a strategic transition system:

- **Transition Period:** Lead-in before preferred-apex leaf expiry. Current window: **2027-01-01 00:00:00 GMT → 2027-02-10 23:59:59 GMT** (`notAfter` of live `CN=*.siikkari.net` on `livestream.siikkari.net` / `european.siikkari.net`; start deliberately on calendar **2027-01-01** rather than a strict T−30d). See snapshot table.
- **User Experience:** During the transition period, the app trusts ATS validation if the pinned fingerprint fails, allowing streaming to continue with a debug warning (visible in DEBUG builds)
- **Security Protection:** Transition support is automatically enabled during the defined period, with strict enforcement of the pinned fingerprint outside this window
- **Implementation:** Controlled via `Core/Security/CertificateValidator.swift` with predefined transition start and expiry dates (exposed via `isInTransitionWindow` on `SecurityConfiguration.current`)
- **Rotation-overlap list:** Prefer appending the new leaf to `pinnedFingerprintDigests` (keep the current pin during a deliberate window) and updating ATS SPKI for the active media apex (`siikkari.net`) before serving a new leaf. **Drop** the prior digest once the old leaf is no longer operationally required — do not leave retired pins on the production acceptance list. See [Streaming Media Apex and Certificate Pins](#streaming-media-apex-and-certificate-pins-siikkarinet).
- **Operator re-verify before each rotation:**
  ```bash
  openssl s_client -connect livestream.siikkari.net:443 -servername livestream.siikkari.net < /dev/null 2>/dev/null \
  | openssl x509 -noout -dates -subject
  ```
  Align `transitionWindowEnd` with the reported `notAfter` and set `transitionWindowStart` for the planned lead-in.

This approach prevents service disruption during certificate updates while maintaining security through continued ATS enforcement and time-bounded operation.

See also: the "Current Security Snapshot" (exact window dates) and ``<doc:Security-Invariants>``.

### Why SHA-256?

- Strong collision resistance
- Fast verification for frequent connections
- Suitable for public key pinning (not sensitive data)

### Verifying the Certificate Fingerprint

To check or update pinned material for the live media apex (`*.siikkari.net`):

**SPKI** (ATS / `Info.plist`):

```bash
openssl s_client -connect livestream.siikkari.net:443 -servername livestream.siikkari.net < /dev/null 2>/dev/null \
| openssl x509 -pubkey -noout \
| openssl pkey -pubin -inform pem -outform der \
| openssl dgst -sha256 -binary \
| base64
```

Match against ```SecurityConfiguration.pinnedMediaLeafSPKISHA256Base64``` and the ```SPKI-SHA256-BASE64``` value for `siikkari.net` in the app ```Info.plist``` (both `7J4okayjKUOwgtAfSzN/iLvm/cUyoajGABocw7CkRWE=`).

**Leaf DER SHA-256** (runtime / `pinnedSiikkariLeafFingerprintDigest`):

```bash
openssl s_client -connect livestream.siikkari.net:443 -servername livestream.siikkari.net < /dev/null 2>/dev/null \
| openssl x509 -outform DER \
| openssl dgst -sha256
```

Match the lowercase hex against ```pinnedSiikkariLeafFingerprintDigest``` (colon-hex in the snapshot table: `32:82:5E:97:…:70:CD`). When rotating the public key, update `pinnedMediaLeafSPKISHA256Base64` and the app `Info.plist` SPKI together. When rotating the leaf, update the digest(s) in `SecurityConfiguration.pinnedFingerprintDigests` in the same change. Then re-run CoreTests pin membership tests.

Also verify `european.siikkari.net` presents the same leaf when the cert is a shared wildcard (`CN=*.siikkari.net`).

## Memory Safety (Compile-Time and Runtime)

Defense-in-depth uses **two complementary layers**:

1. **Compile-time (Swift / Xcode)** — `SWIFT_STRICT_MEMORY_SAFETY = YES` on every target (SE-0458). The compiler flags unsafe memory operations, legacy `@preconcurrency` imports without `@unsafe`, and related patterns. Security-critical code in `Core/` uses explicit `unsafe { … }` only at C/Security framework boundaries (DNS-SD, `SecTrust`, hashing). Hot paths prefer `Span<UInt8>` / `UTF8Span` over `subdata` copies (DNS TXT rdata in `SecurityModelValidator` zero-copy borrows dns_sd `rdata` in the DNS-SD callback; DER hashing in `CertificateFingerprint` uses `Data.span`).

2. **Runtime (iOS hardware)** — Memory Integrity Enforcement (MIE), including the Enhanced Memory Tagging Extension (EMTE), on compatible devices (e.g., iPhone 17 and later with A19 or newer chips). Local validation uses Xcode 27.3 / the iOS 27.3 simulator SDK; deployment remains iOS 26.2+. This mitigates memory corruption, use-after-free, and similar issues via tagged allocations, bounds checking, and pointer authentication at runtime.

These layers are independent: strict Swift checking hardens source before ship; MIE/EMTE hardens execution on supported hardware.

The app enables additional MIE options for stricter memory protections:
- `com.apple.security.hardened-process.checked-allocations.enable-pure-data = true`: Enforces pure data allocations to prevent executable code in data regions.
- `com.apple.security.hardened-process.checked-allocations.no-tagged-receive = true`: Disallows receipt of tagged pointers from untrusted sources, preserving tag integrity.

See also: [`CODING_AGENT.md`](CODING_AGENT.md) (Strict Memory Safety (SE-0458) + "Defensive Swift Practices" + force-unwrap rules), `docs/SAFETY_PATTERNS.tex` (authoritative safe Swift idioms and preferred alternatives to `!` / `as!`), [`docs/xcode-security-settings.md`](docs/xcode-security-settings.md) (Enhanced Security / PAC / Clang catalog decisions), and the "Single Sources of Truth" table (zero-copy patterns in `SecurityModelValidator` and `CertificateFingerprint`).

## Security Model Validation

**Security Invariant:** The app **must** successfully validate that its embedded `expectedSecurityModel` (from `SecurityConfiguration.current`) appears in the comma-separated TXT record returned by a host in `securityModelDomains` **before any streaming is allowed**. Validation is performed exclusively by `SecurityModelValidator` (an actor). Successful validations are cached for exactly 1 hour (success-only, and only for that embedded name).

**Ordered host walk** (`securityModelDomains` — canonical detail in ``<doc:Security-Invariants>`` Invariant 1):

1. **Authoritative answer** = DNSSEC-validated TXT rdata accepted by the callback (including an empty set), or a present TXT RRset that local verification accepted from DNS wire data when the system query produced **zero callbacks**. A missing TXT RRset is not a verified empty set; that local failure stays temporary. A delivered non-Secure status is not replaced by that local verification.
2. **Contains expected model** → success; **stop** (later hosts not queried).
3. **Does not contain it** → permanent fail; **stop** (no fall-through).
4. **Transient** (error, timeout, no validate bit, etc.) → next host; that host is **fully trusted** if it returns an authoritative allow-list containing the expected model.

An RRSIG is accepted only while the device clock is inside its inception and expiration, inclusive. The five-minute certificate skew does not extend that window. When a well-formed signature is rejected only for that reason, and the `Date` header on the same DNS-over-HTTPS response is inside the signature and more than five minutes from the device clock, verification still fails and the listening screen shows `status_check_date_time`. A missing `Date`, or a `Date` outside the signature, keeps the ordinary offline status (`status_no_internet`). A DoH SPKI mismatch or a trust failure that never returns a `Date` stays that offline status. The signature is not accepted. `CertificateValidator` does not set this DNS flag. The same listening-screen word is also used when a clock observation has latched certificate transition leniency off and the next unpinned media leaf is refused inside the grace period. Success, a permanent TXT omission, and the next fresh validation still clear the DNS flag.

The app performs security model validation to confirm that the version in use matches an approved security implementation before streaming content. This protects against compromised or obsolete app versions.

1. **Primary domain:** `securitymodels.siikkari.net` (live operational allow-list)
   **Secondary domain:** `securitymodels.lutheranradio.eu` (transient-only mirror of the allow-list)
   **Backup domain:** `securitymodels.lutheranradio.sk` (final transient fallback)
2. **Mechanism:** Queries DNS TXT records (via `DNSServiceQueryRecord` + `kDNSServiceFlagsValidate`) from the ordered list of domains, applying the ordered host walk above.
3. **Pinned Value:** Defined in `Core/Configuration/SecurityConfiguration.swift` as `expectedSecurityModel` (currently `"hopeisland"`, always read via `SecurityConfiguration.current`)
4. **Location:** Enforced by the actor `Core/Actors/SecurityModelValidator.swift` (single source of truth for validation — see the Key Files table)
5. **Behavior:** If the app’s security model isn’t in an **authoritative** TXT set from a responding host, playback is permanently disabled with a user-facing error message (no fall-through).

See also: "Current Security Snapshot", "Agent Verification Commands", ``<doc:Security-Invariants>`` (Invariant 1), and [`CODING_AGENT.md`](CODING_AGENT.md) (Security Model + DNS TXT Validation Specifics).

### Why DNS TXT Records?

The app uses DNS TXT records on the ordered `securityModelDomains` list for lightweight, dynamic security model validation (primary `securitymodels.siikkari.net`, with secondary/backup hosts for transient failure). This mechanism allows central updating of approved security models without requiring an immediate App Store update for every user.

**DNSSEC Protection**

DNS TXT hosts on the ordered `securityModelDomains` list are expected to be under **DNSSEC-signed** zones. Today the **operational** allow-list is served from **`securitymodels.siikkari.net`** (primary): that zone uses DNSSEC with signed delegation (visible RRSIG records). Secondary (`securitymodels.lutheranradio.eu`) and backup (`securitymodels.lutheranradio.sk`) mirror the same list for transient-only fallback under the ordered host walk.

When primary (or a fallback host) is queried with the DO (DNSSEC OK) bit set (e.g. `dig +dnssec`), the response includes:
- The TXT record containing the comma-separated list of valid models:
  `"dallas,montereypark,kailuakona,sunshinecoast,maryborough,goombungee,toowoomba,brisbane,woongoolba,pimpama,hopeisland"`
- An accompanying **RRSIG** signature.

In current observed recursive responses, the **AD (Authenticated Data)** flag may **not** be set (`;; flags: qr rd ra` / `qr aa rd ra`), indicating that the recursive resolver did not perform (or did not assert) full DNSSEC validation when answering the query. Re-check primary and fallbacks with the Agent Verification Commands after any DNS publish.

**Current Validation Behavior (DNSSEC-hardened)**

The app performs the TXT query via `DNSServiceQueryRecord` **with `kDNSServiceFlagsValidate`** (strict, not `ValidateOptional`). `dns_sd.h` may deliver the TXT RRset and the DNSSEC status in **separate** callbacks. In the C reply callback:
- TXT rdata is parsed and buffered. It is not accepted on its own.
- A status callback is `kDNSServiceFlagsValidate` + `kDNSServiceFlagsAdd` with **zero-length rdata**. That callback is the validation signal, not an empty RRset. The Validate bit means status is available.
- The buffered set is accepted only when `kDNSServiceFlagsSecure` is set. Insecure, bogus, indeterminate, expired, and missing status are transient failures: the next host is tried; if every host fails that way, the validator enters `.failedTransient` (subject to retry + 1h cache bypass).
- An empty set accepted under `kDNSServiceFlagsSecure` is still an authoritative answer (permanent failure when the expected model is absent).

This provides data integrity and authenticity protection for the security model allow-list using the zone's existing DNSSEC signatures (RRSIG) and Apple's resolver.

When the 5 s watchdog fires and **no callback arrived**, `SecurityModelValidator` verifies the same TXT RRset locally (`DNSSECWalk`) from DNS wire data fetched over pinned HTTPS (`pinnedDoHResolvers`: `security.cloudflare-dns.com`, then `dns.quad9.net`). A signature or chain failure drops that walk, including every cached message, and starts a new walk bound to the next pinned resolver alone (`dns.quad9.net` alone after `security.cloudflare-dns.com`). A verified RRset stops, including one that omits the expected model. The resolvers' answers are not merged. Each production fetcher reuses one ephemeral URLSession per resolver host for that walk and finishes it when the attempt returns, before the next fetcher runs. The hosts do not share a session. `requiresDNSSECValidation` stays unset. Cache and credential storage are nil. A pin, transport, or message-shape failure still skips to the next resolver inside one query. The root is checked against `ianaRootTrustAnchors` (current IANA KeyDigests only). KSK-2024, key tag 38696, signs the root DNSKEY set as of 11 October 2026. An RSA modulus shorter than 2048 bits verifies only when the RRSIG signer is `eu` (the 1024-bit `.eu` zone-signing key, which signs the `lutheranradio.eu` DS). A modulus shorter than 1024 bits fails for every signer. Leading zero octets in the RFC 3110 modulus do not count: those octets are removed before the key is built, so padding a short modulus out to 256 bytes does not meet the 2048-bit floor. An RRSIG Labels value may equal the owner label count, or be one less when the signed name is a single wildcard label: `*.example` covers `www.example` and does not cover `a.b.example`. A wider gap is rejected, and the signed name must be in the signer zone. When more than one key in the set being checked shares an RRSIG key tag and algorithm, each of those keys is tried. The RRset fails only after every one of them fails. A key that was not in that set is not added. The root-anchor retirement check still passes the revoked key alone. A stored root digest stays trusted until `DNSSECWalk` observes that key's self-signed revoked DNSKEY. An anchor `trustUntil` also rejects that key at 2027-03-22 00:00:00 UTC and after, including when the store is empty. The revoked rdata does not match the digest, both digests remain in `ianaRootTrustAnchors`, and 11 January 2027 is not the signal. A present, signed RRset is an authoritative answer for steps 2 and 3 above, including one whose text parses to no names. A missing TXT RRset is not a verified empty set: `txtModels` returns failure, there is no NSEC or NSEC3 proof of absence, and that failure stays temporary so the next host is tried. Failed local verification is transient and the next host is tried. The DoH `AD` bit is not trusted. A callback that already delivered Insecure, Bogus, Indeterminate, expired, or Validate-without-a-status-code is not replaced. The watchdog is not lengthened, and `kDNSServiceFlagsValidateOptional` is not used.

Unvalidated (or validation-failing) responses never result in a successful model list. Permanent failure only occurs when the expected model is provably absent from a validated response.

See also: ``<doc:Security-Invariants>`` (Invariant 1), [`CODING_AGENT.md`](CODING_AGENT.md) (DNS TXT Validation Specifics), and the implementation in `Core/Actors/SecurityModelValidator.swift`.

### Informational service-status TXT

After a terminal playback failure is already visible on the main window, the app may look up one DNSSEC-signed TXT at `servicestatus.siikkari.net` (`serviceStatusDomain`). The lookup is information only. It cannot stop, block, delay, cancel, or retry playback. Play never waits for it and never reads its result.

The record format, zone-file examples, DNSSEC requirement, deletion, and the 31-day `until` limit are in [`docs/Service-Status-TXT.md`](docs/Service-Status-TXT.md). Absence of the record is normal. An unsigned, bogus, missing, or unexpected record leaves today's failure wording unchanged.

This name is independent of `securityModelDomains` and of the media apex. The query uses the same DNSSEC rules as the security-model check: Secure status, or local verification over the pinned resolvers when the system query returns no reply. A delivered non-Secure status is not replaced. The result stays in memory only, at most one lookup per 10 minutes. The system query waits 5 seconds; if it returns no reply, local verification may continue, and each pinned HTTPS request is bounded at 4 seconds. Successful playback hides the line, and so does an explicit pause. Path loss that still shows the no-internet failure keeps the line. When the network returns, playback stays paused until Play, and a shown line stays. A later visible failure inside that window may reuse the in-memory result without a second query.

#### Pinned DNS-over-HTTPS certificates

The phone’s resolver sometimes never returns a DNSSEC answer. These two hosts are pinned so the check still happens: the app downloads the DNS message over HTTPS and verifies the signatures locally. The pin accepts only the leaf that host presented. Walk order is the table order.

The dates are the leaf each host presented on 7 December 2026. They are TLS certificate lifetimes, not DNSSEC signature lifetimes. Refresh the row when the leaf is reissued. Replace the `pinnedDoHResolvers` pin only when the public key changes; a renewal that keeps the key does not. Quad9’s leaf expires first, on 31 January 2027.

| Resolver                      | Host                          | Valid from              | Expires                 | Leaf SPKI (SHA-256, base64)                    |
|-------------------------------|-------------------------------|-------------------------|-------------------------|------------------------------------------------|
| Cloudflare (malware-blocking) | `security.cloudflare-dns.com` | 2026-09-23 00:12:36 GMT | 2027-04-09 00:12:36 GMT | `Su51ohCrlXwuCq9mOfGiEyEpqQnUbmRy3putgs3+Iys=` |
| Quad9 (threat-blocking)       | `dns.quad9.net`               | 2026-07-17 00:00:00 GMT | 2027-01-31 23:59:59 GMT | `i2kObfz0qIKCGNWt7MjBUeSrh0Dyjb0/zWINImZES+I=` |

Re-measure the hosts named in the table (`pinnedDoHResolvers` lists only those two names):

```bash
for host in security.cloudflare-dns.com dns.quad9.net; do
  echo "===== $host ====="
  openssl s_client -connect "$host:443" -servername "$host" </dev/null 2>/dev/null \
    | openssl x509 -noout -dates
  openssl s_client -connect "$host:443" -servername "$host" </dev/null 2>/dev/null \
    | openssl x509 -pubkey -noout \
    | openssl pkey -pubin -outform der \
    | openssl dgst -sha256 -binary \
    | base64
done
```

On 7 December 2026 each SPKI matched the table and `pinnedDoHResolvers`.

**DNSSEC for streaming host resolution (in addition to TXT)**

In addition to the hardened TXT lookup for the security model allow-list, the app requires DNSSEC-validated DNS answers for all actual streaming, certificate-probing, and server-selection traffic:

- Every `URLSession` that talks to protected streaming hosts under any apex in `preferredStreamingDomainSuffixes` (today `*.siikkari.net` — livestream / european / language-specific subdomains) is created from `SecurityConfiguration.makeSecureEphemeralConfiguration()`.
- This sets `URLSessionConfiguration.requiresDNSSECValidation = true` (session level).
- The actual media bytes, HEAD probes used by `CertificateValidator`, and latency pings therefore obtain authenticated name-to-IP mappings before TLS + full-certificate pinning.
- If the client's resolver cannot supply a validated answer, the request fails at the URLSession layer. These failures are classified as **transient** by `DirectStreamingPlayer.StreamErrorType` (allowing recreate + cluster fallback) so that the feature remains safe on networks where full DNSSEC validation is not yet available from the recursive resolver.
- One exception: `NSURLErrorDomain` -1001 whose stream error is domain 4 and code -2102, after local A/AAAA verification of **that host** just succeeded. That verification follows the same next-resolver rule as the TXT walk: a signature or chain failure starts a new walk on the next pinned resolver alone, and a verified address set stops. That walk reuses one ephemeral URLSession per resolver host and finishes it when the attempt returns, with `requiresDNSSECValidation` left unset. `SecurityConfiguration.makeVerifiedAddressRetryConfiguration()` is the only factory that clears `requiresDNSSECValidation`, and only for that one retry. The retry connects only to those addresses. The TLS peer name stays the hostname. A redirect to another host starts a new DNSSEC-on request and does not reuse the address set. Cache and credential storage stay nil. The runtime leaf pin is unchanged. The verified-address verify callback copies the peer certificates into a private trust and waits at most `verifiedAddressPinEvaluationLimit` (10 s). Expiry rejects the handshake. A later pin result does not accept it. That wait is not the 5 s DNS TXT watchdog. `requiresDNSSECValidationForStreaming` stays true.

This gives three orthogonal DNS/TLS layers:
1. TXT allow-list (low-level dnssd + `kDNSServiceFlagsValidate`)
2. Streaming host resolution (URLSession + `requiresDNSSECValidation`)
3. Certificate (ATS SPKI + runtime DER pinning)

See ``<doc:Security-Invariants>`` (new Invariant 2) and `Core/Configuration/SecurityConfiguration.swift`.

**Verifying DNSSEC Status**
To check the current TXT record and DNSSEC-related information:

```bash
# Primary — live operational allow-list
dig +short +dnssec TXT securitymodels.siikkari.net
dig +dnssec TXT securitymodels.siikkari.net | grep -E "(^securitymodels|flags:|AD:|RRSIG)"

# Secondary / backup — transient fallback mirrors (keep consistent with primary)
dig +short +dnssec TXT securitymodels.lutheranradio.eu
dig +short +dnssec TXT securitymodels.lutheranradio.sk
```

Look for the **AD** flag (Authenticated Data) in the `;; flags:` line (useful diagnostic). For the app, success is determined by `kDNSServiceFlagsSecure` on the DNSSEC status callback in `SecurityModelValidator.dnsQueryCallback` (the Validate bit only means status is available), not solely by the AD bit in `dig` output. The system resolver controls whether that status is delivered.

### Verifying the Security Model

To check the current valid security models (query primary and fallbacks):

```bash
dig +short +dnssec TXT securitymodels.siikkari.net
dig +short +dnssec TXT securitymodels.lutheranradio.eu
dig +short +dnssec TXT securitymodels.lutheranradio.sk
```

Example primary output (captured live; always re-verify with `dig` before relying on it):

```
"dallas,montereypark,kailuakona,sunshinecoast,maryborough,goombungee,toowoomba,brisbane,woongoolba,pimpama,hopeisland"
TXT 13 3 600 20261227131239 20261225111239 34505 siikkari.net. EW0mW+SgbIXrJQxUi4DQHXK9N/wFwhcvEcoysZ+pTF0KavMdBFNvlMOI dbQTPHFU0PtZiQcU7P4t5hZXmWb6Cg==
```

Compare this output to ```expectedSecurityModel``` in ```Core/Configuration/SecurityConfiguration.swift``` (currently ```hopeisland```, obtained via `SecurityConfiguration.current`). If the app’s model isn’t listed on a **validated** responding host, validation fails permanently for that host (no fall-through on permanent absence). To update the allow-list: publish / update the TXT on ```securitymodels.siikkari.net``` (primary) and keep secondary/backup (```securitymodels.lutheranradio.eu```, ```securitymodels.lutheranradio.sk```) consistent.

See also: ``<doc:Security-Invariants>`` (Invariant 1), [`CODING_AGENT.md`](CODING_AGENT.md) (Security Model rules).

### Security Model Validation Cache

To improve resilience against transient DNS failures (e.g., network instability or temporary outages), the app implements a 1-hour persistent cache for successful security model validations. This cache is stored securely in `UserDefaults` and only applies to successful checks, ensuring the app can skip redundant DNS queries during short disruptions without compromising security.

#### Key Details:
- **Duration:** 1 hour (3600 seconds) from the last successful validation.
- **Storage:** `UserDefaults` keeps a non-sensitive `Date` under `"lastSecurityValidation"` and the embedded name that succeeded under `"lastSecurityValidationModel"`. The TXT rdata is not stored.
- **Behavior:**
  - On app launch or validation trigger: a hit is a timestamp within 1 hour, not ahead of the device clock, whose stored name equals `expectedSecurityModel`. The app then proceeds with streaming.
  - A `Date` with no stored name, or a different name, is not a hit and is removed.
  - A stored timestamp ahead of the device clock is discarded. It is not a cache hit. Otherwise a clock correction would keep the success cache fresh until that future instant.
  - Cache is only updated on successful DNS fetches (i.e., when `SecurityConfiguration.expectedSecurityModel` appears in the TXT record).
  - Failures are **not** cached—full validation (DNS query) is always performed on failure, with permanent disablement if the model is invalid.
  - An authoritative permanent failure removes the stored success pair. For the rest of that process, `.failedPermanent` is not returned to success by a timestamp that still falls inside the original hour.
  - Time handling uses an injectable `currentDate()` closure for testability and consistency.
- **Security Considerations:**
  - The cache provides a short window during which a previously successful validation remains valid. If the DNS TXT record changes, devices with a recent cache may continue for up to 1 hour. This supports availability in low-connectivity scenarios.
  - Mitigates risks like time manipulation (complements existing device/server time skew detection in certificate validation).
  - No new attack surfaces: `UserDefaults` is app-sandboxed; tampering requires device compromise.

#### Verifying the Cache
To manually inspect or clear the cache:
- Use `UserDefaults.standard.object(forKey: "lastSecurityValidation") as? Date` and `UserDefaults.standard.string(forKey: "lastSecurityValidationModel")` in code or via debugger.
- Clear via app deletion/reinstall, or remove both `lastSecurityValidation` and `lastSecurityValidationModel`.

This feature enhances availability while maintaining the app's privacy-first principles, reducing unnecessary network calls.

### Single Sources of Truth — Key Files Agents Must Know Intimately

**Security Invariant:** All security-critical constants, policy, and validation logic live **only** inside the `Core/` framework (exactly three subdirectories). `DirectStreamingPlayer.swift` and other consumers must obtain values exclusively through the public surface of `SecurityConfiguration.current`, `SecurityModelValidator`, and `CertificateValidator`. Duplication of policy or validation outside `Core/` is forbidden and will not pass security review.

| File / Symbol                                              | Responsibility                                                                 | Important notes for agents |
|------------------------------------------------------------|--------------------------------------------------------------------------------|----------------------------|
| `Core/Configuration/SecurityConfiguration.swift`           | Single source of truth for all policy and constants (`expectedSecurityModel`, sole live leaf via `pinnedLeafFingerprintDigest` / `pinnedSiikkariLeafFingerprintDigest` / `pinnedFingerprintDigests`, `isInTransitionWindow`, `transitionWindow*`, `maxAllowedTimeSkew`, `modelCacheDuration`, `certificateValidationCacheDuration`, `securityModelDomains`, `serviceStatusDomain`, `preferredStreamingDomainSuffixes`, `streamingHostCandidates(leadingLabel:)`, `hostRequiresDNSSECValidation`, `requiresDNSSECValidationForStreaming`, `makeSecureEphemeralConfiguration`, `ianaRootTrustAnchors`, `pinnedDoHResolvers`, `pinnedMediaLeafSPKISHA256Base64`, `makeVerifiedAddressRetryConfiguration`, `verifiedAddressPinEvaluationLimit`, `current`) | Never duplicate these values elsewhere. The app `Info.plist` `NSPinnedDomains` SPKI must stay equal to `pinnedMediaLeafSPKISHA256Base64` so ATS enforces the same media key. That constant is not a DoH pin. Colon-hex views (`pinnedLeafFingerprint`, `pinnedSiikkariLeafFingerprint`, `pinnedFingerprints`) are for README/openssl parity only. DNS model cache (1 h) and certificate pin-result cache (10 min) are **distinct** constants. Streaming media apex (`siikkari.net` only) is **independent** of DNS TXT host order. `serviceStatusDomain` is independent of both. Do not keep retired leaf digests on the production acceptance list. The secure session factory is the central point for `requiresDNSSECValidation` + cache hardening on streaming sessions. `makeVerifiedAddressRetryConfiguration()` is the only factory that clears that flag, and only for one verified-address retry. |
| `Core/Actors/SecurityModelValidator.swift`                 | Actor-isolated DNS TXT security model validation against ordered `securityModelDomains` (`siikkari.net` primary → `lutheranradio.eu` → `lutheranradio.sk`) | Uses `kDNSServiceFlagsValidate` (strict). Buffers TXT rdata until a separate status callback and accepts it only when `kDNSServiceFlagsSecure` is set. The Validate bit means status is available. `Span<UInt8>` / `UTF8Span` zero-copy rdata borrow in the `dns_sd` callback. 1-hour success-only cache via `modelCacheDuration`. A hit requires `lastSecurityValidationModel` to equal the embedded name. A timestamp ahead of the device clock is discarded. A `Date` with no name is not a hit. `.failedPermanent` clears that timestamp and is not revived by the cache. Four-point ordered host walk (authoritative answer stops; only transient advances). A zero-callback watchdog verifies the TXT RRset locally over pinned HTTPS and does not replace a delivered non-Secure status. Entry point: `validateSecurityModel()`. The **only** place security-model DNS TXT logic is allowed. |
| `Core/Actors/ServiceStatusLookup.swift`                    | Informational DNSSEC TXT lookup for `serviceStatusDomain` after a visible terminal failure | Does not change `SecurityModelValidator`. In-memory result only. At most one lookup per 10 minutes. Successful playback hides the line; a later failure inside that window may reuse the result. Never gates Play. See [`docs/Service-Status-TXT.md`](docs/Service-Status-TXT.md). |
| `Core/Security/CertificateFingerprint.swift`               | 32-byte SHA-256 DER digest type + stack-local hashing via `Data.span` + constant-time `constantTimeMatches` | Runtime code must never compare hex strings. Materializes colon-hex only for docs/tooling. |
| `Core/Security/CertificateValidator.swift`                 | Runtime full-certificate (DER) pinning + 10-minute **pin-match** cache (`certificateValidationCacheDuration`) + transition window + device/server time-skew protection | Complements (does not replace) ATS SPKI pinning from the app `Info.plist`. The URLSession challenge handler and the Icecast resource loader (`StreamingSessionDelegate`) pass the host into `validateStreamingServerTrust(_:host:)`, which checks `pinnedMediaLeafSPKISHA256Base64` before the leaf digest. A missing host fails closed. Uses `pinnedFingerprintDigests`. A pin-cache hit still requires that digest on the trust just presented. Must **not** read `modelCacheDuration`. Leniency accepts are not cached. Time skew > 5 min, or a device clock inside the window while the server `Date` is outside, latches leniency off for the process and does not re-enable it. That clock observation stays recorded. The next in-window refusal of an unpinned leaf is the listening-screen clock word; other certificate refusals stay `status_security_failed`. |
| `DirectStreamingPlayer.swift` (+ domain extensions; streaming delegates) | Main audio engine façade; embeds security model in stream URLs; domain files own catalog, server selection, attach, recovery, resource loader, periodic Core pin HEAD revalidation; consumes validators; resource-loader sessions via the Core secure factory | Consumes the Core single sources of truth (including DNSSEC-enabled sessions). No policy duplication. Error classification treats DNSSEC-unavailable cases as transient. Isolation map on the façade documents domain ownership. Connect readiness is AVPlayer item status + resource-loader timeouts (no adaptive handshake-budget Task). TLS trust is Core pin + ATS SPKI only. The Icecast challenge passes the host into `validateStreamingServerTrust` and cancels an empty host, so transition-window leniency cannot accept a leaf the media SPKI check rejects. |

**Core Framework Surface Area (mandatory rule):** Any new security logic, certificate handling, or validation must be added inside `Core/` under the appropriate subdirectory (`Configuration/`, `Actors/`, or `Security/`) and exposed through the existing public types. Duplication in the main app, `LutheranRadioWidget/`, or elsewhere is not permitted.

The authoritative security invariants and architecture are documented in the `Core` framework's DocC catalog (preferred reading experience: build DocC in Xcode via Product → Build Documentation, or search "Core" in the Developer Documentation window).

Source articles (also on GitHub):
- [Security Invariants](https://github.com/jarilammi/lutheran.radio/blob/HEAD/Core/Core.docc/Articles/Security-Invariants.md)
- [Architecture](https://github.com/jarilammi/lutheran.radio/blob/HEAD/Core/Core.docc/Articles/Architecture.md)

See also: the "Current Security Snapshot" table above, [`CODING_AGENT.md`](CODING_AGENT.md) (Key Files table + Core Framework Surface Area rule + "before writing any code..." checklist), ``<doc:Security-Invariants>``, ``<doc:Architecture>``.

**Non-security cross-target widget sources (`WidgetSurface` + membership exceptions)**

Two layers keep app, widget extension, and Live Activity presentation aligned. **Security stays in `Core/` only.**

**1. `WidgetSurface` embedded framework (presentation-only)** — linked by the main app (Embed & Sign), `LutheranRadioWidgetExtension` (link only), `LutheranRadioWidgetTests`, and `WidgetSurfaceTests`. Holds visual-state vocabulary, presentation mappers, intent **planning**, timeline blueprints, liveness policy, metadata display models, pure language chrome, and pure Provider presentation assembly (e.g. `PlayerVisualState.swift`, `PlaybackIntent.swift`, `PlayerEvent.swift`, `PlayerPresentation.swift`, `StreamProgramMetadata.swift`, `LutheranRadioLiveActivityAttributes.swift`, `WidgetEventObserver.swift`, `WidgetIntentCoordinators.swift`, `WidgetTimelineEntryFactory.swift`, `WidgetLivenessPresentation.swift`, `WidgetNowPlayingDisplay.swift`, `WidgetLanguageDisplay.swift`, `WidgetProviderPresentationAssembly.swift`). Prefer this framework for new presentation-only shared code. Do not import `SharedPlayerManager` into WidgetSurface (circular: the actor already imports WidgetSurface).

**2. Membership-exception sources under `Lutheran Radio/`** — compiled into the main app, extension, and `LutheranRadioWidgetTests` via File System Synchronized Group `membershipExceptions` (cannot move into `WidgetSurface` without a circular dependency on `SharedPlayerManager`):

- `SharedPlayerManager.swift` + extensions (`+PlaybackPipeline`, `+AppGroup`, `+LiveActivityMirrors`, `+Persistence`, `+PrivacyClear`, `+DebugTestSeams`) — actor + `PersistedWidgetState` + authoritative `PlayerEvent` emission
- `DirectStreamingPlayer+WidgetStub.swift` — extension-only DirectStreamingPlayer type surface
- `WidgetDisplayModels.swift` — `WidgetProviderSnapshotResolver` snapshot hygiene / catalog labels; catalog-aware `displayLanguageName(for:)` wrapper
- `WidgetIntentExecution.swift` — AppIntent perform SSOT and side effects
- `WidgetInteractiveIntents.swift` — Live Activity / home / Control interactive AppIntent types (main-app `AudioPlaybackIntent` / `LiveActivityIntent`; `supportedModes = .background`)
- `MediaTransportLatencyTimeline.swift` (DEBUG-only structured latency timeline for media-transport / Live Activity / extension-drain measurement; stripped from Release)
- `WidgetRefreshManager.swift` + `WidgetRefreshManager+TestSupport.swift` (DEBUG harness) — debouncing + active-widgets privacy gate
- `Localizable.xcstrings` (extension + extension-profile tests)

See `CODING_AGENT.md` ("Cross-target widget sources and `WidgetSurface`") for agent rules. Security items stay in `Core/`.

**Widget unit-test targets** (included in the default `Lutheran Radio.xctestplan` full-suite gate):

| Target | Profile | Role |
|--------|---------|------|
| `LutheranRadioWidgetTests` | Extension compile profile (**no** `LUTHERAN_MAIN_APP`) | Intent `perform*` SSOT, coordinators, factory, liveness under extension sources |
| `WidgetSurfaceTests` | Pure `WidgetSurface` | Swift Testing for framework-only symbols |

**Event-driven player state (outside `Core/`)**

Player-domain transitions are expressed through typed `PlayerEvent` notifications. Security actors (`SecurityModelValidator`, `CertificateValidator`) remain deliberately excluded from this surface. The vocabulary and replay snapshot type live in `WidgetSurface/PlayerEvent.swift`; emission and mutation live in `SharedPlayerManager`.

| File / Symbol | Responsibility | Important notes for agents |
|---------------|----------------|----------------------------|
| `WidgetSurface/PlayerEvent.swift` — `PlayerEvent` | Canonical player-domain event vocabulary (`playbackIntentChanged`, `visualStateDidChange`, `streamDidStart` / `Pause` / `Stop` / `Fail`, `metadataDidUpdate`, `persistedWidgetStateDidUpdate`) | Pure `Sendable` enum; no side effects. Do not add certificate, DNS, or security-model cases. |
| `WidgetSurface/PlayerEvent.swift` — `PlayerCurrentState` | Replay snapshot for late subscribers (`visualState`, `playbackIntent`, `streamMetadata`, `hasError`) | Convenience accessors: `isActivelyPlaying`, `isBlockedByStickyIntent`, `isInPermanentError`. No synthesized `streamDid*` verbs in replay prefix. |
| `SharedPlayerManager` — `emit(_:)` | Central emission point after in-actor state mutations | Main-app process only (`isRunningInWidgetProcess` guard suppresses yields). Emission is strictly additive; imperative mutation paths remain primary. |
| `SharedPlayerManager` — `events` | Live `AsyncStream<PlayerEvent>` | Delivers events after subscription only. Widget extensions cannot observe this stream. |
| `SharedPlayerManager` — `currentState` | Authoritative present-state snapshot | Read at observation start; use with `makeEventsStreamWithReplay()` for late subscribers. |
| `SharedPlayerManager` — `makeEventsStreamWithReplay()` | Per-subscriber stream: four synthesized prefix events from `currentState`, then live forward | Materializes the shared live stream while actor-isolated and yields before return so forwarding iterators attach before callers drive mutations. |
| `SharedPlayerManager` — `PersistedWidgetState` / `loadPersistedWidgetState()` / `savePersistedWidgetState()` | In-process session snapshot for widget refresh derivation | Memory-only **session** within a runtime (OI-1); cold launch resets to factory `.prePlay` via `resetToFactoryDefaultsOnLaunch()`. Extension Providers also read privacy-gated ``homeWidgetLiveChrome`` / ``homeWidgetStreamMetadata`` (not `events`). |
| `SharedPlayerManager` — `currentPlaybackIntent` / `PlaybackIntent` | Authoritative playback intent decisions | Sticky pause/lock semantics; stream-failure paths preserve intent for auto-resume. |
| `WidgetRefreshManager` — `handlePlayerEvent` | Tier 2 consumer: sole main-app **mutation-path** timeline driver | Routes through `refreshIfNeeded(..., trigger: .playerEvent)`; privacy/teardown gates, debounce, coalesce unchanged. Imperative triggers: lifecycle / teardown / extensionOptimistic / mediaSurface (`WidgetRefreshTrigger`). |
| `RadioPlayerCoordinator/beginObservingVisualStateForChrome()` | Primary durable **main-app** play/pause + status-pill paint | Multi-cast ``makeEventsStreamWithReplay()`` → ``updateUI(for:)`` on ``visualStateDidChange`` (no second engine status required). Status path is demoted race lead + errors via pure ``RadioPlayerChromeVisualResolver``. Non-forcing. See docs/Widget-Presentation-Dataflow.md (main-app chrome authority). |
| `WidgetSurface/WidgetEventObserver` | Shared observation helper for `PlayerEvent` streams and Live Activity `contentUpdates` | Cancel-before-start task lifetime; used by `WidgetRefreshManager` and `RadioLiveActivityManager`. |

**Non-forcing rule:** Event emission and observation are additive. Engine mutation, snapshot writes, and widget optimistic `persistOptimisticWidgetSnapshot` remain primary for state. Main-app **mutation-path** home-widget reloads are driven by the Tier 2 observer (`WidgetRefreshTrigger.playerEvent`); imperative `refreshIfNeeded` remains for lifecycle, teardown, extension optimistic, and optional media-surface coordination. Dual-path inventory: [`docs/Event-Driven-Refactor-Roadmap.md`](docs/Event-Driven-Refactor-Roadmap.md) Tier 4 §2. Widget extension processes never originate authoritative `PlayerEvent` yields.

Canonical architecture detail: ``<doc:Architecture>`` ("Event-Driven Player Architecture (Outside `Core/`)"). Backlog and protected test contracts: [`docs/Event-Driven-Refactor-Roadmap.md`](docs/Event-Driven-Refactor-Roadmap.md). Widget/Live Activity presentation flow: [`docs/Widget-Presentation-Dataflow.md`](docs/Widget-Presentation-Dataflow.md). Canonical test files: `Lutheran RadioTests/SharedPlayerManagerEventTests.swift` (core emission/replay) with failure / mutation-order / stream-switch / media-surface / cold-launch / latency sibling suites, `WidgetRefreshManagerEventTests.swift`, `WidgetEventObserverTests.swift`, plus extension-profile `LutheranRadioWidgetTests/` (thin presentation smoke) and pure `WidgetSurfaceTests/` (full presentation matrices).

**Widget & Live Activity presentation surfaces**

Home widgets (via `SimpleEntry`) and Live Activities (via `ContentState`) consume three narrow, pre-derived presentation value types:

- `PlayerStatusPresentation` (status indicator)
- `PlayerControlPresentation` (play/pause control)
- `WidgetNowPlayingDisplayModel` (program title + speaker + emphasis)

Derivation happens once in the WidgetKit `Provider` (for `SimpleEntry`) or once at the top of Live Activity view bodies / outer Dynamic Island closures. Leaf views and region builders read only the narrow slices.

See [docs/Widget-Presentation-Dataflow.md](docs/Widget-Presentation-Dataflow.md) for the snapshot-driven pattern, rationale, terminology, and contributor guidance. The same surfaces are used by the Control widget and the main player UI.

**Widget & Live Activity functionality (intents, stacking, media coordination)**

| Topic | Document / symbol |
|-------|-------------------|
| Presentation contract (three narrow surfaces) | [docs/Widget-Presentation-Dataflow.md](docs/Widget-Presentation-Dataflow.md) |
| Backlog + architecture status | [docs/Widget-Functionality-Roadmap.md](docs/Widget-Functionality-Roadmap.md) |
| Presentation framework | `WidgetSurface/` (coordinators, timeline factory, liveness, display models, language chrome, pure Provider assembly) |
| Intent execution (cross-target) | `WidgetIntentExecution` in membership-exception `WidgetIntentExecution.swift` |
| Interactive AppIntent types (app + extension) | `LiveActivityTogglePlaybackIntent` / `WidgetPlayRadioIntent` / `ToggleRadioIntent` in membership-exception `WidgetInteractiveIntents.swift` (`AudioPlaybackIntent` + `LiveActivityIntent` on the app profile; `supportedModes = .background`) |
| Provider presentation assembly (pure) | `WidgetProviderPresentationAssembly` in `WidgetSurface/` |
| Provider snapshot hygiene (SPM-coupled) | `WidgetProviderSnapshotResolver` in membership-exception `WidgetDisplayModels.swift` (``resolveHomeWidgetChromeFields``: agreement → session; disagreement → fresher `updatedAt`; neither → factory; session → ``homeWidgetStreamMetadata`` for program title) |
| Privacy-gated home live chrome (cross-process paint) | App Group ``homeWidgetLiveChrome`` + [`docs/Home-Live-Chrome-App-Group-Mirror-Design.md`](docs/Home-Live-Chrome-App-Group-Mirror-Design.md); presentation dataflow § cross-process live chrome |
| Now Playing + LA stacking, start policy, language/playing ensure, deferred recreation | [docs/Live-Activity-Stacking-and-Media-Surfaces.md](docs/Live-Activity-Stacking-and-Media-Surfaces.md) (later locked-phone use found language, glyph, pause and Play landing; a same-visual program title on an already-playing card can stay on the live-stream fallback while the scene is inactive; a limitation sentence there can be wrong; become-active remains the presentable heal when a lag is actually seen) |
| Media surface refresh wrapper | `SharedPlayerManager.refreshAllMediaSurfaces(liveActivity:widgetRefresh:widgetRefreshImmediate:)` |
| Intent + snapshot contract tests (main-app host) | `WidgetIntentContractTests.swift`, `WidgetIntentPendingDrainTests.swift`, `WidgetIntentJoinedRoundTripTests.swift`, `WidgetDisplayModelsTests.swift` |
| Extension-profile widget tests | `LutheranRadioWidgetTests/` (no `LUTHERAN_MAIN_APP`) |
| Pure `WidgetSurface` tests | `WidgetSurfaceTests/` |
| LA diff suppression tests | `RadioLiveActivityManagerTests.swift` |
| Widget refresh consumer tests | `WidgetRefreshManagerEventTests.swift` |

`DirectStreamingPlayer.swift` and `Core/Security/CertificateValidator.swift` now consume these shared components instead of duplicating logic. The prior refactor improved maintainability/testability while enforcing Swift 6 strict concurrency + `SWIFT_STRICT_MEMORY_SAFETY = YES` on all targets and preserving identical runtime behavior and security guarantees.

### Security Model TXT Record Usage

Lutheran Radio's security system uses a DNS TXT record to ensure only trusted app versions can stream content. The longest practical TXT record length for this purpose is about 450 bytes, which fits within standard DNS limits and supports up to 40-50 security model names (like "landvetter" or "nuuk"). This is more than enough for the current 117-byte record (one length octet plus 116 characters). If you need to use more names in the future, check that your DNS supports larger messages (EDNS0) and test the app to confirm it can handle them. Keep an eye on how your DNS behaves to ensure everything works smoothly, keeping the app secure and reliable for all users.

### Security Model History

This table is the source of truth for the historical record of security models (per [`CODING_AGENT.md`](CODING_AGENT.md)). 

**Security Invariant:** Each security model name must be unique and never reused. Reusing a prior name could allow an obsolete app version to pass DNS TXT validation. Live active models are determined solely by the current DNS TXT record (see "Current Security Snapshot" and verification commands above). The table below records introduction and deprecation for auditing and safe name selection.

| Security Model Name | Valid From         | Valid Until        | App Version Introduced |
|---------------------|--------------------|--------------------|------------------------|
| `turku`             | April 8, 2025      | April 20, 2025     | 1.0.4                  |
| `mariehamn`         | April 15, 2025     | July 26, 2025      | 1.0.7                  |
| `visby`             | May 26, 2025       | July 26, 2025      | 1.1.1                  |
| `landvetter`        | June 1, 2025       | July 26, 2025      | 1.1.2                  |
| `nuuk`              | June 15, 2025      | July 26, 2025      | 1.2.1                  |
| `stjohns`           | July 22, 2025      | August 20, 2025    | 1.2.3                  |
| `dc`                | July 27, 2025      | April 18, 2026     | 1.2.4                  |
| `florida`           | August 24, 2025    | April 18, 2026     | 1.2.7                  |
| `tampa`             | August 31, 2025    | April 18, 2026     | 1.2.8                  |
| `atlanta`           | October 6, 2025    | April 18, 2026     | 26.0.1                 |
| `birmingham`        | November 9, 2025   | April 18, 2026     | 26.0.2                 |
| `houston`           | March 3, 2026      | August 26, 2026    | 26.3.0                 |
| `starbase`          | May 18, 2026       | August 26, 2026    | 26.5.0                 |
| `fredericksburg`    | June 2, 2026       | August 26, 2026    | 26.5.1                 |
| `brenham`           | June 23, 2026      | August 26, 2026    | 26.5.2                 |
| `dallas`            | August 1, 2026     | (ongoing)          | 26.6.0                 |
| `montereypark`      | October 3, 2026    | (ongoing)          | 27.0.1                 |
| `kailuakona`        | October 31, 2026   | (ongoing)          | 27.2.0                 |
| `sunshinecoast`     | November 5, 2026   | (ongoing)          | 27.2.1                 |
| `maryborough`       | November 12, 2026  | (ongoing)          | 27.2.2                 |
| `goombungee`        | November 19, 2026  | (ongoing)          | 27.2.3                 |
| `toowoomba`         | November 27, 2026  | (ongoing)          | 27.2.4                 |
| `brisbane`          | December 9, 2026   | (ongoing)          | 27.3.0                 |
| `woongoolba`        | December 13, 2026  | (ongoing)          | 27.3.1                 |
| `pimpama`           | December 25, 2026  | (ongoing)          | 27.3.2                 |
| `hopeisland`        | (pending)          | (pending)          | 27.3.3                 |

**Notes:**
- **Valid From:** The App Store publication date for this name. Stays `(pending)` until that publication commit. A DNS listing is not this date.
- **Valid Until:** Stays `(pending)` until the same publication commit, then `(ongoing)` until a later commit records deprecation. Do not write `(ongoing)` while Valid From is `(pending)`.
- **App Version Introduced:** The marketing version that first contains this name in `expectedSecurityModel`. Fill it when that version is assigned. Filling it does not publish the row and does not change Valid From or Valid Until. Use `(pending)` only when no marketing version has been assigned. Do not copy the previous row's version.
- Cross-check live TXT (via the Agent Verification Commands) for the set of currently active models. This table is the historical source of truth.

When introducing a new security model (requires security review + documentation upgrade):

1. Choose a unique name not listed in the table (e.g., a distinct city or codename). Confirm it has never been used.
2. Update `expectedSecurityModel` in `Core/Configuration/SecurityConfiguration.swift` (the only allowed location).
3. Add the new name to the DNS TXT record for `securitymodels.siikkari.net` (primary) and keep secondary/backup (`securitymodels.lutheranradio.eu`, `securitymodels.lutheranradio.sk`) consistent.
4. Append a row. Set Valid From and Valid Until to `(pending)`. Set App Version Introduced to the marketing version that contains the new `expectedSecurityModel`, or `(pending)` if that version is not assigned yet. Do not date the row from a DNS listing. Do not set Valid Until to `(ongoing)`. Do not copy the previous row's App Version Introduced. The publication commit later sets Valid From to the App Store date and Valid Until to `(ongoing)` and does not change the version cell.
5. Update the "Current Security Snapshot" and any live example outputs in this README only after `dig` shows the new name on the primary TXT host.
6. Improve surrounding documentation per the Documentation & Comment Standards in [`CODING_AGENT.md`](CODING_AGENT.md) (add "Why", Security Invariant callouts, cross-links to ``<doc:Security-Invariants>`` and the Architecture article, update agent checklist context if needed).
7. Run the mandatory find command + build/test gates. Include security impact assessment in the PR.

See also: ``<doc:Security-Invariants>`` (Invariant 1 and "Enforcement"), "Verifying the Security Model" section above, [`CODING_AGENT.md`](CODING_AGENT.md) (Security Model rules + Security Model History Reference + response style requirements).

### Why Track Security Model Names?

Security model names (e.g., ```dallas```, ```montereypark```, ```kailuakona```, ```sunshinecoast```, ```maryborough```, ```goombungee```, ```toowoomba```, ```brisbane```, ```woongoolba```, ```pimpama```, ```hopeisland```) are embedded in the app and validated against the DNS TXT record before any streaming is permitted. Once a name is used, it becomes part of the app's permanent history and may still exist in older App Store versions. Reusing a name could allow an older version to pass validation in some cases.

**Why this matters (explicit invariant):** The DNS TXT mechanism plus the history table together provide a forward-only, collision-resistant way to rotate the approved security implementation without breaking the "no bypass" rule or requiring clients to trust arbitrary future names.

By maintaining this table we ensure that:

- New security model names are unique and avoid collisions with past names.
- The complete history of security models is transparent for debugging, auditing, and security reviews.
- Contributors and agents can easily pick a fresh name (e.g., a unique city, codename, or identifier) when implementing a new security model.
- Future agents reading this file have the full context required by the layered permanent sources order in `CODING_AGENT.md`.

Every change that touches this section must leave the file strictly more usable for the next agent (better self-contained reasoning, explicit links, and up-to-date verification commands).
