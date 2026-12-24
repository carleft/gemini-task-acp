<div align="center">

# gemini-task-acp

[English](https://github.com/carleft/gemini-task-acp/blob/main/README.md) | [简体中文](https://github.com/carleft/gemini-task-acp/blob/main/README.zh-CN.md)

**Use your signed-in Gemini.app (Task mode) inside T3 Code and other ACP clients.**

[![npm](https://img.shields.io/npm/v/gemini-task-acp?style=flat-square)](https://www.npmjs.com/package/gemini-task-acp)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?style=flat-square)](https://github.com/carleft/gemini-task-acp)
[![ACP v1](https://img.shields.io/badge/ACP-v1-0969da?style=flat-square)](https://agentclientprotocol.com)
[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-orange?style=flat-square)](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE)

```sh
npm i -g gemini-task-acp
```

[What it does](#what-it-does) · [Requirements](#requirements) · [Quick Start](#quick-start) · [Privacy](#privacy-and-safety) · [Limitations](#limitations) · [Configuration](#commands-and-common-configuration) · [Troubleshooting](#troubleshooting) · [License](#development-and-license)

</div>

> **Unofficial project:** `gemini-task-acp` is an independent project not affiliated with or endorsed by Google or Gemini. It only drives your own installed, signed-in `Gemini.app` on your local Mac.

<a id="what-it-does"></a>
## What it does

- **Reuses your `Gemini.app` sign-in:** Connect your existing local Google session to ACP clients—no API keys or extra cloud logins.
- **Streams replies and thoughts cleanly:** Reads assistant text and thinking updates from Gemini's local store and forwards them over ACP v1 stdio.
- **Supports interactive control:** Sends prompts, cancels running turns, manages session resume/listing/titles, and discovers switchable models dynamically.
- **Forwards native permission cards:** When Gemini asks to access a folder or run a tool, the card is forwarded to your client via `session/request_permission`.
- **Self-contained macOS binary:** The npm package bundles a universal (`arm64` + `x64`) native Swift binary with no `postinstall` script or extra download.
- **Built-in diagnostics:** `gemini-task-acp doctor` checks Accessibility, `Gemini.app`, sign-in state, lock/display status, and local database readability.

### How it works

![gemini-task-acp local architecture](https://raw.githubusercontent.com/carleft/gemini-task-acp/main/docs/assets/architecture.svg)

- **Standard ACP over stdio:** Your client (such as T3 Code or Zed) communicates with `gemini-task-acp` over local stdio using the Agent Client Protocol—no open ports or separate server needed.
- **Accessibility as the control plane:** `gemini-task-acp` uses macOS Accessibility APIs to drive the official `Gemini.app` (sending prompts, switching chats, approving permission cards, and stopping turns).
- **Read-only local replies:** Assistant replies and progress updates are read directly from Gemini's encrypted local database in read-only mode (decrypted locally with your macOS Keychain approval) without ever modifying Gemini's storage.
- **No network or injection:** `gemini-task-acp` makes no network requests and never injects code into or patches `Gemini.app`. Your Google sign-in and all cloud traffic remain strictly inside the official app.

<a id="requirements"></a>
## Requirements

- **macOS 14 (Sonoma) or later** (Apple Silicon or Intel).
- **Node.js 18+** for installing via npm.
- **Official `Gemini.app`** (`com.google.GeminiMacOS`) installed, signed in, and **running on the same Mac** (this bridge does not launch Gemini for you).
- **Accessibility permission** granted to the **host app** launching `gemini-task-acp` (for example, `T3 Code`, `Terminal`, `iTerm2`, or `Zed`)—not to the binary itself.
- **Unlocked screen and awake display** so macOS WindowServer exposes Gemini's main window to Accessibility.
- **Keychain access to `Gemini Safe Storage`:** Because replies are read from Gemini's encrypted local database, macOS will ask to allow Keychain access to `Gemini Safe Storage`. You may need to enter your macOS login password or use Touch ID; choose **Always Allow** so the same version does not prompt again.

<a id="quick-start"></a>
## Quick Start

### 1. Install

Install globally via npm (recommended):

```sh
npm i -g gemini-task-acp
npm update -g gemini-task-acp   # upgrade later
```

> **About `npx` (fallback only):** Use `npx -y gemini-task-acp` only when T3 Code cannot find your global `gemini-task-acp` command and you do not want to enter an absolute path. It will not necessarily prompt on every launch if the same cached binary is reused and already allowed, but `npx` may resolve, update, or cache a different package copy over time; a changed binary or version can trigger macOS Keychain authorization again. A global install is more stable.

### 2. Connect T3 Code

`gemini-task-acp` is not in the official ACP Registry because the registry expects ACP `authMethods`, while this server reuses your `Gemini.app` sign-in. Add it once as a local ACP command:

1. Open T3 Code → **Settings → Providers → Add provider → Show more → Local ACP command**.
2. Set **Command** to `gemini-task-acp`.
   - If T3 Code launched from the desktop cannot find it, run `which gemini-task-acp` (or `npm prefix -g`) in a terminal and paste the full absolute path.
   - As a fallback only, set **Command** to `npx` with **Arguments** `-y` and `gemini-task-acp` (one per row).
3. Leave **Arguments** empty when using the global command, and set **Display name** to `Gemini Task ACP`.
4. Add and enable the provider, then select **Gemini Task ACP** and send a prompt.

### 3. Grant first-run permissions and verify

1. **Accessibility:** Open **System Settings → Privacy & Security → Accessibility** and enable the host app (**T3 Code**, or **Terminal / iTerm2** when running `doctor` manually).
2. **Keychain:** On your first reply read, macOS prompts for `Gemini Safe Storage`. Authenticate with your login password or Touch ID and choose **Always Allow**.
3. **Gemini permission cards:** When Gemini needs access to a workspace folder or tool, its native card is forwarded to T3 Code so you can approve or reject it there.
4. **Verify readiness:**
   ```sh
   gemini-task-acp doctor
   gemini-task-acp doctor --check-decrypt
   ```
   Confirm `doctor` reports ready (or `doctor --json` shows `"ready": true`) and `--check-decrypt` exits with code `0`.

### 4. Other ACP clients

After T3 Code works, you can point other ACP clients (Zed, Neovim, JetBrains) at the same command in their ACP agent config (for example, `agent_servers` in Zed's `settings.json`):

```json
{
  "command": "gemini-task-acp"
}
```

Non-T3 clients automatically use `GenericClientAdapter`. If your client cannot find the global binary, prefer the absolute path from `which gemini-task-acp` over `npx -y gemini-task-acp` to avoid extra Keychain prompts.

<a id="privacy-and-safety"></a>
## Privacy and safety

- **Read-only local database:** Opens Gemini's local SQLite store strictly in read-only mode (`mode=ro`, `PRAGMA query_only = ON`) and never writes to it.
- **Scoped in-memory decryption:** Reads `Gemini Keys` from Keychain only to parse user-data key `key_id == 2` (`key_id == 1` credentials are ignored), and zeroes key buffers with `memset_s` after use.
- **Control plane only:** Accessibility only sends prompts, scans stop/approval controls, and clicks allow or stop. It never scrapes reply text from the window.
- **No network or code injection:** Makes zero outbound network calls and never injects code into or modifies `Gemini.app`.
- **Metadata-only logs by default:** Turn logs under `~/.config/gemini-task-acp/` (`last-turn.log` and `turns/`) and `doctor --check-decrypt` record only metadata (lengths, timings, event names)—never prompt or reply text.
- **Opt-in tracing:** Content tracing (`TurnTrace`) is off by default and only enabled when you explicitly set `GEMINI_TASK_ACP_TRACE_CONTENT=1` or create `<LOG_DIR>/trace-content.enabled`.

<a id="limitations"></a>
## Limitations

- **macOS only:** Relies on macOS Accessibility, Keychain, and the macOS `Gemini.app` (non-macOS installs are rejected by npm).
- **One foreground turn at a time:** Only one active prompt can occupy `Gemini.app`'s foreground window simultaneously.
- **Must stay running and unlocked:** `Gemini.app` must remain open and signed in, with the screen unlocked and display awake.
- **Manual T3 Code setup:** Not listed in the official ACP Registry; requires adding a Local ACP command once.
- **Ad-hoc / unnotarized release signing:** Release binaries are currently ad-hoc signed, so each upgraded version has a new `cdhash` and will ask for Keychain authorization once again. (Upgrading does **not** invalidate your host app's Accessibility permission.)
- **Private storage & UI fragility:** Depends on `Gemini.app`'s private local database schema and Accessibility labels, which may break after a `Gemini.app` update.

<a id="commands-and-common-configuration"></a>
## Commands and common configuration

| Command | Description |
| --- | --- |
| `gemini-task-acp` | Start the ACP v1 stdio server (default) |
| `gemini-task-acp doctor [--json] [--check-decrypt]` | Check Accessibility, `Gemini.app`, sign-in, screen lock, display, DB readability, and cleanup stats. Does not touch Keychain unless `--check-decrypt` is passed (metadata only) |
| `gemini-task-acp gc-chats [--apply] [--delegated-only\|--all] [--older-than <sec>] [--json]` | Preview or clean expired empty shells and closed/orphan Gemini conversations from `sessions.json` (dry-run by default) |
| `gemini-task-acp --version` / `--help` | Print version or usage |

Common environment variables (empty strings are treated as unset):

| Variable | Default | Description |
| --- | --- | --- |
| `GEMINI_TASK_ACP_CLIENT_ADAPTER` | Auto | Force `generic` or `t3` adapter |
| `GEMINI_TASK_ACP_T3_PROMPT_MODE` | `compact` | T3 prompt envelope mode: `compact` or `raw` |
| `GEMINI_TASK_ACP_DELETE_ON_CLOSE` | `off` | `session/close` behavior: `off` (mark for `gc-chats --apply`, no focus steal), `delegated`, or `all` |
| `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION` | on | Set `0` / `false` / `no` to disable interactive Keychain prompts |
| `GEMINI_TASK_ACP_SCRATCH_DIRS` | empty | Colon-separated dirs where generic adapter skips `[Working Directory: ...]` |
| `GEMINI_TASK_ACP_MODELS` | dynamic | Comma-separated model list overriding dynamic discovery |
| `GEMINI_TASK_ACP_TRACE_CONTENT` | off | `1` / `true` / `on` enables opt-in `TurnTrace` JSONL logs |

See the full environment variable table and adapter detection rules in [`docs/configuration.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/configuration.md).

### Language / Locale

Output defaults to English; set `LANG=zh_CN.UTF-8` (or `LC_ALL=zh_CN.UTF-8`) for Simplified Chinese. Precedence follows standard POSIX/gettext rules (`LC_ALL` > `LC_MESSAGES` > `LANG`, empty values skipped, `C`/`POSIX` forces English and ignores `LANGUAGE`, otherwise colon-separated `LANGUAGE` wins on the first `en*`/`zh*` entry). JSON output and logs stay invariant English, and AX matching automatically supports both English and Simplified Chinese regardless of your locale. See [`docs/configuration.md#language--locale`](https://github.com/carleft/gemini-task-acp/blob/main/docs/configuration.md#language--locale) for details.

<a id="troubleshooting"></a>
## Troubleshooting

- **Command not found in T3 Code:** Desktop-launched T3 Code may not inherit your shell `PATH`. Run `which gemini-task-acp` in a terminal and paste the absolute path into **Command** (or use `npx` with `-y` and `gemini-task-acp` as a fallback).
- **Repeated Keychain prompts:** Choose **Always Allow** in the macOS prompt for `Gemini Safe Storage`. Upgrading to a new ad-hoc-signed version or letting `npx` fetch a different cached copy changes the binary hash and triggers the prompt once again.
- **Accessibility permission error:** Confirm **System Settings → Privacy & Security → Accessibility** is enabled for the **host app** launching the command (for example, `T3 Code` or `Terminal`), not the binary itself. Re-check after reinstalling or updating the host app.
- **Screen locked, display asleep, or signed out:** Run `gemini-task-acp doctor --json`. WindowServer hides Gemini's window while locked or asleep, and this bridge does not open or sign into `Gemini.app` for you.
- **Reply stuck or empty:** Inspect `~/.config/gemini-task-acp/last-turn.log` (metadata only) and run `gemini-task-acp doctor --check-decrypt`. If a recent `Gemini.app` update changed storage or UI strings, check open issues.
- **Gatekeeper warning on downloaded archive:** Prefer `npm i -g gemini-task-acp` over manually downloading unnotarized archives in a browser (which add `com.apple.quarantine`).

<a id="development-and-license"></a>
## Development and license

- Contributing, local builds, `.tgz` testing, `make test` / Live E2E, and local signing: [`CONTRIBUTING.md`](https://github.com/carleft/gemini-task-acp/blob/main/CONTRIBUTING.md)
- Documentation index: [`docs/README.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/README.md)
- Architecture & decisions: [`docs/architecture.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/architecture.md) · [`docs/decisions.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/decisions.md)
- Full configuration reference: [`docs/configuration.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/configuration.md)
- Security policy: [`SECURITY.md`](https://github.com/carleft/gemini-task-acp/blob/main/SECURITY.md)
- Changelog: [`CHANGELOG.md`](https://github.com/carleft/gemini-task-acp/blob/main/CHANGELOG.md)
- Support: [`SUPPORT.md`](https://github.com/carleft/gemini-task-acp/blob/main/SUPPORT.md)

`gemini-task-acp` is source-available under the [MIT + NO CLAUDE License (MITNC-1.0)](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE), `Copyright (c) 2026 Carl Zuo`. It grants MIT-style rights to everyone except Anthropic, PBC, its affiliates, and its products/agents (including Claude). It is not an OSI-approved open-source license; read [`LICENSE`](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE) for full terms.
