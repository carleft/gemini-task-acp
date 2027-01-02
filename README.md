<div align="center">

# gemini-task-acp

[English](https://github.com/carleft/gemini-task-acp/blob/main/README.md) | [简体中文](https://github.com/carleft/gemini-task-acp/blob/main/README.zh-CN.md)

**Turn the Gemini Task mode you already use on your Mac into an interactive agent in T3 Code.**

Reuse your existing `Gemini.app` sign-in over ACP v1 stdio—no API key or extra cloud login. Also works with Zed, Neovim, and JetBrains.

[![npm](https://img.shields.io/npm/v/gemini-task-acp?style=flat-square)](https://www.npmjs.com/package/gemini-task-acp)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?style=flat-square)](https://github.com/carleft/gemini-task-acp)
[![ACP v1](https://img.shields.io/badge/ACP-v1-0969da?style=flat-square)](https://agentclientprotocol.com)
[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-orange?style=flat-square)](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE)

[Quick Start](#quick-start) · [Why Gemini Task?](#why-gemini-task) · [Requirements](#requirements) · [Privacy](#privacy-and-safety) · [Commands](#commands-and-common-configuration) · [Troubleshooting](#troubleshooting)

</div>

> **Unofficial project:** Independent of Google and Gemini; it only drives your own installed, signed-in `Gemini.app` on this Mac.

<a id="quick-start"></a>
## Quick Start

With T3 Code installed and the official `Gemini.app` signed in, running, and showing Task mode, run in an interactive terminal:

Install or update:

```sh
npm i -g gemini-task-acp@latest
```

Run first-time setup (and re-run after updating so T3 loads the new binary):

```sh
gemini-task-acp setup
```

1. Approve the macOS prompts for **T3 Accessibility** and **Gemini Safe Storage** (Keychain). Choose **Always Allow** for Keychain; `setup` never grants permissions for you.
2. Start or restart T3 Code if it was closed, pick the **Gemini** provider, and send a prompt.
3. If `setup` reports a problem, run `gemini-task-acp doctor`.

> Need manual setup, [reusing the Gemini icon in T3 Code](https://github.com/carleft/gemini-task-acp/blob/main/docs/setup.md#keep-gemini-icon), permission details, or Zed/Neovim/JetBrains? See [`docs/setup.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/setup.md).

[![Watch the 25-second Gemini.app Task mode demo in T3 Code](https://raw.githubusercontent.com/carleft/gemini-task-acp/main/docs/assets/demo-cover.png)](https://github.com/user-attachments/assets/f663b16b-2167-417e-bba8-c3596060d895)

[Watch the 25-second demo](https://github.com/user-attachments/assets/f663b16b-2167-417e-bba8-c3596060d895) · Data analysis and image generation (recorded on v0.3.1; wait times shortened).

<a id="why-gemini-task"></a>
## Why Gemini Task?

| If you want… | Use… |
| --- | --- |
| Google's official CLI agent over ACP | [Gemini CLI](https://github.com/google-gemini/gemini-cli/blob/main/docs/cli/acp-mode.md) (`gemini --acp`) |
| Google's official Antigravity coding agent in T3 Code | T3 Code's built-in Antigravity provider |
| Delegate to macOS Gemini from another agent via MCP/CLI | [GeminiDock](https://github.com/hejingzhouai/geminidock) or [gemini-task-bridge](https://github.com/xsj0413abc-ui/gemini-task-bridge) |
| **Interact with your signed-in `Gemini.app` Task mode as an ACP agent** | **gemini-task-acp** (local ACP command; not in the official ACP Registry) |

This is a local integration, not an API proxy: `Gemini.app` still manages its own account, tools, network requests, and limits.

<a id="requirements"></a>
## Requirements and limitations

- **macOS 14+** (Apple Silicon or Intel) with **Node.js 18+**. The npm package bundles a universal native Swift binary with no `postinstall`.
- **Official `Gemini.app`** installed, signed in, and running on this Mac (the bridge does not launch it), with an **unlocked screen** (sleeping unlocked displays wake briefly by default; disable with `auto-wake`).
- **Accessibility permission** granted to the **responsible process** (for T3 Code, `~/.t3/runtime/launcher/t3`), not the `gemini-task-acp` binary.
- **`Gemini.app` UI language:** AX matching covers **English** and **Simplified Chinese (`zh-Hans`)**. For another UI language, switch `Gemini.app` alone to English (`defaults write com.google.GeminiMacOS AppleLanguages -array en`), then restart it.
- **Ad-hoc signed releases:** Updating to a new release (or changing the `npx` cache) requires one Keychain reauthorization; daily use and reboots do not re-prompt after choosing **Always Allow**.
- **One foreground turn at a time:** Concurrent processes queue safely, but only one active prompt occupies `Gemini.app`'s foreground window. Changes to `Gemini.app`'s private DB or AX labels may break the bridge.
- **Image attachments and generated images:** Input images are verified against the target composer and clipboard ownership before sending; macOS `NSPasteboard` has no cross-app atomic lock, so an external clipboard change can abort a send. Live original-image copying (`Copy image`) is currently disabled before copy because `ChatInfo2.store` provides no independent digest or ownership proof tying clipboard bytes to the requested image; only verified inline DB images and safe `https://` links are delivered (links may require a signed-in client, and missing outputs are reported explicitly). Historical v0.3.1 demo footage predates this restriction; these P0.7 input/export checks are unverified on a live host.

<a id="privacy-and-safety"></a>
## How it works and privacy

![gemini-task-acp local architecture](https://raw.githubusercontent.com/carleft/gemini-task-acp/main/docs/assets/architecture.svg)

- **Standard ACP over stdio:** No open port or background server; multiple clients queue safely via cross-process locking.
- **AX is control plane only:** Sends prompts, switches sessions/models, and clicks permission, stop, or optional delete controls.
- **Read-only local DB is the only reply source:** Body text, thoughts, tool calls, and completion state are decrypted read-only from `ChatInfo2.store` (`mode=ro`, `PRAGMA query_only = ON`)—never scraped from AX.
- **No network, no injection, metadata-only logs:** The bridge makes no outbound requests, never modifies `Gemini.app`, reads only Keychain user-data key `key_id == 2` (ignoring credential `key_id == 1`), and keeps logs metadata-only by default (opt-in `TurnTrace` is off). See [`docs/architecture.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/architecture.md) for security and locking details.

<a id="commands-and-common-configuration"></a>
## Commands

| Command | Description |
| --- | --- |
| `gemini-task-acp` | Start the ACP v1 stdio server (default) |
| `gemini-task-acp setup [--dry-run]` | Register/refresh T3 Code provider `gemini`, authorize Keychain, queue the T3 Accessibility prompt when interactive, and run a read-only `doctor --json` summary |
| `gemini-task-acp uninstall [--dry-run]` | Remove the T3 Code provider instance only (to uninstall the CLI: `npm uninstall -g gemini-task-acp`) |
| `gemini-task-acp config [<key> [<value>] \| --unset <key>]` | View or update `delete-on-close` (`off` \| `delegated` \| `all`, default `off`) and `auto-wake` (`true` \| `false`, default `true`) in `~/.config/gemini-task-acp/config.json` |
| `gemini-task-acp doctor [--json]` | Strictly read-only readiness check (never prompts or writes) |
| `gemini-task-acp help` / `--version` | Print usage or version (`<command> --help` for subcommand help) |

For environment overrides (`GEMINI_TASK_ACP_DELETE_ON_CLOSE`, `GEMINI_TASK_ACP_AUTO_WAKE`), `T3CODE_HOME`/`T3_PORT`, and POSIX locale settings (default English, `LANG=zh_CN.UTF-8` for Simplified Chinese), see [`docs/configuration.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/configuration.md). Runtime settings resolve **environment variables → `~/.config/gemini-task-acp/config.json` → built-in defaults**. Some adapters derive local session titles from prompts and may land verified generated images or artifacts under `<stateDir>/media/` and `<stateDir>/artifacts/` (inline input images use temporary `<stateDir>/tmp-input/`; paths are configurable).

<a id="troubleshooting"></a>
## Troubleshooting

| Symptom | Fix |
| --- | --- |
| **`gemini-task-acp` not found in T3 Code** | Desktop apps may not inherit shell `PATH`. Set **Executable** to the output of `which gemini-task-acp`. |
| **Repeated Keychain prompts** | Choose **Always Allow**. Upgrading an ad-hoc-signed binary or changing the `npx` cache triggers one reauthorization. |
| **Accessibility permission error** | Enable the **T3** launcher entry—not `gemini-task-acp`, `Gemini`, or your terminal—in **System Settings → Privacy & Security → Accessibility**, then re-run `gemini-task-acp setup` interactively. |
| **No Accessibility prompt / still denied** | Quit T3, remove any stale T3/`t3` entry in Accessibility settings (this may affect official T3), relaunch T3, and re-run `gemini-task-acp setup`. |

More fixes (stuck replies, `last-turn.log`, `bugreport`, custom T3 signing, display wake, Gatekeeper): [`docs/setup.md#more-troubleshooting`](https://github.com/carleft/gemini-task-acp/blob/main/docs/setup.md#more-troubleshooting).

## Documentation, feedback, and license

- Setup, permissions, Gemini icon reuse, other ACP clients: [`docs/setup.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/setup.md)
- Configuration and locale: [`docs/configuration.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/configuration.md)
- Architecture and design decisions: [`docs/architecture.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/architecture.md) · [`docs/decisions.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/decisions.md)
- Contributing, local builds, CI, and signing: [`CONTRIBUTING.md`](https://github.com/carleft/gemini-task-acp/blob/main/CONTRIBUTING.md) · [`docs/ci.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/ci.md)
- Project docs: [`docs/README.md`](https://github.com/carleft/gemini-task-acp/blob/main/docs/README.md) · [`CHANGELOG.md`](https://github.com/carleft/gemini-task-acp/blob/main/CHANGELOG.md) · [`SECURITY.md`](https://github.com/carleft/gemini-task-acp/blob/main/SECURITY.md) · [`SUPPORT.md`](https://github.com/carleft/gemini-task-acp/blob/main/SUPPORT.md)

Hit a snag? [Open an issue](https://github.com/carleft/gemini-task-acp/issues) with your client version, macOS version, and a redacted `doctor` result (never share chat contents or Keychain data). `gemini-task-acp bugreport` bundles metadata and local paths for maintainers—review it before sharing outside your machine. If it helps, a GitHub star helps others find it.

Source-available under [MITNC-1.0](https://github.com/carleft/gemini-task-acp/blob/main/LICENSE) (`Copyright (c) 2026 Carl Zuo`)—MIT-style rights for everyone except Anthropic, PBC, its affiliates, and its products/agents (including Claude); not an OSI-approved open-source license.
