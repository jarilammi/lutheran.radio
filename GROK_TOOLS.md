# GROK_TOOLS.md — Tool reference for Lutheran Radio

**Purpose**: Map Lutheran Radio verification and editing work onto the tool names of the two hosts that open this repo: **Cursor** (including a Grok model inside Cursor) and the **Grok CLI**.

If you can read this file, you have tools. Use them. The live session tool list is the proof.

This file is committed alongside `CODING_AGENT.md`. It supplements that permanent prompt. It does not replace it.

**Invariant**: The live session's tool list and parameter schemas win. Call only a name that list contains. This file maps project workflow onto those names. A name from the other host's column is not a tool here.

**SeeAlso**: `CODING_AGENT.md` (permanent rules; `AGENTS.md` is a symlink to it). Its Grok compatibility bullet lists the CLI names as the typical surface (`run_terminal_command`, `read_file`, `search_replace`, `write`). On a Cursor session those names are absent; use the Cursor column below. `README.md` "AI Coding Instructions".

## Which host this session is

- **Cursor** when the live tool list includes `Shell`, `Read`, `StrReplace`, and `Write`.
- **Grok CLI** when the live tool list includes `run_terminal_command` and `read_file`.

On Cursor, `Shell`, `Read`, `StrReplace`, `Write`, `Grep`, and `Glob` are called by those names. `AwaitShell`, `TodoWrite`, `WebSearch`, `WebFetch`, `XSearch`, `Task`, `GenerateImage`, and `GenerateVideo` live in the `cursor` dynamic namespace: call `GetDynamicTools` for that tool, then `CallDynamicTool`. Omit `mcpDetails` for the `cursor` namespace. External MCP servers use `GetDynamicTools` the same way, and `CallDynamicTool` includes `mcpDetails.description`.

On the Grok CLI, discover MCP tools with `search_tool`, then call them with `use_tool`.

`Execute` (a JavaScript cell on some Cursor sessions) does not build, test, or sign this app. Xcode, git, `dig`, and `openssl` go through the shell tool.

## Host map

| Work | Cursor | Grok CLI |
|------|--------|----------|
| Run a command | `Shell` — `command`, `description`, `block_until_ms` | `run_terminal_command` — `command`, `description`, `block_until_ms` |
| Read a file | `Read` — `path`, `offset`, `limit` | `read_file` — `target_file`, `offset`, `limit` |
| Edit in place | `StrReplace` — `path`, `old_string`, `new_string`, `replace_all` | `search_replace` — `file_path`, `old_string`, `new_string`, `replace_all` |
| Create or replace a file | `Write` — `path`, `contents` | `write` — `file_path`, `content` |
| Search file contents | `Grep` — `pattern`, `path`, `glob` | `grep` — `pattern`, `path`, `glob` |
| Find files | `Glob` — `glob_pattern`, `target_directory` | `list_dir` |
| Wait on a background command | `AwaitShell` (`cursor` namespace) — `shell_id`, `block_until_ms`, `pattern` | `get_command_or_subagent_output` |
| Task list | `TodoWrite` (`cursor` namespace) | `todo_write` |
| Web search | `WebSearch` (`cursor` namespace) — `search_term` | `web_search` |
| Fetch a URL | `WebFetch` (`cursor` namespace) — `url` | `open_page` / `web_fetch` |
| Subagent | `Task` (`cursor` namespace) — `description`, `prompt`, `subagent_type` | `spawn_subagent` |
| Dynamic / MCP tools | `GetDynamicTools`, then `CallDynamicTool` | `search_tool`, then `use_tool` |

Parameter names that differ and will fail the call if swapped:

- Cursor file tools take `path`. The CLI read tool takes `target_file`. CLI edit and write take `file_path`.
- Cursor `Write` takes `contents`. CLI `write` takes `content`.
- Both shell tools wait with `block_until_ms` in **milliseconds**. Neither has a `timeout` parameter or a `background` parameter. `block_until_ms: 0` backgrounds the command immediately. The session default is 30 seconds (`30000`).

These names are absent on both hosts: `bash`, `edit_file`, `write_file`, `code_execution`, `browse_page`.

## Shell workflow (builds, git, DNS, certificates)

Run the commands below with `Shell` on Cursor or `run_terminal_command` on the Grok CLI.

On Cursor, `description` is a short phrase with no leading verb and no trailing period. It is shown after the word "Ran".

**Builds and tests** (canonical gates from `CODING_AGENT.md` — Xcode 27.3, iOS 27.3 simulator SDK):

```bash
xcrun simctl list devices available
xcodebuild -scheme "Lutheran Radio" -showdestinations
xcodebuild -scheme "Lutheran Radio" -sdk iphonesimulator27.3 \
  -destination 'platform=iOS Simulator,OS=27.3,name=iPhone 18 Pro' clean build-for-testing
# Look for: ** TEST BUILD SUCCEEDED **

xcodebuild -scheme "Lutheran Radio" -sdk iphonesimulator27.3 \
  -destination 'platform=iOS Simulator,OS=27.3,name=iPhone 18 Pro' test-without-building
# Look for: ** TEST EXECUTE SUCCEEDED **
```

Discover the destination first. Substitute a listed name and `OS=` when `iPhone 18 Pro` / `27.3` is absent. If that pair is ambiguous, pin `id=` from `-showdestinations`. Run the two gates **sequentially**. A second `xcodebuild` while the first still holds the build database produces "build database locked" / "two concurrent builds".

**How long to wait.** For `build-for-testing` and `test-without-building`, set `block_until_ms` to at least `900000` (15 minutes) on the shell call itself so the gate stays attached. A quiet stretch of 5–15 minutes can still be the suite. Leave that process running until it finishes (`CODING_AGENT.md`, Test Execution Patience). Kill it only when it is actually hung, using the pid in the shell-output header, and then fix the hang before starting another build.

If the wait expires and the command is still running, it moves to the background and keeps running. On Cursor the follow-up is one `AwaitShell` on that `shell_id`, with `block_until_ms` sized to the remaining gate (the tool's own ceiling applies; discover the schema first). A `pattern` can match `** TEST BUILD SUCCEEDED **` or `** TEST EXECUTE SUCCEEDED **`. On the Grok CLI the follow-up is `get_command_or_subagent_output`. Do not wait by running `sleep` inside the shell. Do not poll a `Task` subagent with `AwaitShell`; end the turn and take the completion notice.

`Shell` can also take `notify_on_output` when a later wakeup should match a line. The two Xcode gates are easier to judge with the long foreground wait above.

Mechanical warning-only work may use the lighter gates in `CODING_AGENT.md`. Full `test-without-building` remains mandatory for runtime, security, or user-visible changes. Report **Security impact** / **Build status** / **Localization needed**.

**Security checks** (copy-paste ready; primary host serves the live allow-list, secondary and backup mirror it for transient-only fallback):

```bash
dig +short +dnssec TXT securitymodels.siikkari.net
dig +short +dnssec TXT securitymodels.lutheranradio.eu
dig +short +dnssec TXT securitymodels.lutheranradio.sk
openssl s_client -connect livestream.siikkari.net:443 -servername livestream.siikkari.net < /dev/null 2>/dev/null \
  | openssl x509 -outform DER | openssl dgst -sha256
```

The leaf DER SHA-256 for `*.siikkari.net` must match `pinnedSiikkariLeafFingerprintDigest` / `pinnedFingerprintDigests` in `SecurityConfiguration`. See README "Current Security Snapshot" and "Streaming Media Apex and Certificate Pins". A 403 on a media URL without the security model in the query is the expected gate; see `DirectStreamingPlayer.swift`.

Other ordinary shell work: `git status`, `git diff`, `git log` (commit only when the user asks), `swift --version`, `xcrun --show-sdk-path`, `plutil`, `codesign`. Before any DNS, certificate, or security-model edit, confirm the sources are under `Core/` (`SecurityConfiguration`, `SecurityModelValidator`, `CertificateValidator`, `CertificateFingerprint`).

## Read, edit, write, search

Read with `Read` (Cursor, `path`) or `read_file` (CLI, `target_file`). Use `offset` and `limit` on large files. Prefer this over shell `cat` / `head`.

On security work, follow the layered reading order in `CODING_AGENT.md`: this repo's rules, this file, `Core/Core.docc/Articles/Security-Invariants.md`, `Core/Core.docc/Articles/Architecture.md`, the README security sections, then the implementation. Widget, Live Activity, and home-chrome work starts from the permanent docs under `docs/` (mechanism names only).

Edit with `StrReplace` or `search_replace`. Read the section first. Match existing text exactly, including indentation. Prefer a unique `old_string`. Use `replace_all` only when every occurrence should change. Re-read a non-trivial change. Security, `unsafe`, `Sendable`, and single-source-of-truth edits also improve the surrounding `///` docs and `// SAFETY:` / `// SECURITY:` comments. Certificate pinning and DNS validation stay as `CODING_AGENT.md` states them.

`Write` / `write` is for a new file or a full rewrite. Prefer surgical edit for anything that already exists.

Search contents with `Grep` or `grep` (call sites, force-unwraps, bare `@preconcurrency import` on the path you are editing). Find files with `Glob` on Cursor or `list_dir` on the CLI. Session ignore rules may hide gitignored paths; a gitignored `docs/local/` brief is still invisible to product source, DocC, permanent `docs/`, README, commits, and PR text (`CODING_AGENT.md`, Canonical Citations).

Use the task-list tool for work of three or more steps. On Cursor, `TodoWrite` requires at least two items; discover its schema first.

## Skills

Load a skill only when the session skill list prints its `SKILL.md` path, and only when the task matches. Read that file with this host's read tool. Bundled skills live under `~/.grok/bundled/skills/`. Installed skills live under `~/.grok/skills/`. Do not invent a path.

Often relevant here:

- Device or simulator screenshots, hierarchy, or taps: `device-interaction`. Physical-iPhone SpringBoard / Live Activity eyes-on follows **Device eyes-on (physical iPhone)** in `CODING_AGENT.md` and that skill when it is listed.
- SwiftUI view work: `swiftui-specialist` and `swiftui-whats-new-27`.
- App Intents (`WidgetInteractiveIntents`, shortcuts, `supportedModes`): `app-intents-specialist`. For iOS 26/27 APIs also `app-intents-whats-new-27`. Project contract stays `supportedModes` = `.background` and `openAppWhenRun` false. Siri phrases stay in `Lutheran Radio/AppShortcuts.xcstrings`. Other user-visible strings stay `String(localized:)` / `NSLocalizedString` with table `"Localizable"`. Leave shipped intent type names, `AppEnum` raw values, and phrases unchanged.
- `audit-xcode-security-settings`: the decision record is `docs/xcode-security-settings.md`. Point the skill plan `Path:` there. `ENABLE_C_BOUNDS_SAFETY` stays off, `dns_sd.h` stays unannotated, `com.apple.security.hardened-process*` stays, `ENABLE_POINTER_AUTHENTICATION` stays on. DNS TXT validation, certificate pinning, and ATS stay in `Core/` and `Info.plist`. The skill's `Xcode*` tools exist only when that MCP server is connected; otherwise read the decision record.
- `modernize-tests` and `AppIntentsTesting`: only when the user asks for a migration. Player-event, Live Activity, and widget suites stay on the XCTest patterns in `CODING_AGENT.md`. `WidgetSurfaceTests` and `CoreTests` already use Swift Testing.
- `xctrace`: profiling or hang triage only.
- `app-resizability`: only for an actual resize, Stage Manager, or foldable-window task. iPhone Duo work in this repo is the DNS security-lock path.
- `adopt-c-bounds-safety` and `building-document-based-swiftui-applications` do not apply: this tree has no first-party C, and the app is not document-based.
- A local, branch, or PR **diff** uses the `review` skill when that skill is in the session list. Proof-reading already-shipped mainline is a read and a search. Do not re-audit commits already on `master`.
- `check-work` is not installed. Leave it out.
- Generated images or video (`GenerateImage`, `GenerateVideo`, or the CLI image tools) only for icons, onboarding, or marketing assets, and only after reading the session's imagine skill. Rare on this repo.

Day-to-day work is the shell tool plus read, surgical edit, and search, using the names in the host map.

## Subagents

On Cursor, `Task` takes `description`, `prompt`, and `subagent_type`. The type has to be one the session lists (`generalPurpose` for a wide read-only sweep). `bugbot` and `security-review` run only when the user asks for that review. The child does not see this conversation: put the paths, the question, and the required result in `prompt`. A background `Task` finishes with an end-of-turn notice. Wait for that notice.

On the Grok CLI, `spawn_subagent` has no agent-type parameter; put the role in the prompt. Use `isolation: "worktree"` when the live schema offers it and the child's edits should stay off this working tree.

## Web, X, and render helpers

`WebSearch` / `web_search` and `WebFetch` / `open_page` / `web_fetch` are for Apple docs, Swift evolution, and similar checks. Names follow the host map.

X / Twitter search is rare (community mentions only) and never a security or SSOT input. On Cursor the tool is `XSearch` in the `cursor` namespace.

Render helpers, when the session defines them, belong in the final reply only. They do not read or edit the tree.

## Environment

- Working directory is the repository root.
- Toolchain: **Xcode 27.3**, language mode `SWIFT_VERSION = 6`, **iOS 27.3 simulator SDK** (`iphonesimulator27.3`). Canonical example: `platform=iOS Simulator,OS=27.3,name=iPhone 18 Pro`. `OS=` is what discovery prints. Minimum deployment target is **iOS 26.2**. GitHub CodeQL stays on Xcode 26.6 and is not the contributor gate.
- Strict Swift 6 and strict memory safety are on for every target. Clean builds emit zero Swift warnings unless the change is the warning-cleanup exception in `CODING_AGENT.md`.
- Security logic stays in `Core/`. Home and Control paint is the privacy-gated App Group `homeWidgetLiveChrome` + `homeWidgetStreamMetadata`; `reloadTimelines` is wake-only (`docs/Home-Live-Chrome-App-Group-Mirror-Design.md`, `docs/Widget-Presentation-Dataflow.md`).
- Live Activity language and lock-stretch work starts from `docs/Live-Activity-Stacking-and-Media-Surfaces.md` and `docs/Widget-Functionality-Roadmap.md`. Product comments use mechanism names.
- The event path is non-forcing and main-app only. The extension never observes `PlayerEvent` (`docs/Event-Driven-Refactor-Roadmap.md`).
- A gitignored `docs/local/` brief can guide a session. Re-verify `HEAD` with `git status` / `git log` before acting. Do not re-land commits that brief already names as shipped.

## Maintenance

Update this file when either host's tool surface changes. Prefer the host map plus the project commands over a function-call dialect that will drift. When a session schema disagrees with a cell in the map, follow the schema.

`CODING_AGENT.md` plus this file are the tool-using context for the repo. Security invariants in `CODING_AGENT.md` outrank anything here.
