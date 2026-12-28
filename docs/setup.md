# Detailed setup and troubleshooting

[English](setup.md) | [简体中文](setup.zh-CN.md) | [Back to README](../README.md)

The [Quick Start](../README.md#quick-start) is sufficient for ordinary T3 Code users. This document is a reference for manual configuration, upgrades, first-run permission diagnosis, and connecting other ACP clients.

## 1. Install

```sh
npm i -g gemini-task-acp@latest
```

A global install is recommended (the same command also upgrades to the latest release); use `npx` only as a fallback (details below).

<details>
<summary><code>npx</code> fallback and Keychain authorization</summary>

Use `npx -y gemini-task-acp` only when T3 Code cannot find a global install and an absolute path is not practical. `npx` may resolve or cache a different package build; because releases are ad-hoc signed, a changed binary hash requires macOS Keychain authorization again. The Keychain item is named `Gemini Keys`, while the macOS prompt is titled `Gemini Safe Storage`; choose **Always Allow** for a stable global install.

</details>

## 2. Connect T3 Code

```sh
gemini-task-acp setup
```

<details>
<summary>What setup changes and how to upgrade</summary>

(`gemini-task-acp setup t3` is still accepted as a silent alias.) This registers a local ACP instance with ID `gemini` and display name `Gemini` (`--dry-run` previews without writing). It resolves the absolute path of `gemini-task-acp` automatically and preserves existing `environment` / `commandArgs` / `displayName` on re-run; set `T3CODE_HOME` (default `~/.t3`) or `T3_PORT` (default `3773`) if your T3 installation uses a custom data directory or port. When T3 Code is running (with Node 22+ and the `t3` CLI), it updates via T3's local RPC and restarts/re-probes the provider automatically so the new version takes effect; when T3 Code is stopped, it backs up and atomically writes `~/.t3/userdata/settings.json` (start or restart T3 afterward). Afterward, it runs a strictly read-only `doctor --json` readiness check (checking Keychain without prompting) and prints concise next-step fixes. In an interactive terminal, if the store is readable and Keychain is not yet authorized, `setup` also runs explicit Keychain authorization (120s timeout).

For upgrades from v0.3.1, existing `setup t3` scripts can still pass legacy options such as `--instance-id`, `--command-path`, `--no-restart` and `--no-check` during the transition. Use `setup` for new integrations. If authorization succeeds, setup distinguishes verified decryption, missing reply history and a failed decrypt check. A read-only `doctor` check reports Keychain access without verifying reply decryption.

To remove a custom instance created this way, use `gemini-task-acp uninstall t3 --instance-id <id> --dry-run` and review the target before omitting `--dry-run`. For a renamed executable, also supply the exact original `--command-path <path>`.

When run from an interactive terminal and setup will start or restart the provider, `setup` also writes a one-shot Accessibility request for the T3 launcher; the T3-launched provider consumes it and asks macOS for the Accessibility prompt under T3's own responsible process. See [Grant first-run permissions and verify](#3-grant-first-run-permissions-and-verify).

ACP v1 has no push "update available" notification, so after upgrading with `npm i -g gemini-task-acp@latest`, re-run `gemini-task-acp setup` (or toggle/restart the provider in T3) so T3 loads the new binary and reads its updated version.

</details>

<details>
<summary>Or configure manually in the UI</summary>

Add `gemini-task-acp` once as a local ACP command; the form values should look like this:

![T3 Code 0.1.17 Local ACP command setup in three steps](https://raw.githubusercontent.com/carleft/gemini-task-acp/main/docs/assets/t3-setup-flow-en.png)

1. Open **Settings → Providers → Add provider → Show more → Local ACP command**.
2. Set **Executable** (older T3 Code versions may label this **Command**) to `gemini-task-acp`; if desktop-launched T3 Code cannot find it, run `which gemini-task-acp` and enter the absolute path. Leave **Arguments** empty for a global install (only for the `npx` fallback, add two rows: `-y` and `gemini-task-acp`). **Variables** is optional: add environment variables only as needed—the screenshot's `GEMINI_TASK_ACP_DELETE_ON_CLOSE` = `off` is just an example and can be omitted. Click **Next**.
3. **Label** and **Instance ID** can be anything you like—they do not need to match the screenshot's `Gemini Task ACP` / `acpRegistry_gemini_task_acp` (for example, `Gemini`, or any name you will recognize; the instance ID is generated from the label and can be adjusted). Click **Add instance** to save and enable.

The equivalent `providerInstances` entry in `~/.t3/userdata/settings.json` (using the `setup` default instance ID and label) is shown below; quit T3 Code before editing this file by hand to avoid overwriting your change. `environment` is an array, not an object map:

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

<a id="keep-gemini-icon"></a>
### Keep the Gemini name and icon (optional)

To reuse T3 Code’s **Gemini CLI** registry entry, set its executable to the absolute path from `which gemini-task-acp`. If T3 Code appends `--acp`, leave extra arguments empty. Only `--acp` is supported as a Gemini CLI launch flag. It starts the same ACP stdio server as the no-argument command. The default `setup` and **Local ACP command** need no changes.

## 3. Grant first-run permissions and verify

The first setup may request Accessibility for the T3 launcher and Keychain access to read locally encrypted Gemini replies. Verify with `gemini-task-acp doctor` after granting permissions. The details below explain why the permissions are needed and how to recover if macOS does not prompt.

<details>
<summary>Permission diagnostics and troubleshooting</summary>

1. **Accessibility:** macOS attributes Accessibility to the **responsible process**, not to `gemini-task-acp` itself. For a provider launched by T3 Code, that is the T3 launcher (`<baseDir>/runtime/launcher/t3`, normally `~/.t3/runtime/launcher/t3`). In an interactive terminal, `gemini-task-acp setup` writes a short-lived one-shot request marker when it will start/restart the provider (or, in file mode, for the next T3 launch). The marker goes into the state directory the T3-launched provider will actually use: `GEMINI_TASK_ACP_STATE_DIR` from the provider's T3 environment, otherwise `<provider HOME>/.config/gemini-task-acp` (the terminal's own `GEMINI_TASK_ACP_STATE_DIR` is not inherited by T3 and is ignored with a warning). The T3-launched `gemini-task-acp` process verifies that the expected launcher is in its ancestor chain, atomically claims the request to a unique per-consumer file (unlinked by the consumer after verification), and synchronously calls macOS's prompt API before the ACP transport starts serving; the prompt API itself is non-blocking, and doing this before `serve()` ensures a short-lived T3 probe cannot drop the request. It never grants Accessibility, never polls, and never modifies TCC. Non-interactive/CI runs write no marker and never prompt.
   - If a prompt appears, enable the **T3** entry in **System Settings → Privacy & Security → Accessibility**—not `gemini-task-acp`, `Gemini`, or your terminal. If setup reports that the prompt was requested but permission is still not granted, it prints guidance and, in an interactive terminal, opens that System Settings pane with `open` (it only opens the pane; it never clicks or changes switches). If `open` fails, use the manual path above.
   - If no prompt appears, a stale or mismatched **T3** / `t3` Accessibility entry may exist (for example from an earlier ad-hoc-signed build or official T3). Quit T3, open **System Settings → Privacy & Security → Accessibility**, remove the old T3/`t3` entry with the minus button (this may affect official T3's existing grant), relaunch T3, and rerun `gemini-task-acp setup`; then enable the new T3 entry. If no T3 entry exists, add the launcher path with the plus button or rely on the next T3-launched request.
   - `setup` **never** resets TCC. Remove stale entries manually in System Settings as described above.
   - `gemini-task-acp doctor` runs in your terminal, so its `accessibilityTrusted` field reports the terminal/shell process's Accessibility scope—not T3's provider. Use the `setup` Accessibility guidance to judge the T3 launcher's grant.
   - The `setup` output includes a read-only launcher signature summary (identifier, team ID or `ad-hoc`, short CDHash; never certificate-authority names). An ad-hoc-signed custom T3 launcher changes code identity on every rebuild/update, which can invalidate the grant. For a stable grant, sign the external custom T3 launcher with a fixed Apple Development identity and a unique stable identifier; see [Local Code Signing](../CONTRIBUTING.md#local-code-signing-reducing-keychain-prompts-on-rebuild). This repository's own signing affects Keychain prompts, not Accessibility.
2. **Keychain:** In an interactive terminal, `gemini-task-acp setup` requests Keychain access for `Gemini Keys` (the macOS prompt is titled `Gemini Safe Storage`). Authenticate with your login password or Touch ID and choose **Always Allow**. If authorization is denied, fails, or times out, re-run `gemini-task-acp setup` from an interactive terminal.
3. **Verify:**
   ```sh
   gemini-task-acp doctor
   ```
   Confirm `doctor` reports ready (or `doctor --json` shows `"ready": true`). `doctor` is strictly read-only: it never writes settings, prompts Keychain, or requests Accessibility. Its Accessibility line is scoped to the terminal/shell process; T3's provider uses the T3 launcher's grant.

</details>

## 4. Other ACP clients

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

<a id="more-troubleshooting"></a>
## 5. Additional troubleshooting

- **Reply stuck or empty:** Inspect `~/.config/gemini-task-acp/last-turn.log` (metadata only), run `gemini-task-acp doctor`, and if Keychain is not authorized re-run `gemini-task-acp setup` from an interactive terminal. For issue attachments, maintainers can collect a redacted bundle via `gemini-task-acp bugreport`.
- **Custom T3 loses Accessibility after rebuild/update:** An ad-hoc-signed launcher changes code identity and invalidates its grant. Sign the external custom T3 launcher with a fixed Apple Development identity and a unique stable identifier; see [Local Code Signing](../CONTRIBUTING.md#local-code-signing-reducing-keychain-prompts-on-rebuild).
- **Screen locked, display asleep, or signed out:** Unlock the Mac, keep the display awake or check `auto-wake` in [`configuration.md`](configuration.md), and open and sign in to `Gemini.app`; run `gemini-task-acp doctor --json`.
- **Unsupported `Gemini.app` UI language:** Built-in AX matching covers English and Simplified Chinese (`zh-Hans`). For another UI language, switch `Gemini.app` alone to English with `defaults write com.google.GeminiMacOS AppleLanguages -array en`, then restart `Gemini.app`.
- **Gatekeeper warning for a downloaded archive:** Prefer `npm i -g gemini-task-acp@latest` over a browser-downloaded unnotarized archive.
