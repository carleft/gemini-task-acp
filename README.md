<div align="center">

# gemini-task-acp

[English](https://github.com/carleft/gemini-task-acp/blob/main/README.md) | [简体中文](https://github.com/carleft/gemini-task-acp/blob/main/README.zh-CN.md)

**Turn the Gemini Task mode you already use on your Mac into an interactive agent in T3 Code.**

Use your existing `Gemini.app` sign-in. No API key, extra API service, or separate cloud login.

Also works with ACP clients such as Zed, Neovim, and JetBrains.

[![npm](https://img.shields.io/npm/v/gemini-task-acp?style=flat-square)](https://www.npmjs.com/package/gemini-task-acp)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?style=flat-square)](https://github.com/carleft/gemini-task-acp)
[![ACP v1](https://img.shields.io/badge/ACP-v1-0969da?style=flat-square)](https://agentclientprotocol.com)
[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-orange?style=flat-square)](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE)

[Quick Start](#quick-start) · [Why Gemini Task?](#why-gemini-task) · [What it does](#what-it-does) · [Requirements](#requirements) · [How it works & privacy](#privacy-and-safety) · [Configuration](#commands-and-common-configuration) · [Troubleshooting](#troubleshooting)

</div>

> **Unofficial project:** Independent of Google and Gemini; it only drives your own installed, signed-in `Gemini.app` on this Mac.

<a id="quick-start"></a>
## Quick Start

Already have T3 Code and the official `Gemini.app` installed, signed in, running, and showing Task mode on your Mac? Start from an interactive terminal:

```sh
npm i -g gemini-task-acp
gemini-task-acp setup
```

1. Complete the macOS prompts for **T3 Accessibility** and **Gemini Safe Storage (Keychain)**. The bridge needs these to control the app and read encrypted replies locally; setup never grants permissions for you.
2. Start or restart T3 Code if it was closed, select the **Gemini** provider, and send a prompt to your own test workspace.
3. If setup reports a problem, run `gemini-task-acp doctor` and follow the guidance below.

**Before installing:** the bridge runs on macOS 14+ with Node.js 18+; Gemini.app itself must support your Mac and account, and your screen must stay unlocked. See [requirements and limitations](#requirements).

[![Watch the 25-second Gemini.app Task mode demo in T3 Code](docs/assets/demo-cover.png)](https://github.com/user-attachments/assets/f663b16b-2167-417e-bba8-c3596060d895)

[Watch the 25-second demo](https://github.com/user-attachments/assets/f663b16b-2167-417e-bba8-c3596060d895) · Data analysis and image generation (recorded on v0.3.1; wait times shortened).

<a id="why-gemini-task"></a>
## Why Gemini Task?

You might already use several coding agents and want Gemini's desktop Task experience in the same client. This project exposes Task mode as a local ACP provider rather than a second chat window or a background-only tool call. In T3 Code you can start a Gemini thread, stream replies, choose supported models, resume sessions, and review Gemini's native permission cards.

| If you want… | Use… |
| --- | --- |
| Google's official command-line agent in an ACP client | [Gemini CLI](https://github.com/google-gemini/gemini-cli/blob/main/docs/cli/acp-mode.md) (`gemini --acp`) |
| Google's official Antigravity coding agent in T3 Code | T3 Code's built-in Antigravity provider |
| Delegate work to the macOS Gemini app from another agent through MCP/CLI | [GeminiDock](https://github.com/hejingzhouai/geminidock) or [gemini-task-bridge](https://github.com/xsj0413abc-ui/gemini-task-bridge) |
| **Interact directly with your signed-in Gemini.app Task mode as an ACP agent** | **gemini-task-acp** (local ACP command; not currently in the official ACP Registry) |

This is a local integration, not an API proxy. Gemini.app still handles its own account, tools, network requests, and usage limits.

<a id="setup-reference"></a>
<a id="1-install"></a>
<a id="2-connect-t3-code"></a>
<a id="3-grant-first-run-permissions-and-verify"></a>
<a id="4-other-acp-clients"></a>

**Manual setup, permissions, or another ACP client?** [Open the advanced setup guide](https://github.com/carleft/gemini-task-acp/blob/main/docs/setup.md) for troubleshooting and the Zed, Neovim, and JetBrains configuration.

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
- **Not in the official ACP Registry:** Configure T3 Code locally with `gemini-task-acp setup` or the manual configuration above.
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
- **Metadata-only logging by default:** `last-turn.log`, `turns/`, and `doctor` record only lengths, timings, counts, and event names. Opt-in `TurnTrace` content logging is off by default and enabled with `GEMINI_TASK_ACP_TRACE_CONTENT=1` or `<LOG_DIR>/trace-content.enabled`.
- **Sleeping display:** If the screen is unlocked but the display is asleep, the default behavior briefly wakes it with `/usr/bin/caffeinate -u -t 2`; disable this with `GEMINI_TASK_ACP_AUTO_WAKE=0`.

</details>

<a id="commands-and-common-configuration"></a>
## Commands and common configuration

| Command | Description |
| --- | --- |
| `gemini-task-acp` | Start the ACP v1 stdio server (default) |
| `gemini-task-acp setup [--dry-run]` | Configure T3 Code provider instance `gemini`, run interactive Keychain authorization, queue a one-shot Accessibility request for the T3-launched provider when interactive, and run a read-only `doctor --json` summary. Updates a running T3 over local RPC and re-probes it, or backs up and atomically writes `settings.json` when T3 is stopped. (`setup t3` is accepted as a silent alias.) |
| `gemini-task-acp uninstall [--dry-run]` | Remove the T3 Code provider instance only (does not uninstall the npm package, Keychain, Accessibility, config, sessions, or logs; to uninstall the CLI, run `npm uninstall -g gemini-task-acp`). (`uninstall t3` is accepted as a silent alias.) |
| `gemini-task-acp config` / `config <key>` / `config <key> <value>` / `config --unset <key>` | View or edit persistent settings in `~/.config/gemini-task-acp/config.json` (permissions `0600`) |
| `gemini-task-acp doctor [--json]` | Strictly read-only checks for Accessibility (shell + last ACP-host snapshot), non-interactive Keychain state, `Gemini.app`, sign-in, screen lock, display, DB readability, and cleanup stats. Never prompts or writes |
| `gemini-task-acp help` | Print top-level usage (use `<command> --help` for subcommand help) |
| `gemini-task-acp --version` / `--help` | Print version (`-v`/`-V`) or usage (`-h`) |

### Persistent configuration

```sh
gemini-task-acp config
gemini-task-acp config delete-on-close
gemini-task-acp config delete-on-close delegated
gemini-task-acp config --unset delete-on-close
```

Settings are stored in `~/.config/gemini-task-acp/config.json` (`0600`). Precedence is **environment variable > config file > built-in default**. The 2 public keys are `delete-on-close` (`off` | `delegated` | `all`, default `off`) and `auto-wake` (`true` | `false`, default `true`).

Public environment overrides (empty strings are treated as unset):

| Variable | Default | Description |
| --- | --- | --- |
| `GEMINI_TASK_ACP_DELETE_ON_CLOSE` | `off` | Overrides `delete-on-close` (`off`, `delegated`, `all`) |
| `GEMINI_TASK_ACP_AUTO_WAKE` | on | Overrides `auto-wake` (`0` / `false` / `no` disables briefly waking an unlocked sleeping display) |

`setup` and `uninstall` also respect T3's `T3CODE_HOME` (default `~/.t3`) and `T3_PORT` (default `3773`) environment variables. See [`docs/configuration.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/configuration.md) for details.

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
| **Accessibility permission error** | Enable the responsible process—for T3 Code, the **T3** launcher entry—in **System Settings → Privacy & Security → Accessibility**, not `gemini-task-acp`, `Gemini`, or your terminal. Re-run `gemini-task-acp setup` from an interactive terminal so the T3-launched provider receives the one-shot request; `doctor`'s Accessibility value only reflects the terminal/shell scope. |
| **No Accessibility prompt appears / permission stays denied** | A stale or mismatched T3/`t3` entry may exist. Quit T3, remove the old T3/`t3` entry with the minus button in **System Settings → Privacy & Security → Accessibility** (this may affect official T3), relaunch T3, and rerun `gemini-task-acp setup`. `setup` never resets TCC automatically. |
| **Custom T3 loses Accessibility after rebuild/update** | An ad-hoc-signed launcher changes code identity and invalidates its grant. Sign the external custom T3 launcher with a fixed Apple Development identity and a unique stable identifier; see [Local Code Signing](CONTRIBUTING.md#local-code-signing-reducing-keychain-prompts-on-rebuild). |
| **Screen locked, display asleep, or signed out** | Unlock the Mac, keep the display awake or use the [auto-wake setting](#commands-and-common-configuration), and open and sign in to `Gemini.app`; run `gemini-task-acp doctor --json`. |
| **Reply stuck or empty** | Inspect `~/.config/gemini-task-acp/last-turn.log` (metadata only), run `gemini-task-acp doctor`, and if Keychain is not authorized re-run `gemini-task-acp setup` from an interactive terminal. For issue attachments, maintainers can collect a redacted bundle via `gemini-task-acp bugreport`. |
| **Gatekeeper warning for a downloaded archive** | Prefer `npm i -g gemini-task-acp` over a browser-downloaded unnotarized archive. |

## Daily CI

Run `bash scripts/ci.sh` on macOS to check the committed HEAD in an isolated directory. Trusted owner pushes to open PRs and the default branch run on [local-ci](https://github.com/carleft/local-ci) and report **local-ci / test** to GitHub. GitHub Actions handles releases. See [CI operations and troubleshooting](https://github.com/carleft/gemini-task-acp/blob/main/docs/ci.md).

## Feedback

Tried it with an ACP client? [Open an issue](https://github.com/carleft/gemini-task-acp/issues) with your client version, macOS version, and a redacted `doctor` result if anything blocks your first run. Do not share chat contents, secrets, or Keychain data. If you find it useful, a GitHub star helps other developers discover it.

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
