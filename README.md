<div align="center">

# gemini-task-acp

[English](https://github.com/carleft/gemini-task-acp/blob/main/README.md) | [简体中文](https://github.com/carleft/gemini-task-acp/blob/main/README.zh-CN.md)

**Reuse your signed-in `Gemini.app` (Task mode) inside T3 Code and other ACP clients—alongside Codex, Claude, Antigravity, and other providers.**

[![npm](https://img.shields.io/npm/v/gemini-task-acp?style=flat-square)](https://www.npmjs.com/package/gemini-task-acp)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?style=flat-square)](https://github.com/carleft/gemini-task-acp)
[![ACP v1](https://img.shields.io/badge/ACP-v1-0969da?style=flat-square)](https://agentclientprotocol.com)
[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-orange?style=flat-square)](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE)

![gemini-task-acp bridging Gemini.app to T3 Code and other ACP clients](https://raw.githubusercontent.com/carleft/gemini-task-acp/main/docs/assets/hero.jpg)

[Quick Start](#quick-start) · [What it does](#what-it-does) · [Requirements](#requirements) · [How it works & privacy](#privacy-and-safety) · [Configuration](#commands-and-common-configuration) · [Troubleshooting](#troubleshooting)

</div>

> **Unofficial project:** Independent of Google and Gemini; it only drives your own installed, signed-in `Gemini.app` on this Mac.

<a id="quick-start"></a>
## Quick Start

### 1. Install

```sh
npm i -g gemini-task-acp
```

A global install is recommended; use `npx` only as a fallback (details below).

<details>
<summary><code>npx</code> fallback and Keychain authorization</summary>

Use `npx -y gemini-task-acp` only when T3 Code cannot find a global install and an absolute path is not practical. `npx` may resolve or cache a different package build; because releases are ad-hoc signed, a changed binary hash requires macOS Keychain authorization again. The Keychain item is named `Gemini Keys`, while the macOS prompt is titled `Gemini Safe Storage`; choose **Always Allow** for a stable global install.

</details>

### 2. Connect T3 Code

Recommended one-command setup:

```sh
gemini-task-acp setup t3
```

This registers a local ACP instance with ID `gemini` and display name `Gemini` (pass `--instance-id` to customize; `--dry-run` previews without writing). It resolves the absolute path of `gemini-task-acp` automatically and preserves existing `environment` / `commandArgs` / `displayName` on re-run. When T3 Code is running (with Node 22+ and the `t3` CLI), it updates via T3's local RPC and restarts/re-probes the provider automatically so the new version takes effect (`--no-restart` skips the toggle); when T3 Code is stopped, it backs up and atomically writes `~/.t3/userdata/settings.json` (start or restart T3 afterward). Afterward, it runs a strictly read-only `doctor --json` readiness check (never touching Keychain) and prints concise next-step fixes (`--no-check` skips it).

When run from an interactive terminal and setup will start or restart the provider, `setup t3` also writes a one-shot Accessibility request for the T3 launcher; the T3-launched provider consumes it and asks macOS for the Accessibility prompt under T3's own responsible process. See [Grant first-run permissions and verify](#3-grant-first-run-permissions-and-verify).

ACP v1 has no push "update available" notification, so after upgrading with `npm update -g gemini-task-acp`, re-run `gemini-task-acp setup t3` (or toggle/restart the provider in T3) so T3 loads the new binary and reads its updated version.

<details>
<summary>Or configure manually in the UI</summary>

Add `gemini-task-acp` once as a local ACP command; the form values should look like this:

![T3 Code 0.1.17 Local ACP command setup in three steps](https://raw.githubusercontent.com/carleft/gemini-task-acp/main/docs/assets/t3-setup-flow-en.png)

1. Open **Settings → Providers → Add provider → Show more → Local ACP command**.
2. Set **Executable** (older T3 Code versions may label this **Command**) to `gemini-task-acp`; if desktop-launched T3 Code cannot find it, run `which gemini-task-acp` and enter the absolute path. Leave **Arguments** empty for a global install (only for the `npx` fallback, add two rows: `-y` and `gemini-task-acp`). **Variables** is optional: add environment variables only as needed—the screenshot's `GEMINI_TASK_ACP_DELETE_ON_CLOSE` = `off` is just an example and can be omitted. Click **Next**.
3. **Label** and **Instance ID** can be anything you like—they do not need to match the screenshot's `Gemini Task ACP` / `acpRegistry_gemini_task_acp` (for example, `Gemini`, or any name you will recognize; the instance ID is generated from the label and can be adjusted). Click **Add instance** to save and enable.

The equivalent `providerInstances` entry in `~/.t3/userdata/settings.json` (using the `setup t3` default instance ID and label) is shown below; quit T3 Code before editing this file by hand to avoid overwriting your change. `environment` is an array, not an object map:

```json
{
  "providerInstances": {
    "gemini": {
      "driver": "acpRegistry",
      "displayName": "Gemini",
      "enabled": true,
      "config": {
        "agentId": "gemini-task-acp",
        "source": "local",
        "commandPath": "gemini-task-acp"
      },
      "environment": [
        { "name": "GEMINI_TASK_ACP_DELETE_ON_CLOSE", "sensitive": false, "value": "off" }
      ]
    }
  }
}
```

If desktop-launched T3 Code cannot find the command, set `commandPath` to the absolute path printed by `which gemini-task-acp` (for example `"/opt/homebrew/bin/gemini-task-acp"`). For the `npx` fallback, set `commandPath` to `"npx"` and add `"commandArgs": ["-y", "gemini-task-acp"]` under `config`.

</details>

### 3. Grant first-run permissions and verify

1. **Accessibility:** macOS attributes Accessibility to the **responsible process**, not to `gemini-task-acp` itself. For a provider launched by T3 Code, that is the T3 launcher (`<baseDir>/runtime/launcher/t3`, normally `~/.t3/runtime/launcher/t3`). In an interactive terminal, `gemini-task-acp setup t3` writes a short-lived one-shot request marker when it will start/restart the provider (or, in file mode, for the next T3 launch). The marker goes into the state directory the T3-launched provider will actually use: `GEMINI_TASK_ACP_STATE_DIR` from the provider's T3 environment, otherwise `<provider HOME>/.config/gemini-task-acp` (the terminal's own `GEMINI_TASK_ACP_STATE_DIR` is not inherited by T3 and is ignored with a warning). The T3-launched `gemini-task-acp` process verifies that the expected launcher is in its ancestor chain, atomically claims the request to a unique per-consumer file (unlinked by the consumer after verification), and synchronously calls macOS's prompt API before the ACP transport starts serving; the prompt API itself is non-blocking, and doing this before `serve()` ensures a short-lived T3 probe cannot drop the request. It never grants Accessibility, never polls, and never modifies TCC. Non-interactive/CI runs write no marker and never prompt or reset.
   - If a prompt appears, enable the **T3** entry in **System Settings → Privacy & Security → Accessibility**—not `gemini-task-acp`, `Gemini`, or your terminal. If setup reports that the prompt was requested but permission is still not granted, it prints guidance and, in an interactive terminal, opens that System Settings pane with `open` (it only opens the pane; it never clicks or changes switches). If `open` fails, use the manual path above.
   - If no prompt appears, a stale or mismatched **T3** / `t3` Accessibility entry may exist (for example from an earlier ad-hoc-signed build or official T3). Quit T3, open **System Settings → Privacy & Security → Accessibility**, remove the old T3/`t3` entry with the minus button (this may affect official T3's existing grant), relaunch T3, and rerun `gemini-task-acp setup t3`; then enable the new T3 entry. If no T3 entry exists, add the launcher path with the plus button or rely on the next T3-launched request.
   - Normal setup **never** resets TCC. If you explicitly need to clear an old record, `gemini-task-acp setup t3 --reset-accessibility <identifier>` asks for a `y/N` confirmation and resets only that identifier, while `--reset-accessibility-all` requires typing `RESET ALL` and removes Accessibility permission for **all** apps. Both are interactive-TTY-only, never run automatically, and do not grant anything; re-enable T3 in System Settings afterward.
   - `gemini-task-acp doctor` runs in your terminal, so its `accessibilityTrusted` field reports the terminal/shell process's Accessibility scope—not T3's provider. Use the `setup t3` Accessibility guidance to judge the T3 launcher's grant.
   - The `setup t3` output includes a read-only launcher signature summary (identifier, team ID or `ad-hoc`, short CDHash; never certificate-authority names). An ad-hoc-signed custom T3 launcher changes code identity on every rebuild/update, which can invalidate the grant. For a stable grant, sign the external custom T3 launcher with a fixed Apple Development identity and a unique stable identifier; see [Local Code Signing](CONTRIBUTING.md#local-code-signing-reducing-keychain-prompts-on-rebuild). This repository's own signing affects Keychain prompts, not Accessibility.
2. **Keychain:** When macOS asks to access the Keychain item `Gemini Keys`, the prompt is titled `Gemini Safe Storage`. Authenticate with your login password or Touch ID and choose **Always Allow**.
3. **Verify:**
   ```sh
   gemini-task-acp doctor
   gemini-task-acp doctor --check-decrypt
   ```
   Confirm `doctor` reports ready (or `doctor --json` shows `"ready": true`) and `--check-decrypt` exits with code `0`. `doctor`'s Accessibility line is scoped to the terminal/shell process; T3's provider uses the T3 launcher's grant.

### 4. Other ACP clients

Zed, Neovim, and JetBrains use the same `gemini-task-acp` command. For Zed, add this to `settings.json`:

```json
{
  "agent_servers": {
    "gemini-task-acp": {
      "command": "gemini-task-acp"
    }
  }
}
```

Non-T3 clients automatically use `GenericClientAdapter`.

<a id="what-it-does"></a>
## What it does

- **Reuses your existing sign-in:** Connects your local `Gemini.app` session to ACP clients without API keys or extra cloud logins.
- **Shares one workspace with other providers:** Run `gemini-task-acp` alongside Codex, Claude, Antigravity, and other providers in T3 Code and switch freely.
- **Keeps conversations interactive:** Streams replies and thoughts and forwards Gemini's native permission cards to your client.
- **Handles models and sessions:** Dynamically discovers switchable models and supports cancellation, session listing, resume, and title updates.
- **Queues concurrent work safely:** Multiple clients or bridge processes can target the same `Gemini.app` without racing its foreground UI.
- **Stays self-contained and diagnosable:** The npm package includes a universal native Swift binary with no `postinstall`, and `doctor` checks your local setup.

<a id="requirements"></a>
## Requirements

- **macOS 14 (Sonoma) or later** on Apple Silicon or Intel.
- **Node.js 18+** for installing via npm.
- Official **`Gemini.app`** installed, signed in, and running on the same Mac; the bridge does not launch it for you.
- macOS **Accessibility (AX)** permission granted to the **responsible process** launching `gemini-task-acp` (for T3 Code, its launcher `~/.t3/runtime/launcher/t3`), not to the binary itself.
- An **unlocked screen and awake display**. An unlocked sleeping display can wake briefly by default; see the [auto-wake setting](#commands-and-common-configuration).

<a id="limitations"></a>
## Limitations

- **Ad-hoc signed releases:** Daily usage and reboots do not re-prompt once you click **Always Allow**; only upgrading to a new release binary (or changing the `npx` cache) requires one Keychain reauthorization.
- **`Gemini.app` UI language:** Built-in AX control matching covers **English** and **Simplified Chinese (`zh-Hans`)** (not Traditional Chinese, Japanese, or other languages). If your macOS uses another UI language, `doctor` warns automatically and you can switch `Gemini.app` alone to English with `defaults write com.google.GeminiMacOS AppleLanguages -array en` (then restart `Gemini.app`).
- **One foreground turn at a time:** Only one active prompt can occupy `Gemini.app`'s foreground window.
- **Not in the official ACP Registry:** Configure T3 Code locally with `gemini-task-acp setup t3` or the manual configuration above.
- **Private storage and UI dependency:** Changes to `Gemini.app`'s local database schema or Accessibility labels may break the bridge.

<a id="privacy-and-safety"></a>
## How it works and privacy

![gemini-task-acp local architecture](https://raw.githubusercontent.com/carleft/gemini-task-acp/main/docs/assets/architecture.svg)

- **Standard ACP over stdio:** Clients communicate with `gemini-task-acp` locally over ACP v1 stdio; no open port or separate server is needed.
- **Accessibility is the control plane only:** AX sends prompts, manages sessions and models, and clicks permission, stop, and optional delete controls.
- **The local database is the only reply source:** Reply text, thoughts, tool calls, and completion state are decrypted read-only from `ChatInfo2.store`, never scraped from the AX window.
- **No network or injection:** The bridge makes no outbound network requests and never injects into or modifies `Gemini.app`.

<details>
<summary>Implementation and security details</summary>

- **Serialization:** Turns serialize within a process on `turnQueue`. Across bridge processes, logical AX critical sections use an advisory `flock` on `<stateDir>/ax-ui.lock`; database observation and permission waits stay lock-free.
- **Read-only SQLite:** The database opens with `mode=ro` and `PRAGMA query_only = ON`, and is never modified.
- **Scoped decryption:** Keychain item `Gemini Keys` (shown in the authorization prompt as `Gemini Safe Storage`) supplies only user-data key `key_id == 2`; credential `key_id == 1` is ignored, and key buffers are cleared with `memset_s`.
- **Metadata-only logging by default:** `last-turn.log`, `turns/`, and `doctor --check-decrypt` record only lengths, timings, counts, and event names. Opt-in `TurnTrace` content logging is off by default and enabled with `GEMINI_TASK_ACP_TRACE_CONTENT=1` or `<LOG_DIR>/trace-content.enabled`.
- **Sleeping display:** If the screen is unlocked but the display is asleep, the default behavior briefly wakes it with `/usr/bin/caffeinate -u -t 2`; disable this with `GEMINI_TASK_ACP_AUTO_WAKE=0`.

</details>

<a id="commands-and-common-configuration"></a>
## Commands and common configuration

| Command | Description |
| --- | --- |
| `gemini-task-acp` | Start the ACP v1 stdio server (default) |
| `gemini-task-acp setup t3 [--instance-id <id>] [--dry-run] [--no-restart] [--no-check] [--reset-accessibility <id>\|--reset-accessibility-all]` | Register or update the T3 Code provider instance (default `gemini`), queue a one-shot Accessibility request for the T3-launched provider when interactive, then run a read-only `doctor --json` readiness summary; updates a running T3 over local RPC and re-probes it, or backs up and atomically writes `settings.json` when T3 is stopped. The reset flags are explicit, TTY-only opt-ins and never run automatically |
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
| `GEMINI_TASK_ACP_AUTO_WAKE` | on | Set `0` / `false` / `no` to disable briefly waking an unlocked sleeping display via `/usr/bin/caffeinate -u -t 2` |
| `GEMINI_TASK_ACP_AX_LOCK_TIMEOUT` | `30` | Seconds to wait for the cross-process AX queue lock `<stateDir>/ax-ui.lock` |
| `GEMINI_TASK_ACP_SCRATCH_DIRS` | empty | Colon-separated dirs where generic adapter skips `[Working Directory: ...]` |
| `GEMINI_TASK_ACP_MODELS` | dynamic | Comma-separated model list overriding dynamic discovery |
| `GEMINI_TASK_ACP_TRACE_CONTENT` | off | `1` / `true` / `on` enables opt-in `TurnTrace` JSONL logs |

See the full environment variable table and adapter detection rules in [`docs/configuration.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/configuration.md).

### Language / Locale

Output defaults to English; set `LANG=zh_CN.UTF-8` or `LC_ALL=zh_CN.UTF-8` for Simplified Chinese. JSON output and logs remain English, while AX matching supports both English and Simplified Chinese (`zh-Hans`) regardless of CLI locale. If `Gemini.app` runs in another UI language (such as Traditional Chinese, Japanese, or German), `gemini-task-acp doctor` warns and suggests switching `Gemini.app` alone to English:

```sh
defaults write com.google.GeminiMacOS AppleLanguages -array en
```

Then restart `Gemini.app`.

<details>
<summary>POSIX locale precedence</summary>

Precedence follows standard POSIX/gettext rules (`LC_ALL` > `LC_MESSAGES` > `LANG`, empty values skipped, `C`/`POSIX` forces English and ignores `LANGUAGE`, otherwise the first `en*`/`zh*` entry in colon-separated `LANGUAGE` wins). See [`docs/configuration.md#language--locale`](https://github.com/carleft/gemini-task-acp/blob/main/docs/configuration.md#language--locale) for details.

</details>

<a id="troubleshooting"></a>
## Troubleshooting

| Symptom | Fix |
| --- | --- |
| **`gemini-task-acp` not found in T3 Code** | Desktop-launched apps may not inherit your shell `PATH`. Put the output of `which gemini-task-acp` into **Executable**. |
| **Repeated Keychain prompts** | Choose **Always Allow**. Upgrading an ad-hoc-signed binary or changing the `npx` cache changes its identity and triggers authorization again. |
| **Accessibility permission error** | Enable the responsible process—for T3 Code, the **T3** launcher entry—in **System Settings → Privacy & Security → Accessibility**, not `gemini-task-acp`, `Gemini`, or your terminal. Re-run `gemini-task-acp setup t3` from an interactive terminal so the T3-launched provider receives the one-shot request; `doctor`'s Accessibility value only reflects the terminal/shell scope. |
| **No Accessibility prompt appears / permission stays denied** | A stale or mismatched T3/`t3` entry may exist. Quit T3, remove the old T3/`t3` entry with the minus button in **System Settings → Privacy & Security → Accessibility** (this may affect official T3), relaunch T3, and rerun `gemini-task-acp setup t3`. Normal setup never resets TCC; `--reset-accessibility <id>` or `--reset-accessibility-all` are explicit TTY-only opt-ins that do not grant permission. |
| **Custom T3 loses Accessibility after rebuild/update** | An ad-hoc-signed launcher changes code identity and invalidates its grant. Sign the external custom T3 launcher with a fixed Apple Development identity and a unique stable identifier; see [Local Code Signing](CONTRIBUTING.md#local-code-signing-reducing-keychain-prompts-on-rebuild). |
| **Screen locked, display asleep, or signed out** | Unlock the Mac, keep the display awake or use the [auto-wake setting](#commands-and-common-configuration), and open and sign in to `Gemini.app`; run `gemini-task-acp doctor --json`. |
| **Reply stuck or empty** | Inspect `~/.config/gemini-task-acp/last-turn.log` (metadata only) and run `gemini-task-acp doctor --check-decrypt`; after a recent `Gemini.app` update, check open issues. |
| **Gatekeeper warning for a downloaded archive** | Prefer `npm i -g gemini-task-acp` over a browser-downloaded unnotarized archive. |

<a id="development-and-license"></a>
## Development and license

- Contributing, local builds, `.tgz` testing, `make test` / Live E2E, and local signing: [`CONTRIBUTING.md`](https://github.com/carleft/gemini-task-acp/blob/main/CONTRIBUTING.md)
- Documentation index: [`docs/README.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/README.md)
- Architecture and design decisions: [`docs/architecture.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/architecture.md) · [`docs/decisions.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/decisions.md)
- Full configuration reference: [`docs/configuration.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/configuration.md)
- Security policy: [`SECURITY.md`](https://github.com/carleft/gemini-task-acp/blob/main/SECURITY.md)
- Changelog: [`CHANGELOG.md`](https://github.com/carleft/gemini-task-acp/blob/main/CHANGELOG.md)
- Support: [`SUPPORT.md`](https://github.com/carleft/gemini-task-acp/blob/main/SUPPORT.md)

`gemini-task-acp` is source-available under the [MIT + NO CLAUDE License (MITNC-1.0)](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE), `Copyright (c) 2026 Carl Zuo`. It grants MIT-style rights to everyone except Anthropic, PBC, its affiliates, and its products/agents (including Claude). It is not an OSI-approved open-source license; read [`LICENSE`](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE) for full terms.
