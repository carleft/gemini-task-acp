# Architecture and Design Philosophy

This document is the single authoritative description of the current `gemini-task-acp` architecture, covering system positioning, the 8-layer package layout and dependency DAG, core data flows, design principles and invariants, concurrency/error/logging boundaries, design guards, and known technical debt.

## 1. System Positioning and Boundaries

`gemini-task-acp` is a **zero-third-party-dependency**, native macOS ACP v1 adapter that wraps the locally signed-in `Gemini.app` (Task mode) as a standard stdio JSON-RPC ACP agent for T3 Code and generic ACP clients (Zed, JetBrains, Neovim, etc.).

System boundaries:
- **In scope**: stdio JSON-RPC transport, read-only decryption of `ChatInfo2.store`, minimal control actions via the macOS Accessibility API, session metadata persistence, metadata logging, and opt-in content tracing.
- **Out of scope**: No network requests, no injection into the `Gemini.app` process, no writes to `ChatInfo2.store`, no custom login authentication (`authenticate` returns `-32601`), and no history replay (`loadSession` is `false`; existing sessions use `session/resume`).

## 2. 8-Layer Package Layout and Dependency DAG

`Sources/GeminiTaskACPKit/` is organized into 8 layers, with one-way dependencies statically enforced by [scripts/check_architecture_dag.py](../scripts/check_architecture_dag.py). The `ALLOWED_DEPS` allowlist is:

| Layer | Allowed Dependencies (`ALLOWED_DEPS`) | Core Responsibilities |
| --- | --- | --- |
| `Support` | (none) | Configuration parsing (`RuntimeConfig`), path normalization, metadata logging (`TurnLog`, `StderrLog`, `BridgeLogStore`), and system status helpers. |
| `Core` | `Support` | Client-agnostic domain models, turn events (`TurnEvent`), streaming diffing, media merging, and diagnostic report structures. |
| `Storage` | `Support`, `Core` | Read-only opening of `ChatInfo2.store`, WAL watching, Keychain key resolution, Argo decryption, protobuf decoding, and `sessions.json` persistence. |
| `Driver` | `Support`, `Core`, `Storage` | `AgentDriver` protocol and the `Gemini.app` AX control plane (submission, directory selection, consent-card clicking, focus protection, stop, delete, original image export). |
| `Media` | `Support`, `Core` | Temporary storage and cleanup for input images, plus local storage for generated images and document/HTML/SVG artifacts. |
| `Adapters` | `Support`, `Core`, `Media` | `ClientAdapter` and `TurnPresenter`, isolating prompt, directory, and presentation differences between T3 Code and generic ACP clients. |
| `ACP` | `Support`, `Core`, `Storage`, `Driver`, `Media`, `Adapters` | stdio JSON-RPC transport, ACP v1 encoding/decoding, serialized session serving, the `TurnEngine` state machine, execution orchestration, and opt-in `TurnTrace`. |
| `CLI` | `Support`, `Core`, `Storage`, `Driver`, `Media`, `Adapters`, `ACP` | Command dispatch entrypoint, public subcommands (`config`, `doctor`, `help`), and hidden internal subcommands (`authorize-keychain`, `bugreport`, `gc-chats`, `probe-db`). |

```mermaid
graph LR
    Core --> Support
    Storage --> Core
    Driver --> Storage
    Media --> Core
    Adapters --> Media
    ACP --> Adapters
    ACP --> Driver
    ACP --> Storage
    CLI --> ACP
```

Note: Arrows point from an upper layer to the lower layer it depends on (for example, `Core --> Support` means `Core` depends on `Support`). The `ALLOWED_DEPS` table above is the exact allowlist (for example, `ACP` may also depend directly on `Support`/`Core`/`Media`, and `CLI` may depend directly on all 7 layers below it).

## 3. Core Data Flow

### Data Plane and Control Plane Separation

```mermaid
flowchart LR
    Client["ACP Client (stdio JSON-RPC)"] <--> ACP["ACP (AcpServer / TurnExecutor / TurnEngine)"]
    ACP --> Adapters["Adapters (ClientAdapter / TurnPresenter)"]
    Adapters --> Media["Media (image/document artifacts)"]
    ACP --> Driver["Driver (LiveGeminiAXDriver + FocusGuard)"]
    Driver -- "AX control actions" --> GeminiApp["Gemini.app"]
    Driver -- "read-only observation" --> Storage["Storage (SQLiteSupport / Decryptor / WAL)"]
    GeminiApp -- "writes" --> DB[("ChatInfo2.store (opened read-only)")]
    DB -- "WAL events + decryption" --> Storage
    Storage --> ACP
```

### Four-Stage Turn Pipeline

1. **Input and adaptation (`ACP` → `Adapters` → `Media`)**: `AcpSessionServer` receives `session/prompt`, validates and stages input images to temporary disk (`PromptInputImageStore`), and lets the active `ClientAdapter` determine directory policy and prompt preprocessing.
2. **Control submission (`ACP` → `Driver`)**: `LiveGeminiAXDriver` records the DB baseline (`armBaseline` / `commitBaseline`) on its serial queue and submits the prompt over AX under `FocusGuard` protection.
3. **Read-only observation and decryption (`Storage` → `Driver` → `ACP`)**: After `WALEventSignal` fires, `ReadOnlySQLite` and `ChatMessageDecryptor` read new rows, verify UUIDs, decrypt and decode protobuf payloads, and assemble a `TurnObservation` (containing body text, `f21` thoughts, `f31` status/tool calls, images, document artifacts, and completion state).
4. **State advancement and presentation (`ACP` → `Adapters` → `Client`)**: `TurnEngine` performs thought deduplication, streaming diffing, settle handling, and consent-card fallback, emitting `TurnEvent` values; `BaseTurnPresenter` / `GenericTurnPresenter` / `T3CodeTurnPresenter` project those events into ACP `session/update` notifications.

## 4. Design Principles and Invariants

| # | Principle | Why | Anti-Pattern (Forbidden) | Code Location |
| --- | --- | --- | --- | --- |
| 1 | **DB-only body and state observation** | AX text is vulnerable to scroll truncation, UI localization, and rendering flicker; the DB is the single authoritative data plane. | Scraping reply body text from the AX tree or using it as a fallback. | [GeminiAXDriver+Observation.swift:32-85](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Observation.swift) |
| 2 | **AX for control plane only** | Limiting macOS Accessibility to submitting prompts, switching/creating sessions, selecting models, clicking consent cards and Stop, deleting chats, attaching clipboard images, exporting original images (the DB supplies image metadata; AX only triggers the native export button), dismissing transient dialogs, and reading the active model name shrinks the fragile surface. | Polling reply content via AX or parsing message bubbles. | [GeminiAXDriver+Observation.swift:4-14](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Observation.swift), [GeminiAXDriver+Delete.swift:59-83](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Delete.swift), [AcpServer.swift:373](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift) |
| 3 | **Read-only SQLite** | Prevents corrupting `ChatInfo2.store`, which `Gemini.app` writes to live. | Calling `sqlite3_open*` elsewhere or using `SQLITE_OPEN_READWRITE` / `SQLITE_OPEN_CREATE`. | [SQLiteSupport.swift:16-38](../Sources/GeminiTaskACPKit/Storage/SQLiteSupport.swift) |
| 4 | **State machine decoupled from presentation** | Keeps thought deduplication, streaming diffing, and settle logic unit-testable and client-agnostic. | Writing client-specific output in `TurnEngine`, or assembling `session/update` inside `Storage/`/`Driver/`. | [TurnEngine.swift:28-29](../Sources/GeminiTaskACPKit/ACP/TurnEngine.swift), [BaseTurnPresenter.swift:3-4](../Sources/GeminiTaskACPKit/Adapters/BaseTurnPresenter.swift) |
| 5 | **Client adapter isolation** | Prevents T3 Code XML, directory rules, and environment variables from leaking into generic ACP client paths. | Introducing T3-specific identifiers in `Driver/`/`Storage/`/`Core/`/`Support/`/`Media/`/`CLI/` (except test copy in `MockAgentDriver.swift`). | [ClientAdapter.swift:4-25](../Sources/GeminiTaskACPKit/Adapters/ClientAdapter.swift) |
| 6 | **Privacy minimization** | Keeps default logs safe to share for debugging and avoids accidentally writing chat content or keys to disk. | Printing prompts or decrypted bodies in `TurnLog`, `StderrLog`, or `doctor`; bypassing `O_NOFOLLOW`/`0o600` when writing traces. | [TurnLog.swift:5](../Sources/GeminiTaskACPKit/Support/TurnLog.swift), [TurnLog.swift:48-50](../Sources/GeminiTaskACPKit/Support/TurnLog.swift), [TurnTrace.swift:4-7](../Sources/GeminiTaskACPKit/ACP/TurnTrace.swift) |
| 7 | **Single foreground turn serialized + FocusGuard** | `Gemini.app` has only one foreground window; concurrent AX operations collide and steal user focus. | Allowing concurrent `session/prompt` across sessions or bypassing `LiveGeminiAXDriver.queue`. | [AcpServer.swift:19-20](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift), [GeminiAXDriver.swift:14](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver.swift) |
| 8 | **Fail-closed** | Avoids destructive actions when state is unknown; automatic chat deletion can pop confirmation dialogs, steal focus, or delete the wrong chat. | Changing the default `deleteOnClosePolicy` to `delegated`/`all`; continuing AX deletion when the DB is unreadable; reading history when the DB baseline is invalid. | [RuntimeConfig.swift:132-150](../Sources/GeminiTaskACPKit/Support/RuntimeConfig.swift), [GeminiAXDriver+Delete.swift:84-90](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Delete.swift), [GeminiAXDriver+Observation.swift:35-48](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Observation.swift) |
| 9 | **`f21`-only thoughts** | `f31` carries noisy intermediate status narration; forwarding it to `agent_thought_chunk` degrades the signal-to-noise ratio of the thought stream. | Emitting `f31` status text as thought chunks. | [BaseTurnPresenter.swift:3](../Sources/GeminiTaskACPKit/Adapters/BaseTurnPresenter.swift), [BaseTurnPresenter.swift:138-159](../Sources/GeminiTaskACPKit/Adapters/BaseTurnPresenter.swift) |
| 10 | **Explicit non-T3 clients are never hijacked** | Launching Zed/Neovim from a T3 terminal or a shell that inherited `T3CODE_*` env vars must not silently switch it to the T3 adapter. | Ignoring `clientInfo` and selecting `T3CodeClientAdapter` solely from env vars. | [ClientAdapter.swift:69-94](../Sources/GeminiTaskACPKit/Adapters/ClientAdapter.swift), [ClientAdapter.swift:123-147](../Sources/GeminiTaskACPKit/Adapters/ClientAdapter.swift) |
| 11 | **`sessions.json` `flock`/atomic writes & title write-once** | Prevents multi-process lost updates and stops late turn snapshots from clobbering titles set via `session/set_title`. | Writing the file without locking, or overwriting an existing non-empty title with an empty/stale one in `upsert`. | [SessionStore.swift:207-232](../Sources/GeminiTaskACPKit/Storage/SessionStore.swift), [SessionStore.swift:265-313](../Sources/GeminiTaskACPKit/Storage/SessionStore.swift) |
| 12 | **Zero third-party dependencies** | No `Package.swift`; builds strictly with system `swiftc` and Apple system frameworks to minimize supply-chain and build-drift risk. | Adding `Package.swift`, `Podfile`, `package.json`, or similar dependency manifests at the repo root. | [Makefile:1-4](../Makefile), [Makefile:29-31](../Makefile) |

Additional boundaries:
- **Decryption and key boundary**: `ArgoKeystore` permits only `userDataKeyID = 2`, wipes raw Keychain buffers and parsing buffers with `memset_s`, and uses `loadNonInteractiveIfNeeded()` on non-interactive paths to avoid latching transient failures ([ArgoKeystore.swift:120-126](../Sources/GeminiTaskACPKit/Storage/ArgoKeystore.swift), [ArgoKeystore.swift:141](../Sources/GeminiTaskACPKit/Storage/ArgoKeystore.swift), [ArgoKeystore.swift:65](../Sources/GeminiTaskACPKit/Storage/ArgoKeystore.swift), [ArgoKeystore.swift:291](../Sources/GeminiTaskACPKit/Storage/ArgoKeystore.swift)).
- **Bounded AX cache**: `LiveGeminiAXDriver.maxCachedSessions = 64` prevents unbounded memory growth in long-lived processes ([GeminiAXDriver.swift:29](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver.swift)).
- **Opt-out display wake**: Before AX operations, an unlocked sleeping display is briefly woken via `/usr/bin/caffeinate -u -t 2`; set `GEMINI_TASK_ACP_AUTO_WAKE=0` (also `false`/`no`) to disable it. A locked screen is never unlocked.
- **Clean `stdout`**: `stdout` is reserved exclusively for ACP JSON-RPC frames; diagnostic logs must go through `StderrLog` or `TurnLog`, with no bare `print(`.

## 5. Concurrency, Error Handling, and Retries

- **Serialization layers**: Within one process, `AcpSessionServer.turnQueue` serializes turns across sessions, `active[sessionId]` rejects concurrent `session/prompt` calls on the same session, and `LiveGeminiAXDriver.queue` serializes all AX operations ([AcpServer.swift:19-20](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift), [AcpServer.swift:508-515](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift), [GeminiAXDriver.swift:14](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver.swift)). Across bridge processes sharing the same state directory, two distinct advisory POSIX `flock` locks apply: (1) a per-session non-blocking lease at `<stateDir>/session-leases/<sha256(sessionId)>.lock` (`SessionTurnLease`) acquired at `session/prompt` admission (covering queueing, permission waits, DB observation, delivery, and pending close) and before idle `session/close`; and (2) logical AX critical sections (full submit span, tool-card resolution, AX stop, image export, delete AX stage, and short model/probe reads) serialized by `<stateDir>/ax-ui.lock`, bounded by `GEMINI_TASK_ACP_AX_LOCK_TIMEOUT` (default `30`s) and cancelable on `session/cancel`. Read-only DB/WAL observation (`observation()`), `session/request_permission` waits, and `doctor` (`health()`) never acquire `ax-ui.lock`, so different sessions can stream replies and wait on clients concurrently.
- **Close and EOF draining**: `session/close` takes a fast path and responds immediately when no AX deletion is required and no turn is in flight; when waiting or deletion is required, it enters `turnQueue` and `closeGroup`, draining with a bounded timeout (`deleteOnCloseTimeout`) on EOF ([AcpServer.swift:88-103](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift), [AcpServer.swift:791-986](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift)).
- **Progress after the first assistant row**. The 45s user-row (`GEMINI_TASK_ACP_NO_USER_ROW_TIMEOUT`) and 120s first-assistant-row checks remain in Storage. On `no-user-row-timeout`, the executor captures a single read-only control snapshot without switching chats or waking a sleeping display, and if the optional whole-turn deadline expires while still awaiting a user row (no stall), Stop is skipped. `DBTurnCoordinator` distinguishes decrypted rows, holds after a row and all other samples. `TurnStallWatchdog` observes both normal and confirmation reads on the turn queue. It measures silence since the last material change with system uptime, allowing 600s by default or 1800s for active streaming tasks. Permission handling and explicit user waits restart this clock on exit. The optional whole-turn deadline still applies. On expiry the executor attempts Stop under the existing bounded AX lock wait, returns one `-32603` error with `data.reason = post_assistant_stall`, then lets queued and subsequent prompts reuse the normal session lifecycle. See [decision 14](decisions.md#14-bound-silence-after-the-first-assistant-row).
- **Errors and controlled degradation**:
  - When an unresolved consent card exceeds `unresolvedConsentGrace` (default 4s) with no new progress, `TurnEngine` finishes cleanly with `end_turn` and appends a notice to avoid hanging indefinitely ([RuntimeConfig.swift:46-54](../Sources/GeminiTaskACPKit/Support/RuntimeConfig.swift), [TurnEngine.swift:31-35](../Sources/GeminiTaskACPKit/ACP/TurnEngine.swift)).
  - Post-click convergence timeouts are split: host-level denies and unexpected secondary dialogs default to `12s` (`GEMINI_TASK_ACP_PERMISSION_CONVERGENCE_TIMEOUT`), while normal allow/deny and expected folder sheets default to `45s` (`GEMINI_TASK_ACP_ALLOW_PERMISSION_CONVERGENCE_TIMEOUT`, extending idle waits on strict monotonic `activityBlockCount`/`remyStatusLines`/`remyToolCalls` growth up to the `180s` cap). Before finalizing a non-host convergence timeout, `TurnPermissionFlow` performs a read-only AX probe and re-reads the DB once to suppress stale timeouts when the approval has already cleared, changed, or produced new reply text. Cleanup uses selected-only `stopSelectedConversation` (skipped when `fastSettled == true`) and logs `stopRequested`/`stopResult`, wrapping up via `finishWithControlledConsentFailure` or `finishPostClickReplySettled` ([TurnEngine.swift:226-295](../Sources/GeminiTaskACPKit/ACP/TurnEngine.swift)).
  - If a mid-turn permission click encounters a locked screen (`isScreenLocked() == true`), `TurnPermissionFlow` waits up to a cumulative `180s` per approval using a cancelable `2s` system-state check without polling AX or holding `ax-ui.lock`, then re-reads the DB and retries without consuming a click round upon unlock. Turn-start lock failures still fail fast, and no client status notice is emitted mid-reply.
  - Chat deletion prefers background `AXShowMenu` with brief activation fallback when enough time budget remains; on failure or timeout it cleans up lingering modal UI and preserves the record for `gc-chats` ([GeminiAXDriver+Delete.swift:6-57](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Delete.swift), [GeminiAXDriver+Delete.swift:145-190](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Delete.swift)).
  - `SQLiteFailure.isTransient` distinguishes `SQLITE_BUSY` / `SQLITE_LOCKED` from hard errors ([SQLiteSupport.swift:6-13](../Sources/GeminiTaskACPKit/Storage/SQLiteSupport.swift), [SQLiteSupport.swift:56-59](../Sources/GeminiTaskACPKit/Storage/SQLiteSupport.swift)).

## 6. Logging and TurnTrace Boundaries

- **`StderrLog` / `BridgeLogStore` / `TurnLog` (always on by default, metadata only)**: `StderrLog` writes runtime diagnostics to `stderr` and mirrors them to a rotating `bridge.log` (256 KiB cap, `0o700`/`0o600`, `O_NOFOLLOW`, `pid=` tagged) via `BridgeLogStore` so out-of-turn startup, Keychain, AX, lock, and session-lifecycle failures are persisted on disk. `TurnLog` writes `~/.config/gemini-task-acp/last-turn.log` and archives under `turns/` with the same `0o700`/`0o600` + `O_NOFOLLOW` guards, recording only `pid`, `turnId`, `obsSeq`, lengths, counts, durations, status enums, and decision reasons—never prompts, reply bodies, or output to `stdout` ([BridgeLogStore.swift](../Sources/GeminiTaskACPKit/Support/BridgeLogStore.swift), [StderrLog.swift](../Sources/GeminiTaskACPKit/Support/StderrLog.swift), [TurnLog.swift:3-5](../Sources/GeminiTaskACPKit/Support/TurnLog.swift), [TurnLog.swift:48-50](../Sources/GeminiTaskACPKit/Support/TurnLog.swift)).
- **`TurnTrace` (off by default, opt-in content tracing)**: Activates only when `GEMINI_TASK_ACP_TRACE_CONTENT` is truthy or `<logDir>/trace-content.enabled` is a regular file; the toggle is re-read on every `begin` call (no T3 restart required). Enforces `0o700` on created directories, `O_NOFOLLOW` + `0o600` on JSONL files, and retains at most 20 archives ([TurnTrace.swift:4-7](../Sources/GeminiTaskACPKit/ACP/TurnTrace.swift), [TurnTrace.swift:458-471](../Sources/GeminiTaskACPKit/ACP/TurnTrace.swift), [TurnTrace.swift:591-596](../Sources/GeminiTaskACPKit/ACP/TurnTrace.swift), [TurnTrace.swift:616-618](../Sources/GeminiTaskACPKit/ACP/TurnTrace.swift)).
- **`doctor` / `authorize-keychain` / `bugreport`**: `doctor` is strictly read-only (no writes, no prompts; rejects legacy `--check-decrypt` and `--bundle` with exit `2`) and reports shell Accessibility, the last ACP-host Accessibility snapshot, and non-interactive Keychain state. `authorize-keychain` performs explicit interactive Keychain authorization for `setup` (alias: `setup t3`; metadata only). `bugreport` bundles redacted metadata only (environment snapshot with redacted authorized-folder placeholders, version baseline, Task mode, binary signature, `ax-ui.lock` state, boolean AX control fingerprint, unknown protobuf field numbers, `bridge.log`, and recent `TurnLog` files), always excluding `traces/`, `last-trace.jsonl`, `sessions.json`, `media/`, `artifacts/`, `tmp-input/`, Keychain secrets, and all chat content.

## 7. Tests and Design Guards

[Daily CI](ci.md) runs `scripts/ci.sh` on a temporary archive of HEAD. It invokes `make test` once, followed by packaging and T3 wrapper tests and the universal npm installation smoke test. Release automation remains separate.

`make test` runs in the following order ([Makefile](../Makefile)):

1. **`python3 scripts/check_architecture_dag.py`**: Statically verifies the 8-layer `ALLOWED_DEPS` one-way dependency allowlist.
2. **`python3 scripts/check_design_guards.py`**: Statically verifies 6 design guards (single `sqlite3_open*` entrypoint with read-only flags, zero network APIs, no bare `print(`, no T3-specific identifiers outside `Adapters/`, `deleteOnClosePolicy` defaulting to `.off`, and no package/dependency manifests at the repo root for the `swiftc`-only build).
3. **Incremental debug builds**: Builds `.build/gemini-task-acp-tests` and `.build/gemini-task-acp-debug` with `swiftc -c -incremental -enable-batch-mode -j <ncpu>` using per-target output-file maps (`scripts/gen_output_file_map.py`) and a separate link step. The optimized `.build/gemini-task-acp` is built and signed only by `make sign` / `make restart`.
4. **Parallel tests**: Runs `python3 scripts/run_unit_shards.py --binary .build/gemini-task-acp-tests` (discovers the unit suites via `--list` and runs each in its own subprocess, longest-first, with a bounded worker pool) and `python3 scripts/test_acp_mock.py --binary .build/gemini-task-acp-debug` (ACP v1 protocol regression suite backed by `MockAgentDriver`, whose CLI-help, protocol, T3-client, and generic-client scenarios run concurrently under a 90-second script timeout) concurrently; `make test` fails if either fails. `make test-suite SUITE=<name>` runs selected unit suites directly for local debugging.

## 8. Session Lifecycle and `gc-chats`

- **Creation and resumption**: `session/new` creates a local session record (`SessionStore` `sessions.json`, including compatibility fields such as `threadId`, `clientKind`, and `closedAt`); `session/load` is disabled (`loadSession: false`), so existing sessions resume via `session/resume`; `session/set_title` updates only the local title (not the Gemini sidebar), non-empty titles are write-once in `upsert`, and explicit renames go through `SessionStore.mutate`.
- **Closing**: `session/close` defaults to `GEMINI_TASK_ACP_DELETE_ON_CLOSE=off`: it releases the driver, marks non-empty T3 delegated subtask chats with `closedAt` for deferred cleanup, removes empty shell records, and retains primary session records for `session/resume`. When no AX deletion is needed and no turn is in flight, it responds immediately on the fast path; otherwise it enters `turnQueue`/`closeGroup` and drains within `deleteOnCloseTimeout` on EOF. Only explicit `delegated` / `all` triggers automatic deletion (which briefly steals focus); if deletion fails or times out, the record is marked pending deletion and retained without failing `session/close`.
- **`gc-chats`**: Defaults to dry-run; `--apply` performs cleanup. The default `--delegated-only` mode cleans only empty shells and explicitly tagged subtask chats, skipping primary chats and untagged pre-upgrade history; closed records carrying `closedAt` are exempt from `--older-than`; `--all` also cleans primary chats and untagged historical records. Deletion requires confirming the read-only DB is readable first, skipping and keeping records on failure. Run it when no tasks are active to avoid contending with a live ACP process for the `sessions.json` lock or the `ax-ui.lock` AX queue.
- **Concurrency safety**: Short-lived writes to `sessions.json` are serialized via POSIX `flock` on a sibling `sessions.lock` (opened with `O_CLOEXEC | O_NOFOLLOW`), re-reading and merging inside the lock before atomically replacing via a temporary file; write/lock/reload failures are surfaced explicitly instead of silently reporting success. Reads (`get`, `all`, `title`) validate a lightweight `stat` fingerprint of `sessions.json`, while admission, submission, and close decisions use `getFresh` (fail-closed on unreadable state). Per-session prompt/close ownership uses the separate non-blocking `session-leases/` `flock`, and logical AX critical sections use `ax-ui.lock` (see §5); read-only DB observation, `request_permission` waits, and `doctor` never acquire `ax-ui.lock`.

## 9. Known Fragilities and Technical Debt

- **Private Gemini database and protobuf schema**: The `ChatInfo2.store` schema and fields `f13`/`f19`/`f21`/`f31`/`f52`/`f61` are private to the host app and may change across `Gemini.app` updates. See [gemini-db-schema.md](gemini-db-schema.md).
- **AX tree and UI copy dependencies**: Control paths for deletion, consent cards, and the model picker depend on `Gemini.app`'s AX hierarchy and localized copy. Selectors are centralized in `Driver/GeminiUICatalog.swift`; see [gemini-ui-catalog.md](gemini-ui-catalog.md).
- **Historical refactoring trajectory**: The codebase evolved from an earlier 6-directory layout with 7 pairs of bidirectional cyclic dependencies into the current 8-layer one-way DAG (adding `Core/` and `Media/`, and splitting large files such as `TurnExecutor.swift`, `ChatMessageProto.swift`, and `BaseTurnPresenter.swift`), backed by automated DAG enforcement. Future additions should keep `Core/` as pure value-type contracts and avoid introducing new thousand-line monoliths.

---

*Note: This document absorbs the valid conclusions from the former `docs/architecture-review.md` (historical 6-layer package review), which has been removed.*
