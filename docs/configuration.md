# Configuration

`gemini-task-acp` works out of the box with sensible defaults. All configuration is passed through environment variables; empty strings are treated as unset.

For a short list of the most common settings, see the [Commands and common configuration](../README.md#commands-and-common-configuration) section in `README.md`.

## Environment Variables

| Variable | Default | Description |
| --- | --- | --- |
| `GEMINI_TASK_ACP_BIN` | Bundled `vendor/gemini-task-acp` | Override the binary path launched by the npm wrapper script (for example, to point to a locally built `.build/gemini-task-acp`). |
| `GEMINI_TASK_ACP_CLIENT_ADAPTER` | Auto-selected by client | `generic` or `t3`. Other values are ignored. |
| `GEMINI_TASK_ACP_T3_PROMPT_MODE` | `compact` | T3 client prompt trimming mode: `compact` (default, trims unavailable tools and redundant prose from the T3 envelope while keeping interaction mode, `<user_request>` body, and absolute-path rendering rules) or `raw` (pass through verbatim). Unknown values fall back to `compact`. |
| `GEMINI_TASK_ACP_SCRATCH_DIRS` | empty | Colon-separated directories. When `cwd` equals or is inside one, the generic adapter treats the session as scratch and skips the `[Working Directory: ...]` prefix on the first turn. |
| `GEMINI_TASK_ACP_MODELS` | empty (dynamic discovery) | Comma-separated model list overriding dynamic discovery. When unset, no model names are hardcoded; the list is aggregated from the currently observed model, the latest assistant model in the local DB, and Gemini plist `seenNewModelBadgeIDs`. The currently switchable model comes first. |
| `GEMINI_TASK_ACP_DB_SETTLE` | `2.0` | How long DB content must stay stable before flush (seconds). Invalid or non-positive values fall back to `2.0`. |
| `GEMINI_TASK_ACP_DB_COMPLETE_SETTLE` | `0.15` | Settle time (seconds) after proto reports complete/stopped. Invalid or non-positive values fall back to `0.15`. |
| `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION` | on | `0` / `false` / `no` disables interactive Keychain authorization (for headless or CI probes). Requires prior "Always Allow" authorization. |
| `GEMINI_TASK_ACP_TURN_TIMEOUT` | unlimited | Whole-turn timeout in seconds. Unset, non-numeric, or `<= 0` means no cap. |
| `GEMINI_TASK_ACP_ERROR_GRACE` | `15` | End the turn after an observation error persists this many seconds. `0` fails on the first error sample. Negative or invalid values fall back to `15`. |
| `GEMINI_TASK_ACP_DELETE_ON_CLOSE` | `off` | `session/close` auto-delete policy: `off` (default, only releases and marks non-empty delegated conversations pending deletion for `gc-chats --apply`, zero focus stealing); `delegated` / `all` opt in to auto-delete (only delegated, or all conversations with a `chatUUID`, respectively; briefly steals focus via Gemini's delete confirmation dialog). Unknown values warn and fall back to `off`. |
| `GEMINI_TASK_ACP_DELETE_ON_CLOSE_TIMEOUT` | `12` | Timeout in seconds for `session/close` to delete the conversation and confirm the DB entry disappears, range `1...30` (default `12`). |
| `GEMINI_TASK_ACP_GC_MIN_AGE` | `3600` | Default minimum age in seconds for `gc-chats` and `doctor` to consider a record expired (non-negative, default `3600`; closed pending-deletion records with `closedAt` are exempt). |
| `GEMINI_TASK_ACP_STATE_DIR` | `~/.config/gemini-task-acp` | Directory containing `sessions.json`. |
| `GEMINI_TASK_ACP_LOG_DIR` | `~/.config/gemini-task-acp` | Turn log directory: writes `last-turn.log` and timestamped per-turn logs under `turns/`, keeping the latest 30. Metadata only, no prompt or reply text. |
| `GEMINI_TASK_ACP_LOG` | `(see LOG_DIR)/last-turn.log` | Override the `last-turn.log` path; when `LOG_DIR` is unset, the log directory is derived from its parent. Truncates `last-turn.log` at each turn start, max 200 lines per file. Never writes stdout. |
| `GEMINI_TASK_ACP_TRACE_CONTENT` | off | `1` / `true` / `on` enables opt-in `TurnTrace` content JSONL (`last-trace.jsonl` / `traces/*.jsonl`); alternatively create `<LOG_DIR>/trace-content.enabled`. |
| `GEMINI_TASK_ACP_TRACE_DIR` | `<LOG_DIR>/traces` | Override the trace archive directory. |
| `GEMINI_TASK_ACP_CODESIGN_IDENTITY` | empty | Signing identity name read by `scripts/codesign-local.sh`. In the `Makefile`, a non-empty `CODESIGN_IDENTITY` takes precedence; direct `codesign-local.sh` calls read this variable. |
| `CODESIGN_IDENTITY` | empty | `Makefile` signing identity. When non-empty, it takes precedence over `GEMINI_TASK_ACP_CODESIGN_IDENTITY`. |
| `GEMINI_TASK_ACP_CHAT_STORE` | `~/Library/Caches/com.google.GeminiMacOS/Gemini/<alias>/ChatInfo2.store` | Directly specify the read-only `ChatInfo2.store` path. |
| `GEMINI_TASK_ACP_USER_ALIAS` | Auto-detected | Gemini account alias. Prefers `account_config`; otherwise `user1` if the cache dir contains `ChatInfo2.store` (else the first sorted dir); falls back to `user1` if none. |
| `GEMINI_TASK_ACP_ACCOUNT_CONFIG` | `~/Library/Application Support/com.google.GeminiMacOS/account_config` | Account config path. The active alias is protobuf field 4. |
| `GEMINI_TASK_ACP_PLIST` | `~/Library/Preferences/com.google.GeminiMacOS.plist` | Plist containing associated-folder bookmarks. |

## T3 Client Variables

T3 clients also pass these two variables (with the `T3CODE_` prefix):

| Variable | Description |
| --- | --- |
| `T3CODE_HOME` | T3 data root. Scratch sessions live under `scratch/`. Defaults to `~/.t3`. |
| `T3CODE_THREAD_ID` | Current thread id. Unnamed clients can use it to select the T3 adapter; `threadId` in `params` / `_meta` / `mcpServers` is also used for detection. |

## Client Adapter Detection

- Clients whose name or title matches `t3 code` / `t3code` / `t3-code` / `t3_code`, or is exactly `t3`, automatically use `T3CodeClientAdapter` (`chat3` and `git3` do not match). Unnamed clients carrying `T3CODE_THREAD_ID` or `T3CODE_HOME` also select the T3 adapter.
- Non-T3 clients that report their own name (such as Zed, Neovim, or JetBrains) stay on `GenericClientAdapter`, even if they inherit `T3CODE_HOME` or `T3CODE_THREAD_ID`.
- On top of generic behavior, the T3 adapter treats `<T3CODE_HOME>/scratch` as folderless (skipping `[Working Directory: ...]`), derives local session titles from `<user_request>`, and trims the top-level T3 prompt envelope according to `GEMINI_TASK_ACP_T3_PROMPT_MODE`.
