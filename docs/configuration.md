# Configuration

`gemini-task-acp` works out of the box with sensible defaults. You can persist the 2 public settings via `gemini-task-acp config` or override them with environment variables (empty strings are treated as unset).

For a quick overview, see the [Commands and common configuration](../README.md#commands-and-common-configuration) section in `README.md`.

## Persistent Config (`config.json`)

Settings are stored atomically in `<stateDir>/config.json` (default `~/.config/gemini-task-acp/config.json`, permissions `0600`).

**Precedence:** environment variable > `config.json` > built-in default.

```sh
gemini-task-acp config                        # print both keys with effective value and source
gemini-task-acp config <key>                  # print effective value
gemini-task-acp config <key> <value>          # set value in config.json
gemini-task-acp config --unset <key>          # remove key from config.json
```

| Key | Allowed values | Default | Env override | Description |
| --- | --- | --- | --- | --- |
| `delete-on-close` | `off` \| `delegated` \| `all` | `off` | `GEMINI_TASK_ACP_DELETE_ON_CLOSE` | `session/close` auto-delete policy. `off` releases and marks non-empty delegated chats for later cleanup without stealing focus; `delegated` / `all` opt in to AX deletion. Unknown values warn and fall back to `off`. |
| `auto-wake` | `true` \| `false` | `true` | `GEMINI_TASK_ACP_AUTO_WAKE` | Briefly wakes an unlocked sleeping display via `/usr/bin/caffeinate -u -t 2` before AX operations. Set `false` (or env `0` / `false` / `no`) to disable. A locked screen is never unlocked. |

## Public Environment Variables

Only these two `GEMINI_TASK_ACP_*` variables are part of the public configuration surface:

| Variable | Default | Description |
| --- | --- | --- |
| `GEMINI_TASK_ACP_DELETE_ON_CLOSE` | `off` | Overrides `delete-on-close` (`off` \| `delegated` \| `all`). |
| `GEMINI_TASK_ACP_AUTO_WAKE` | on | Overrides `auto-wake` (`0` / `false` / `no` disables briefly waking an unlocked sleeping display). |

Internal runtime, adapter, state/log/trace, timing, debugging, build, and test environment variables (including `GEMINI_TASK_ACP_T3_PROMPT_MODE`, `GEMINI_TASK_ACP_MODELS`, `GEMINI_TASK_ACP_TRACE_CONTENT`, `GEMINI_TASK_ACP_CLIENT_ADAPTER`, `GEMINI_TASK_ACP_SCRATCH_DIRS`, `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION`, and `GEMINI_TASK_ACP_STATE_DIR`) are listed in [`CONTRIBUTING.md`](../CONTRIBUTING.md#internal-and-buildtest-environment-variables).

## Accessibility One-Shot Request Flow

`setup` (also accepted via the silent alias `setup t3`) does **not** use an environment variable to trigger Accessibility prompts. Instead, when run from an interactive terminal, it writes a short-lived one-shot request file (`accessibility-prompt-request.json`) into the T3 provider's state directory. The T3-launched `gemini-task-acp` process validates its ancestor chain, atomically claims and removes the marker, and requests macOS Accessibility under the T3 launcher's responsible process before serving ACP.

`gemini-task-acp doctor` is strictly read-only: it never writes settings, prompts Keychain, or requests Accessibility. It reports both the current shell's Accessibility trust state and the last recorded ACP-host snapshot (`hostAccessibility`).

## T3 Client Variables

T3 setups and clients use these external ecosystem variables:

| Variable | Description |
| --- | --- |
| `T3CODE_HOME` | T3 data root used by `setup` / `uninstall` and scratch detection (`scratch/`). Defaults to `~/.t3`. |
| `T3_PORT` | Local T3 server port checked by `setup` / `uninstall` when selecting RPC vs file mode. Defaults to `3773`. |
| `T3CODE_THREAD_ID` | Current thread id. Unnamed clients can use it to select the T3 adapter; `threadId` in `params` / `_meta` / `mcpServers` is also used for detection. |

## Client Adapter Detection

- Clients whose name or title matches `t3 code` / `t3code` / `t3-code` / `t3_code`, or is exactly `t3`, automatically use `T3CodeClientAdapter` (`chat3` and `git3` do not match). Unnamed clients carrying `T3CODE_THREAD_ID` or `T3CODE_HOME` also select the T3 adapter.
- Non-T3 clients that report their own name (such as Zed, Neovim, or JetBrains) stay on `GenericClientAdapter`, even if they inherit `T3CODE_HOME` or `T3CODE_THREAD_ID`.
- On top of generic behavior, the T3 adapter treats `<T3CODE_HOME>/scratch` as folderless (skipping `[Working Directory: ...]`), derives local session titles from `<user_request>`, and trims the top-level T3 prompt envelope (internal override: `GEMINI_TASK_ACP_T3_PROMPT_MODE`, see [`CONTRIBUTING.md`](../CONTRIBUTING.md#internal-and-buildtest-environment-variables)).

## Language / Locale

Output defaults to **English**. Simplified Chinese is selected only through standard POSIX/gettext locale environment variables—there is **no** custom locale environment variable.

### Resolution rules

Implemented in `Sources/GeminiTaskACPKit/Support/L10n.swift`:

1. Effective base locale: the first non-empty value in `LC_ALL` > `LC_MESSAGES` > `LANG` (set-but-empty and whitespace-only values are skipped).
2. If the effective base locale normalizes to `C` or `POSIX` (including `C.UTF-8` or other `C.*` forms), or if `LC_ALL`, `LC_MESSAGES`, and `LANG` are all unset or empty (making the effective base locale POSIX `C`), output is forced to **English** and `LANGUAGE` is ignored.
3. Otherwise, if `LANGUAGE` is non-empty, its colon-separated list takes precedence: unsupported entries are skipped and the first `en*` or `zh*` entry wins; if none match, output falls back to **English**.
4. Without `LANGUAGE`, a base locale matching `zh` or `zh-*` (after stripping `@modifier` and `.encoding`, and normalizing `_` to `-`) selects **Simplified Chinese**; everything else falls back to **English**.
5. macOS `AppleLanguages` is **not** read.

Examples:

```sh
# Default English
gemini-task-acp doctor

# Simplified Chinese via standard POSIX locale
LANG=zh_CN.UTF-8 gemini-task-acp doctor
LC_ALL=zh_CN.UTF-8 gemini-task-acp

# Force English even if LANGUAGE is set
LC_ALL=C.UTF-8 LANGUAGE=zh_CN gemini-task-acp doctor
```

### What is localized vs. invariant English

- **Localized** (follows resolved locale): human-readable CLI output (`doctor`, `config`, `help`, `--help`), ACP client-visible messages, `BaseTurnPresenter` reply chrome labels, and user-visible errors (including error text surfaced in the T3 sidebar).
- **Invariant English** (never localized): JSON / `--json` keys and values, JSON-RPC `code` and `data`, metadata keys, exit codes, `StderrLog` / `TurnLog` diagnostics, and `doctor` status badges (`PASS` / `WARN` / `FAIL` / `INFO` / `SKIP`).

### Locale-independent AX matching

Accessibility (AX) matching does **not** follow `L10n.current`. Because `Gemini.app`'s own UI language determines the strings exposed in the accessibility tree, `GeminiUICatalog` matches both **English and Simplified Chinese unconditionally**—preferring stable `AXIdentifier` / role / subrole first and falling back to localized copy only when identifiers are unavailable.
