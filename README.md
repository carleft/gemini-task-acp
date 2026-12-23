<div align="center">

# gemini-task-acp

[English](https://github.com/carleft/gemini-task-acp/blob/main/README.md) | [简体中文](https://github.com/carleft/gemini-task-acp/blob/main/README.zh-CN.md)

**Connect your signed-in local Gemini.app (Task mode) to any ACP client.**

Zero-dependency macOS ACP v1 stdio server: read-only `ChatInfo2.store` decryption for assistant replies, with Accessibility (AX) for prompts, stop, and approvals on the signed-in Gemini.app.

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?style=flat-square)](https://github.com/carleft/gemini-task-acp)
[![Swift 5](https://img.shields.io/badge/Swift-5-F05138?style=flat-square)](https://github.com/carleft/gemini-task-acp)
[![ACP v1](https://img.shields.io/badge/ACP-v1-0969da?style=flat-square)](https://agentclientprotocol.com)
[![Zero Deps](https://img.shields.io/badge/deps-zero-2ea44f?style=flat-square)](https://github.com/carleft/gemini-task-acp)
[![JSON-RPC 2.0](https://img.shields.io/badge/JSON--RPC-2.0-6e40c9?style=flat-square)](https://github.com/carleft/gemini-task-acp)

```sh
git clone https://github.com/carleft/gemini-task-acp.git
cd gemini-task-acp && make
```

[Install](#install) · [Requirements](#requirements) · [Architecture](#architecture) · [Clients](#clients) · [Commands](#commands) · [Environment Variables](#env) · [Testing](#testing) · [Troubleshooting](#troubleshooting)

</div>

> [!NOTE]
> **Unofficial project notice:** `gemini-task-acp` is an independent open-source project with no affiliation or endorsement from Google or Gemini. It only drives the user's own installed and signed-in `Gemini.app` on the local machine.

`gemini-task-acp` is a zero-dependency native macOS **ACP v1 (Agent Client Protocol)** stdio server. Zed, T3 Code, Neovim, JetBrains, or your own CLI can launch it as an ACP agent.

- **Single Swift binary.** `swiftc` links directly against the system frameworks `Cocoa`, `ApplicationServices`, `Security`, `LocalAuthentication`, and `libsqlite3`.
- **DB-only reply path.** Assistant text and thoughts always come from the read-only `ChatInfo2.store` plus in-memory AES-256-GCM decryption (only `key_id == 2` / USER_DATA is parsed). Accessibility (AX) only sends prompts, scans the stop/approval control plane, and clicks allow or stop; it never reads reply text from the window.
- **Privacy boundary.** Read-only SQLite (`mode=ro`, `PRAGMA query_only = ON`); after reading the `Gemini Keys` blob into memory, only `key_id == 2` is parsed (`key_id == 1` credentials are neither extracted nor used), and in-memory buffers are zeroed with `memset_s`; decrypted content is not written to logs, `doctor --check-decrypt`, or `probe-db` by default; no network, MITM, or injection. Note that this path depends on Gemini.app's private local storage format and may break after a Gemini update.
- **Permissions forwarded as-is.** When Gemini shows an approval card, `AcpSessionServer` (`TurnExecutor.swift`) sends `session/request_permission` (`allow_once` / `reject_once`) to the client, and the client decides to allow or reject.
- **Pluggable `ClientAdapter`.** Defaults to `GenericClientAdapter`. Switches to `T3CodeClientAdapter` when T3 Code is detected; you can also select it explicitly with an environment variable.

Protocol: JSON-RPC 2.0 over stdin/stdout (one frame per line, with `"jsonrpc": "2.0"`). Logs go to stderr and the turn log, never stdout. This process does not launch Gemini and does not implement ACP `authenticate`: `authMethods` is empty, and sign-in state comes from Gemini.app.

<a id="requirements"></a>
## Requirements

> [!IMPORTANT]
> Requires macOS 14 (Sonoma) or later, a signed-in and running `/Applications/Gemini.app`, and Accessibility permission for the host application. Run `gemini-task-acp doctor` first and confirm the report indicates ready (use `doctor --json` and check `"ready": true` for a language-neutral check).

- The release binary's deployment target is 14.0.
- Gemini.app's bundle id is `com.google.GeminiMacOS`. When Launch Services can find it by bundle id, that copy is preferred.
- The host running this binary (Terminal, Zed, T3 Code, Node) has Accessibility permission: System Settings → Privacy & Security → Accessibility. Check the application that launches this process.
- All workspaces are allowed by default; you do not need to associate folders in Gemini first. The first prompt injects `[Working Directory: <cwd>]`; when directory access is needed, Gemini shows a native permission card, forwarded to the client for authorization via ACP `session/request_permission`. `GEMINI_TASK_ACP_SCRATCH_DIRS` and T3's scratch directory only skip the first-turn working directory prefix; see below.
- Only when the readiness field in the text report indicates ready (use `--json` for a language-neutral check), or `ready` / `ok` in `--json` is `true`, does it mean Accessibility, Gemini, the main window, screen lock, display, and `ChatInfo2.store` all pass, and `geminiSignedIn != false` (`null` means sign-in state was not probed and does not block `ready`). By default `doctor` still exits 0 when not ready; rely on the report fields. `--check-decrypt` exits `1` on failure; `--json` encoding failure or unknown arguments exit `1` / `2` respectively.

<a id="install"></a>
## Installation and Upgrades

> [!NOTE]
> Before the first public release, use "Local `.tgz` testing" or "From source". The npm and Homebrew sections below describe installation after release.

### Local `.tgz` Testing

Package and install a self-contained npm test package without a public release (bundles a universal native binary, ad-hoc signed by default to match the external user environment):

```sh
make npm-pack                              # generates dist/gemini-task-acp-0.0.0-dev.1.tgz by default
npm i -g ./dist/gemini-task-acp-0.0.0-dev.1.tgz
```

Use `NPM_VERSION=<semver>` to specify the test version (does not modify `Product.version` in source).

### npm (Available After Release)

Requires Node.js 18+. The npm package **self-contains** a macOS universal (`arm64` + `x64`) native binary (`vendor/gemini-task-acp`), with **no `postinstall` hook or extra network download**, and works with `npm`, `npx`, and `pnpm`. The command itself is a lightweight Node wrapper that launches the bundled `vendor/gemini-task-acp` and inherits stdio verbatim; ACP frames still flow over stdin/stdout:

```sh
npm i -g gemini-task-acp
npx gemini-task-acp
npm update -g gemini-task-acp
```

Before the first `npm publish`, use the local `.tgz` above or the source build below.

The npm package declares `"os": ["darwin"]` and `"cpu": ["arm64", "x64"]`, so installation on non-macOS platforms is rejected by the package manager; if you bypass that, the wrapper script exits with code `1` on non-darwin. Set `GEMINI_TASK_ACP_BIN` to override the bundled binary path and point to a locally built binary.

### Homebrew (Available After Release)

```sh
brew install carleft/tap/gemini-task-acp
brew upgrade gemini-task-acp
```

The Homebrew formula downloads `gemini-task-acp-v<version>-darwin-universal.tar.gz` from public GitHub Releases and requires macOS 14 (Sonoma) or later. The Homebrew commands are unavailable until a maintainer creates the public tap, configures `HOMEBREW_TAP_REPO`, and publishes a stable release; use the local `.tgz` or source build instead.

### From Source

The repo has no SwiftPM dependencies; the `Makefile` builds with `swiftc`:

```sh
git clone https://github.com/carleft/gemini-task-acp.git
cd gemini-task-acp
make
make test
```

`make` produces `.build/gemini-task-acp` (built for the current host's macOS target, suitable for local development; to build a universal release archive pinned to `-target *-apple-macosx14.0`, see `scripts/build-release.sh` in [CONTRIBUTING.md](https://github.com/carleft/gemini-task-acp/blob/main/CONTRIBUTING.md#release-maintenance)). When `GEMINI_TASK_ACP_CODESIGN_IDENTITY` or `make CODESIGN_IDENTITY=…` is set, `make` invokes `scripts/codesign-local.sh` after compiling to sign with a local Code Signing certificate, reducing repeated Keychain ACL prompts (see [Keychain and Local Rebuilds](#keychain-codesign)). `make test` first completes local signing and builds the test binary, then runs `scripts/check_architecture_dag.py` layering check, `scripts/check_design_guards.py` design-guard check, the Swift unit tests, and the `scripts/test_acp_mock.py` mock ACP protocol comparison in order. `make restart` compiles, then restarts T3's `acpRegistry_acp` provider via `scripts/restart-gemini-task-acp.mjs` and confirms the ACP probe succeeds (the restart script requires Node.js 22+). `make clean` removes `.build/`. Put `.build/gemini-task-acp` on `PATH` to use it from clients.

### First Run

1. **Accessibility permission (grant to the host app):** Open System Settings → Privacy & Security → Accessibility and check **the host app that launches `gemini-task-acp`**, not the `gemini-task-acp` binary itself. For example: check `T3 Code` when using it in **T3 Code**; check the terminal app when running `doctor` or debugging in **Terminal / iTerm2**; check `Zed` when using it in **Zed**.
2. **Keychain authorization:** The first time `Gemini Safe Storage` (`Gemini Keys`) is read, macOS shows a Keychain prompt. Choose **"Always Allow"**; the same version will not prompt again.
3. **Verify the environment:**
   ```sh
   gemini-task-acp doctor
   gemini-task-acp doctor --check-decrypt
   ```
   Confirm the `doctor` report indicates ready (or `doctor --json` shows `"ready": true`) and `--check-decrypt` exits with code `0`.

Release maintenance (signing, notarization, npm, Homebrew tap) is in [CONTRIBUTING.md](https://github.com/carleft/gemini-task-acp/blob/main/CONTRIBUTING.md#release-maintenance).

<a id="architecture"></a>
## Architecture

```mermaid
flowchart LR
    client["ACP client"] -->|"session/prompt"| exec["TurnExecutor"]
    exec --> eng["TurnEngine"]
    exec --> pres["TurnPresenter"]
    storeLayer["Store / Decode"] -->|"WAL wake + decrypt"| eng
    storeLayer -->|"mode=ro"| chatStore["ChatInfo2.store"]
    storeLayer -->|"key_id=2"| kc["Keychain Gemini Keys"]
    ax["AX control plane"] -->|"prompt / stop / approval"| app["Gemini.app"]
    exec --> ax
    eng -->|"thought / answer deltas"| pres
    pres -->|"session/update"| client
    ax -->|"tool card"| perm["request_permission"]
    perm --> client
```

### Layering and Turn Pipeline

`Sources/GeminiTaskACPKit/` is split into 8 layers with unidirectional dependencies: `Support → Core → Storage → Driver → Media → Adapters → ACP → CLI`. `scripts/check_architecture_dag.py` enforces this with an exact allowlist during `make test`; new files must first be assigned to a layer. Each `session/prompt` turn is orchestrated by `ACP/TurnExecutor`: `Storage` read-only decrypts the latest assistant row → `ACP/TurnEngine` (with `Core/StreamingDiffEngine`) performs client-agnostic thought deduplication, DB settle, and line-buffered streaming output (zero reflow) → `Adapters/*TurnPresenter` maps to `session/update` → the AX control plane sends the prompt, stops, and handles approvals.

**Decryption boundary:** `SQLITE_OPEN_READONLY` + `?mode=ro`, `PRAGMA query_only = ON`; Keychain `Gemini Safe Storage` / `Gemini Keys` is read in full into memory, only **`key_id == 2` (USER_DATA)** is parsed, `key_id == 1` (credentials) is not used, and the buffer is zeroed with `memset_s` after use. This path depends on Gemini.app's private local format and may break after a Gemini update. Settle windows are controlled by `GEMINI_TASK_ACP_DB_SETTLE` (default 2s) and `GEMINI_TASK_ACP_DB_COMPLETE_SETTLE` (default 0.15s).

For full layer responsibilities, the turn state machine, and design trade-offs, see [`docs/architecture.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/architecture.md) and [`docs/decisions.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/decisions.md).

### Five-layer Logging and TurnTrace

Metadata turn logs (`last-turn.log` / `turns/`) are layered by fixed prefixes and **contain no decrypted text**:

| Prefix | Typical events |
| --- | --- |
| `[db]` | `baseline`, `db_change` |
| `[engine]` | `begin`, `phase_change`, `diff_decision`, `confirm_read`, `reconcile_pending`, `end` |
| `[presenter]` | `presenter_emit`, `presenter_drop` |
| `[acp]` | `send_prompt`, `acp_send`, `permission_req`, `permission_res` |
| `[ax]` | `observe`, `click` |

Optional content tracing (`GEMINI_TASK_ACP_TRACE_CONTENT=1` or `<logDir>/trace-content.enabled`) writes `last-trace.jsonl` / `traces/*.jsonl`. Besides `turn_begin`, `observation_change`, `diff_decision`, and `acp_send`, the new schema adds **`engine_event`** (phase/failure/permission) and **`presenter_decision`** (emit/drop and reason).

After `initialize`, `AcpSessionServer` handles `session/new`, `session/prompt`, `session/resume`, `session/list`, `session/set_title`, `session/set_config_option`, `session/close`, model switching, and `session/cancel`; `session/set_mode` is ignored and echoed back unchanged. `session/load` is disabled (`loadSession: false`); use `session/resume` for existing sessions. Session records are written to `SessionStore`'s `sessions.json`, serialized via POSIX `flock` on `sessions.lock` and merged back under the lock. By default `session/close` only releases the driver and marks the session pending deletion (`GEMINI_TASK_ACP_DELETE_ON_CLOSE=off`, zero AX, zero focus stealing); the user runs `gemini-task-acp gc-chats --apply` explicitly to clean up. `delegated` / `all` can opt in to automatic deletion (which briefly steals focus). Only one turn can occupy Gemini's foreground window at a time. See [`docs/architecture.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/architecture.md) for the full lifecycle and `gc-chats` rules.

Chinese and English approval card strings are catalogued in [`docs/gemini-ui-catalog.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/gemini-ui-catalog.md), matched at runtime in `GeminiUICatalog`.

<a id="clients"></a>
## Clients

Clients launch this program as an ACP agent; stdio is the protocol. Both no arguments and the `acp` subcommand start the server.

### Generic ACP / Zed

Zed, Neovim, JetBrains, and other clients that report an explicit non-T3 name use `GenericClientAdapter`. This adapter does not open `~/.t3` and does not treat T3's XML as a prompt envelope (does not parse/strip `<user_request>`). Even if the process inherits `T3CODE_HOME` or `T3CODE_THREAD_ID`, a non-T3 client that reported its name stays on generic.

Generic configuration goes in each client's ACP agent definition: `agent_servers` in Zed's `settings.json`, the agent server definition of your ACP plugin for Neovim, or the ACP agent configuration for JetBrains. Minimal config:

```json
{
  "command": "gemini-task-acp"
}
```

When not installed globally:

```json
{
  "command": "npx",
  "args": ["-y", "gemini-task-acp"]
}
```

All workspaces are allowed by default: the cwd no longer has to be under a Gemini-associated parent directory, and the folder menu is not clicked automatically. The first turn of a generic session injects `[Working Directory: <cwd>]` before the prompt; when directory access is needed, Gemini shows a native permission card, forwarded to the client for authorization via ACP `session/request_permission`.

The only exception is when cwd equals or is inside an entry of `GEMINI_TASK_ACP_SCRATCH_DIRS` (colon-separated): these scratch sessions do not inject `[Working Directory: ...]` on the first turn.

### T3 Code

When the client name or title matches `t3 code` / `t3code` / `t3-code` / `t3_code`, or is exactly `t3`, `T3CodeClientAdapter` is used automatically. `chat3` and `git3` do not count. An unnamed client carrying `T3CODE_THREAD_ID` or `T3CODE_HOME` also uses the T3 adapter. Force it with:

```sh
GEMINI_TASK_ACP_CLIENT_ADAPTER=t3 gemini-task-acp
```

Values other than `generic` and `t3` are ignored.

On top of generic behavior, the T3 adapter adds:

- **Scratch means folderless.** `<T3CODE_HOME>/scratch` and its subdirectories (default `~/.t3/scratch`) do not inject `[Working Directory: ...]` on the first turn; other paths under `~/.t3` are still regular workspaces and get the working directory prefix on the first turn.
- **`<user_request>` summary.** Local session titles take the text inside that tag rather than the entire orchestration prompt.
- **T3 prompt trimming.** By default (`GEMINI_TASK_ACP_T3_PROMPT_MODE=compact`) only the top-level T3 envelope is trimmed: it keeps the `## T3 Code interaction mode: ...` section in `<t3_code_instructions>`, keeps the full `<user_request>` body, keeps only the absolute-path media/file link rendering rules from `<runtime_info>`, and strips unavailable-tool instructions and `<pull_request_linking>`. Set it to `raw` to pass through verbatim.

<a id="commands"></a>
## Commands

`--help` / `-h` may appear anywhere in the arguments. `--mock` is stripped first, then the remaining arguments are dispatched.

| Invocation | Description |
| --- | --- |
| `gemini-task-acp` | Start the ACP v1 stdio server |
| `gemini-task-acp acp` | Same as above |
| `--mock` | Combine with either startup mode. Does not touch Gemini; for protocol tests |
| `gemini-task-acp doctor [--json] [--check-decrypt]` | Checks Accessibility, Gemini.app, sign-in, screen lock, display sleep, account, `ChatInfo2.store`, authorized folders, current model, and `sessions.json` read-only cleanup stats (reclaimable empty shells, DB-gone records needing only cleanup, and closed/expired pending-cleanup delegated conversations whose DB still exists; degrades and explicitly marks unverified if the read-only DB is unreadable). Does not access Keychain by default. `--check-decrypt` reads the key and tries decrypting the latest assistant row, **outputting metadata only** (character count, `comp=`, etc., no text). `--json` uses the same fields; `--check-decrypt` exits `1` on failure |
| `gemini-task-acp probe-db [flags]` | Read-only sample of the decryption metadata timeline for the latest assistant row in `ChatInfo2.store` (`pk`, `chars`, `comp=`, `thChars=`, etc.), **no text output** |
| `gemini-task-acp gc-chats [--apply] [--delegated-only\|--all] [--older-than <seconds>] [--json]` | Cleans expired empty-shell records and orphan Gemini conversations from `sessions.json`. Dry-run by default (preview only); default `--delegated-only` cleans only empty shells and explicitly marked delegated conversations, skipping main conversations and unmarked legacy records; closed pending-deletion records with `closedAt` are not subject to `--older-than`; `--all` also cleans main conversations and unmarked legacy records. `--apply` executes cleanup; `--help` / `-h` prints help and exits `0`. Run `--apply` when no tasks are active |
| `gemini-task-acp --version` / `-v` | Prints `gemini-task-acp <version>` |
| `gemini-task-acp --help` / `-h` | Prints usage |

`probe-db` and `gc-chats` exit codes: `0` success, `1` execution/DB read/deletion failure, `2` argument error. Unknown subcommands exit `2`.

<details>
<summary><strong>probe-db flags</strong></summary>

| Flag | Description |
| --- | --- |
| `--json` | Machine-readable report (includes `keystore` and `samples`) |
| `--watch` | Repeat sampling at the interval. Samples 8 times when `--samples` is omitted |
| `--samples N` | Number of samples, 1–60. Defaults to 1 when not watching |
| `--interval-ms N` | Sampling interval, default 250, allowed 50–5000 |
| `--chat <uuid>` | Specify `ZCHATUUID`; uses the currently active session when omitted |
| `--no-interaction` | Disables interactive Keychain prompts (same as runtime `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0`) |

</details>

<a id="env"></a>
## Environment Variables

Empty strings are treated as unset.

<details>
<summary><strong>Full environment variable table</strong></summary>

| Variable | Default | Description |
| --- | --- | --- |
| `GEMINI_TASK_ACP_CLIENT_ADAPTER` | Auto-selected by client | `generic` or `t3`. Other values ignored |
| `GEMINI_TASK_ACP_T3_PROMPT_MODE` | `compact` | T3 client prompt trimming mode: `compact` (default, trims unavailable tools and redundant prose from the T3 envelope while keeping interaction mode, user body, and path rendering rules) or `raw` (pass through verbatim). Unknown values fall back to `compact` |
| `GEMINI_TASK_ACP_SCRATCH_DIRS` | empty | Colon-separated directories. When cwd equals or is inside one, the generic adapter treats the session as scratch and skips the `[Working Directory: ...]` prefix on the first turn |
| `GEMINI_TASK_ACP_MODELS` | empty (dynamic discovery) | Comma-separated model list overriding the dynamic list (when unset, no built-in hardcoded model names; the list is dynamically aggregated from the currently observed model + DB latest assistant model + Gemini plist `seenNewModelBadgeIDs`). The currently switchable model comes first; the model list is not probed by clicking the UI |
| `GEMINI_TASK_ACP_DB_SETTLE` | `2.0` | How long DB content must stay stable before flush (seconds). Invalid or non-positive falls back to 2 |
| `GEMINI_TASK_ACP_DB_COMPLETE_SETTLE` | `0.15` | Settle time (seconds) after proto reports complete/stopped. Invalid or non-positive falls back to 0.15 |
| `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION` | on | `0` / `false` / `no` disables interactive Keychain authorization (for headless / CI probes) |
| `GEMINI_TASK_ACP_TURN_TIMEOUT` | unlimited | Whole-turn timeout in seconds. Unset, non-numeric, or ≤ 0 means no cap |
| `GEMINI_TASK_ACP_ERROR_GRACE` | `15` | End the turn after an observation error persists this many seconds. `0` fails on the first error sample. Negative or invalid falls back to 15 seconds |
| `GEMINI_TASK_ACP_DELETE_ON_CLOSE` | `off` | `session/close` auto-delete policy: `off` (default, only releases and marks non-empty delegated conversations pending deletion for `gc-chats --apply`, zero focus stealing); `delegated` / `all` opt in to auto-delete (only delegated, or all conversations with a `chatUUID`, respectively; briefly steals focus via Gemini's delete confirmation dialog). Unknown values warn and fall back to `off` |
| `GEMINI_TASK_ACP_DELETE_ON_CLOSE_TIMEOUT` | `12` | Timeout in seconds for `session/close` to delete the conversation and confirm the DB entry disappears, range `1...30` (default `12`) |
| `GEMINI_TASK_ACP_GC_MIN_AGE` | `3600` | Default minimum age in seconds for `gc-chats` and `doctor` to consider a record expired (non-negative, default `3600`; closed pending-deletion records with `closedAt` are exempt) |
| `GEMINI_TASK_ACP_STATE_DIR` | `~/.config/gemini-task-acp` | Directory containing `sessions.json` |
| `GEMINI_TASK_ACP_LOG_DIR` | `~/.config/gemini-task-acp` | Turn log directory: writes `last-turn.log` and timestamped per-turn logs under `turns/`, keeping the latest 30. Metadata only, no prompt text |
| `GEMINI_TASK_ACP_LOG` | `(see LOG_DIR)/last-turn.log` | Override the `last-turn.log` path; when `LOG_DIR` is unset, the log directory is derived from its parent. Truncates `last-turn.log` at each turn start, max 200 lines per file. Never writes stdout |
| `GEMINI_TASK_ACP_TRACE_CONTENT` | off | `1` / `true` / `on` enables `TurnTrace` content JSONL; alternatively place `<LOG_DIR>/trace-content.enabled` |
| `GEMINI_TASK_ACP_TRACE_DIR` | `<LOG_DIR>/traces` | Override the trace archive directory |
| `GEMINI_TASK_ACP_CODESIGN_IDENTITY` | empty | Signing identity name for `scripts/codesign-local.sh` after local `make`. Equivalent to `CODESIGN_IDENTITY`; `GEMINI_TASK_ACP_*` takes precedence |
| `CODESIGN_IDENTITY` | empty | Same variable accepted by the `Makefile` (fallback when `GEMINI_TASK_ACP_CODESIGN_IDENTITY` is unset) |
| `GEMINI_TASK_ACP_CHAT_STORE` | `~/Library/Caches/com.google.GeminiMacOS/Gemini/<alias>/ChatInfo2.store` | Directly specify the read-only `ChatInfo2.store` |
| `GEMINI_TASK_ACP_USER_ALIAS` | Prefer `account_config`; otherwise `user1` if the cache dir contains `ChatInfo2.store` (else the first sorted dir); fall back to `user1` if none | Gemini account alias |
| `GEMINI_TASK_ACP_ACCOUNT_CONFIG` | `~/Library/Application Support/com.google.GeminiMacOS/account_config` | Account config path. The active alias is protobuf field 4 |
| `GEMINI_TASK_ACP_PLIST` | `~/Library/Preferences/com.google.GeminiMacOS.plist` | Plist containing associated-folder bookmarks |

T3 clients also read these two variables (with the `T3CODE_` prefix):

| Variable | Description |
| --- | --- |
| `T3CODE_HOME` | T3 data root. Scratch lives under `scratch/`. Defaults to `~/.t3` |
| `T3CODE_THREAD_ID` | Current thread id. Unnamed clients can use it to select the T3 adapter; `threadId` in `params` / `_meta` / `mcpServers` is also used for detection |

</details>

<a id="testing"></a>
## Testing

### `make test` (CI-safe)

`make test` first completes local signing and builds `.build/gemini-task-acp-tests`, then runs in order: `scripts/check_architecture_dag.py` layering check → `scripts/check_design_guards.py` design-guard check → Swift unit tests → `scripts/test_acp_mock.py` mock ACP protocol comparison. Checks and tests **do not access Keychain or launch Gemini.app**, making them suitable for CI and day-to-day regression.

### Live E2E: `scripts/test_acp_live.py`

Requires a locally built `.build/gemini-task-acp`, a running Gemini.app, and Keychain authorization. Runs the six cases **T1–T6** serially:

| Case | Name |
| --- | --- |
| T1 | Short reply + fast settle |
| T2 | Rich Markdown streaming |
| T3 | Multi-turn follow-up |
| T4 | Thought streaming |
| T5 | Permission approval |
| T6 | Cancel and recover |

Each run archives `run.log`, `rpc-trace.jsonl`, `stderr.log`, `summary.json`, `replay-trace.json`, and `turn-logs/` under `/tmp/gemini-acp-e2e/<timestamp>-<runId>/`. Offline self-test (built-in mock server, does not touch Gemini):

```sh
python3 scripts/test_acp_live.py --self-test
```

<a id="keychain-codesign"></a>
<a id="troubleshooting"></a>
## Troubleshooting

> [!TIP]
> Check the previous turn log `~/.config/gemini-task-acp/last-turn.log` (or the `turns/` archive under `GEMINI_TASK_ACP_LOG` / `GEMINI_TASK_ACP_LOG_DIR`) first, then run `gemini-task-acp doctor --json`. Logs record metadata only (`rawPromptLen`, `promptLen`, `promptMode`, `replySource`, `dbSettle`, `diff_decision`, etc., **no decrypted text**). `rawPromptLen` is the character count of the client's raw prompt; `promptLen` is the length after `preparePrompt` and excluding the `[Working Directory: ...]` prefix; `promptMode` records the adapter trimming mode used for that turn (`compact` / `raw` / `passthrough`). `stderr` carries startup info and `session/set_mode`; the ACP client's `stdout` always remains pure JSON-RPC.

```sh
gemini-task-acp doctor --json
gemini-task-acp doctor --check-decrypt
```

JSON fields include `ok`, `ready`, `accessibilityTrusted`, `geminiInstalled`, `geminiRunning`, `mainWindow`, `geminiSignedIn`, `screenLocked`, `displayAsleep`, `alias`, `aliasSource`, `storePath`, `storeReadable`, `storeError`, `connectedFolders`, `model`, `replySourceMode` (always `db`), `notes`, and optionally `decryptCheck`. `ready` requires Accessibility, Gemini, main window, screen lock, display, and `ChatInfo2.store` to pass, and `geminiSignedIn != false`.

### Keychain and Local Rebuilds

The first decryption triggers a macOS **Keychain** prompt for `Gemini Safe Storage` (`Gemini Keys`). Choose **"Always Allow"** in the dialog to avoid interrupting every turn.

The binary path or signature changing triggers ACL again—common cases include Homebrew Cellar upgrades, `npx` / `pnpm` pulling a new vendor copy, or an ad-hoc-signed `make` rebuild (a different `cdhash` each time).

macOS Keychain checks both the **Designated Requirement** and the **Partition ID**. A self-signed certificate can only stabilize the DR; with `TeamIdentifier=not set`, the Partition ID still falls back to the changing `cdhash`. An **Apple Development** certificate from Xcode (a free Apple ID works) carries a stable `teamid:` and is what truly avoids a prompt on every rebuild:

```sh
security find-identity -v -p codesigning   # find the "Apple Development: ..." identity name
export GEMINI_TASK_ACP_CODESIGN_IDENTITY="Apple Development: Your Name (XXXXXXXXXX)"
make
# or: make CODESIGN_IDENTITY="Apple Development: Your Name (XXXXXXXXXX)"

scripts/codesign-local.sh --check         # inspect signature and DR
```

`make`, `make test`, and `make restart` all check the signature before running; whenever `CODESIGN_IDENTITY` / `GEMINI_TASK_ACP_CODESIGN_IDENTITY` is non-empty, they re-sign with the specified identity automatically. When unset, they fall back to ad-hoc and print a warning; each rebuild will still re-trigger Keychain authorization. Click "Always Allow" once the first time you run with a new identity.

While an ACP turn waits for the user to authorize Keychain, it emits an `agent_message_chunk` via `session/update` telling the user that Keychain access is awaited (the message text is localized); after authorization or denial it appends the corresponding result so it does not look stuck.

For non-interactive environments (probes / CI), set `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0` or `probe-db --no-interaction`; authorization must already have been granted via "Always Allow".

### Gatekeeper and Unnotarized Builds

Prefer installing via **npm** or **Homebrew** rather than manually downloading unnotarized archives in a browser (browser downloads carry the `com.apple.quarantine` attribute).

Without Apple Developer ID signing and notarization, the binary in release packages is ad-hoc signed: each new version has a different binary hash (`cdhash`), so Keychain prompts for access again after upgrading to a new version; after clicking **"Always Allow"** once on a given version, that version will not prompt again.

### Accessibility Authorization and Upgrades

> [!NOTE]
> macOS TCC Accessibility permission is bound to **the host app that launches `gemini-task-acp`** (e.g., T3 Code, Terminal, Zed), not the `gemini-task-acp` binary itself. Upgrading `gemini-task-acp` (e.g., `npm update`, `brew upgrade`, or rebuilding) **does not** invalidate the host app's Accessibility permission; upgrades affect the **Keychain ACL** described above. You only need to re-confirm the host app's checkbox in System Settings → Privacy & Security → Accessibility when the host app itself is reinstalled/its signature changes, or when you switch to a different host to launch it.

<details>
<summary><strong>Screen lock, sleep, signed out</strong></summary>

`doctor` reports screen lock and display sleep. When the screen is locked, WindowServer does not hand the main window to Accessibility; when the display is asleep, the main window is temporarily unreadable. If Gemini is on the sign-in window, the report indicates that Gemini is not signed in: sign in to Gemini.app first. This program will not open Gemini for you.

</details>

## License

This project is licensed under the [MIT License](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE), `Copyright (c) 2026 Carl Zuo`.
