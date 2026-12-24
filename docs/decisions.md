# Architecture and Design Decisions

This document records the key architectural and security decisions in `gemini-task-acp`. Each entry covers the context, decision, rejected alternatives, consequences, and code evidence.

## 1. DB-only Reply Path

- **Context**: When reply content was previously sourced from both the AX tree and the database, AX suffered from scroll truncation, UI localization, rendering lag, and duplicate flicker, and made it hard to separate thoughts from body text.
- **Decision**: Body text, thoughts, tool calls, image metadata, document artifacts, and completion state **all** come from the read-only decrypted `ChatInfo2.store`; reply body text is no longer scraped from the AX tree or used as a fallback.
- **Rejected alternatives**: Making AX the primary path, or falling back to AX text scraping when DB reads fail. The former is unstable; the latter masks baseline/decryption bugs and introduces dual-source conflicts.
- **Consequences**: Much higher data-plane consistency and testability, at the cost of depending on `Gemini.app`'s private DB/protobuf format and maintaining the decoder plus `docs/gemini-db-schema.md` across updates.
- **Code evidence**: [GeminiAXDriver+Observation.swift:32-85](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Observation.swift)

## 2. Read-only SQLite

- **Context**: `ChatInfo2.store` is written live (in WAL mode) by the running `Gemini.app`; accidental writes or wrong open flags could corrupt the host application's database.
- **Decision**: Only `SQLiteSupport.swift` may call `sqlite3_open*` anywhere in the repo. It enforces `SQLITE_OPEN_READONLY | SQLITE_OPEN_URI`, `file://...?mode=ro`, `PRAGMA query_only = ON`, and `PRAGMA busy_timeout = 1000`, and forbids `SQLITE_OPEN_READWRITE` / `SQLITE_OPEN_CREATE`.
- **Rejected alternatives**: Opening the DB in default read-write mode, or copying the entire DB before each read. The former is too risky; the latter adds excessive I/O overhead for large DBs and frequent polling.
- **Consequences**: Zero write risk; transient lock contention is classified by `SQLiteFailure.isTransient` and retried during polling. This invariant is statically enforced by `scripts/check_design_guards.py`.
- **Code evidence**: [SQLiteSupport.swift:16-38](../Sources/GeminiTaskACPKit/Storage/SQLiteSupport.swift), [check_design_guards.py](../scripts/check_design_guards.py)

## 3. AX for Control Plane Only

- **Context**: The macOS Accessibility API carries high cross-process overhead and is sensitive to window state and focus, yet it is necessary to drive a desktop app that exposes no public API.
- **Decision**: AX is strictly confined to control actions: submitting prompts, switching/creating sessions, selecting models, clicking consent cards, stopping generation, deleting chats, attaching clipboard images, exporting original images, dismissing transient dialogs, waking an unlocked sleeping display, and reading the active model name. Within a process, all live AX operations are serialized on `LiveGeminiAXDriver.queue` and guarded by `FocusGuard`; across processes they are further serialized by the `ax-ui.lock` queue described in §11.
- **Rejected alternatives**: Syncing full session history and message content over AX. High maintenance cost and disruptive to the user's foreground workflow.
- **Consequences**: Low AX call frequency and minimal foreground intrusion; UI copy and hierarchy changes remain centralized in `GeminiUICatalog.swift`.
- **Code evidence**: [GeminiAXDriver.swift:14](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver.swift), [GeminiAXDriver+Observation.swift:4-14](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Observation.swift), [GeminiAXDriver+Delete.swift:59-83](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Delete.swift)

## 4. T3-Specific Behavior Restricted to Adapters

- **Context**: The project was originally built for T3 Code, but also targets generic ACP clients such as Zed, JetBrains, and Neovim. Previously, `Driver/FolderAuthResolver.swift` referenced `T3CodeClientAdapter.isScratchDirectory` directly, causing a layering inversion and client leakage.
- **Decision**: All T3 Code-specific logic (XML parsing, scratch directories, tool/image presentation differences) lives exclusively in `Adapters/`. T3-specific identifiers are forbidden in `Driver/`, `Storage/`, `Core/`, `Support/`, `Media/`, and `CLI/` (except test copy in `MockAgentDriver.swift`).
- **Rejected alternatives**: Adding `if isT3` branches inside `Driver/` or `Core/`. That tightly couples lower layers to one client and breaks safe reuse.
- **Consequences**: Generic client paths stay clean; this boundary is statically enforced by `scripts/check_design_guards.py`.
- **Code evidence**: [ClientAdapter.swift:4-25](../Sources/GeminiTaskACPKit/Adapters/ClientAdapter.swift), [check_design_guards.py](../scripts/check_design_guards.py)

## 5. `delete-on-close` Defaults to `off`

- **Context**: Deleting a chat in `Gemini.app` requires opening the sidebar context menu and confirmation dialog, which can briefly steal user focus; if session ownership is misjudged or DB state is unknown, it could even delete the wrong user chat.
- **Decision**: `GEMINI_TASK_ACP_DELETE_ON_CLOSE` defaults to `.off` (unknown values also fail safely back to `.off`). Closing only releases the driver and marks subtask chats with `closedAt` so users can clean them up explicitly with `gc-chats`. AX deletion runs only when explicitly set to `delegated` or `all` and the read-only DB is readable.
- **Rejected alternatives**: Automatically deleting `delegated` subtask chats by default. Although it reduces sidebar clutter, it pops dialogs and steals focus during normal session close.
- **Consequences**: Default behavior is completely non-destructive and fail-closed; the tradeoff is that subtask chats accumulate until cleaned with `gc-chats --apply` or opted in explicitly. This default is enforced by `scripts/check_design_guards.py`.
- **Code evidence**: [RuntimeConfig.swift:132-150](../Sources/GeminiTaskACPKit/Support/RuntimeConfig.swift), [GeminiAXDriver+Delete.swift:84-90](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver+Delete.swift), [AcpServer.swift:791-986](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift)

## 6. Model Display Prefers Live / Observed Values

- **Context**: ACP clients display the model currently used by a session, but `Gemini.app` may default to a different model in the UI or the user may switch models manually in the host app, causing a hardcoded default to drift from reality.
- **Decision**: Model display prefers actually observed values (live AX model name → latest DB model name → explicit configured list), falling back to a placeholder only when none are available. After a turn finishes without an explicit `requestedModel`, the displayed model syncs from the DB observation and notifies the client via `config_option_update`.
- **Rejected alternatives**: Hardcoding a static default model name and never updating it after session creation. It drifts easily after `Gemini.app` model upgrades or manual switches.
- **Consequences**: Client display tracks the actual running model more closely; `session/set_model` and `session/set_config_option` still accept only models in the switchable candidate set.
- **Code evidence**: [AcpServer.swift:319-385](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift), [AcpServer.swift:618-652](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift)

## 7. Zero Third-Party Dependencies + 8-Layer DAG

- **Context**: The local SwiftPM manifest library did not match the installed compiler version, and the project only needs Apple system frameworks. Meanwhile, the earlier 6-directory layout had accumulated 7 pairs of bidirectional cyclic dependencies.
- **Decision**: Avoid `Package.swift` and all third-party dependency manifests; build directly from the `Makefile` using system `swiftc` linked against `Cocoa`/`ApplicationServices`/`Security`/`LocalAuthentication`/`sqlite3`. Converge the codebase into an 8-layer one-way DAG (`Support → Core → Storage → Driver → Media → Adapters → ACP → CLI`), enforced during `make test` by `check_architecture_dag.py`.
- **Rejected alternatives**: Adopting SwiftPM plus third-party protobuf, SQLite, or logging libraries. That increases build complexity, supply-chain risk, and cross-environment breakage.
- **Consequences**: Fast, self-contained builds with statically guarded architectural boundaries, at the cost of maintaining minimal in-house protobuf wire decoding and JSON-RPC transport layers.
- **Code evidence**: [Makefile:1-2](../Makefile), [Makefile:23-25](../Makefile), [check_architecture_dag.py:16-36](../scripts/check_architecture_dag.py)

## 8. `TurnTrace` as the Only Opt-in Content Persistence Channel

- **Context**: Debugging streaming diffs, thought ordering, or consent-card behavior sometimes requires comparing raw DB content against what the client actually received, yet writing chat content to logs during normal runs poses serious privacy risk.
- **Decision**: Standard `TurnLog` permanently records metadata only (lengths, counts, states, durations). `TurnTrace` is the sole channel in the repo permitted to persist content; it is off by default, enabled only via `GEMINI_TASK_ACP_TRACE_CONTENT` or `<logDir>/trace-content.enabled`, enforces `0o700` on directories and `0o600` + `O_NOFOLLOW` on files, and automatically prunes old archives (keeping 20).
- **Rejected alternatives**: Logging reply previews or full text in `last-turn.log` by default. Convenient for debugging, but violates privacy minimization.
- **Consequences**: Normal operation stays safe and logs remain small; during debugging, `make trace-on` takes effect without restarting the client, and `make trace-off && make trace-clear` cleans up afterward.
- **Code evidence**: [TurnLog.swift:5](../Sources/GeminiTaskACPKit/Support/TurnLog.swift), [TurnLog.swift:48-50](../Sources/GeminiTaskACPKit/Support/TurnLog.swift), [TurnTrace.swift:4-7](../Sources/GeminiTaskACPKit/ACP/TurnTrace.swift), [TurnTrace.swift:458-471](../Sources/GeminiTaskACPKit/ACP/TurnTrace.swift), [TurnTrace.swift:591-596](../Sources/GeminiTaskACPKit/ACP/TurnTrace.swift), [TurnTrace.swift:616-618](../Sources/GeminiTaskACPKit/ACP/TurnTrace.swift)

## 9. Generic Clients Are Never Hijacked by T3 Environment Variables

- **Context**: Users may launch other ACP clients (such as Zed or Neovim) from T3 Code's integrated terminal or a shell that inherited `T3CODE_THREAD_ID` / `T3CODE_HOME`. Selecting the T3 adapter solely from environment variables would silently alter directory and prompt behavior for those clients.
- **Decision**: In `ClientAdapterRegistry.select` and `upgradeIfNeeded`, whenever `initialize` supplies a `clientInfo` that explicitly identifies a non-T3 client (and is not a placeholder name like `client`/`acp`/`generic`), lock onto `GenericClientAdapter` even if the process inherited `T3CODE_*` env vars or the prompt references `<t3_code_instructions>`.
- **Rejected alternatives**: Letting environment variables override `clientInfo`. That causes silent behavioral hijacking on nested cross-client launches.
- **Consequences**: Explicitly named generic ACP clients behave predictably; only empty or placeholder names auto-upgrade when T3 signals are detected, while explicit `GEMINI_TASK_ACP_CLIENT_ADAPTER` can still force an override.
- **Code evidence**: [ClientAdapter.swift:69-94](../Sources/GeminiTaskACPKit/Adapters/ClientAdapter.swift), [ClientAdapter.swift:123-147](../Sources/GeminiTaskACPKit/Adapters/ClientAdapter.swift)

## 10. Locale and Bilingual AX Matching

- **Context**: Users run `gemini-task-acp` and `Gemini.app` in either English or Simplified Chinese environments, and those two languages do not always match (for example, an English shell driving a Chinese `Gemini.app` or vice versa). Previously, user-facing strings mixed Chinese and English inconsistently while diagnostics and JSON-RPC surfaces risked drifting under localization.
- **Decision**: Default all human-facing output to **English** and resolve locale exclusively from standard POSIX/gettext environment variables (`LC_ALL` > `LC_MESSAGES` > `LANG`, `C`/`POSIX` forcing English and ignoring `LANGUAGE`, colon-separated `LANGUAGE` precedence otherwise, unsupported entries falling back to English). Do not introduce a custom `GEMINI_TASK_ACP_LANG` variable and do not read `AppleLanguages`. Keep JSON / `--json`, JSON-RPC `code`/`data`, metadata keys, exit codes, `StderrLog`/`TurnLog` diagnostics, and `doctor` status badges invariant English. Keep AX matching completely locale-independent in `GeminiUICatalog` by matching both English and Simplified Chinese unconditionally (identifier/role first, copy fallback second).
- **Rejected alternatives**: Introducing a custom `GEMINI_TASK_ACP_LANG` knob (duplicates POSIX conventions that CLI tools and shells already understand), reading macOS `AppleLanguages` (surprises headless/CI shells and breaks `LC_ALL=C` determinism), defaulting to Chinese (poor fit for an international npm CLI), or gating AX matching on the resolved CLI locale (breaks whenever the shell locale differs from `Gemini.app`'s UI language).
- **Consequences**: Standard POSIX tools and shell configs behave predictably, tests can pin `locale:` directly without mutating process env, machine-readable outputs and logs stay stable for automation, and AX control works across mixed EN/zh-Hans setups. Contributors must keep UI-matching Chinese literals intact and route all new human-facing text through `Support/L10n*.swift`.
- **Code evidence**: [L10n.swift](../Sources/GeminiTaskACPKit/Support/L10n.swift), [L10n+Errors.swift](../Sources/GeminiTaskACPKit/Support/L10n+Errors.swift), [GeminiUICatalog.swift](../Sources/GeminiTaskACPKit/Driver/GeminiUICatalog.swift)

## 11. Concurrent ACP Instances with Cross-Process AX Queuing

- **Context**: Multiple ACP clients—or multiple T3 Code threads/subagents—can each spawn a `gemini-task-acp` bridge process. Every bridge drives the same single-foreground-window `Gemini.app`, sharing one sidebar selection, one composer, one `NSPasteboard.general`, and one global "Next Model" menu item. Serialization previously existed only inside a process (`turnQueue`, `LiveGeminiAXDriver.queue`, `FocusGuard`, and a static `clipboardLock`), so two bridge processes could interleave AX operations and misroute prompts, attach the wrong image, fight over model selection, or bind a new session to the wrong chat UUID. Separately, `session/request_permission` blocked on an uncancelable semaphore for up to 600s—wedging the process-wide `turnQueue` even after `session/cancel`—and AX work could silently wake an unlocked sleeping display with no way to opt out.
- **Decision**: Allow multiple bridge processes to run concurrently while keeping the single-process `turnQueue`, `active[sessionId]` rejection, and `LiveGeminiAXDriver.queue` intact. Serialize only logical AX critical sections across processes with an advisory POSIX `flock` on `<stateDir>/ax-ui.lock` (`Support/AXProcessLock.swift`), opened with `O_CLOEXEC` so child processes such as `caffeinate` never inherit the lock fd; the kernel releases the lock automatically on process crash. The lock covers the full submit span (focus/new-chat → model selection → baseline → image attach → write/send/confirm → chat capture → baseline commit), tool-card resolution, the AX stage of stop, original image export, the AX stage of chat deletion (released before the read-only DB verification loop), and short probe/model-name reads. Acquisition is bounded by `GEMINI_TASK_ACP_AX_LOCK_TIMEOUT` (default `30`s) and cancelable on `session/cancel`. `observation()` (DB/WAL streaming), `session/request_permission` waits, and `doctor` stay lock-free so concurrent instances can stream replies and wait on clients in parallel. After acquiring the lock, the driver invalidates cross-process-stale UI caches (selected chat, cached model name) and re-verifies the selected chat immediately before pressing Send. In the same change, `session/request_permission` reverse requests became cancelable (turn cancel, turn deadline, `session/close`, and stdin EOF unblock the wait immediately), and display auto-wake became opt-out via `GEMINI_TASK_ACP_AUTO_WAKE=0` (also `false`/`no`).
- **Rejected alternatives**: A per-user single-instance lock that rejects the second bridge (blocks legitimate multi-client and multi-thread use even though DB streaming and permission waits are safe in parallel); no cross-process coordination (leaves wrong-chat sends, clipboard corruption, and new-chat UUID mis-attribution possible); or holding the lock for an entire turn (would serialize DB streaming and client permission waits, defeating concurrent instances).
- **Consequences**: Multiple ACP bridge processes share `Gemini.app` safely and stream replies concurrently; only AX-touching spans queue. Residual limitation: a manual user click in the narrow window between the pre-send chat check and the Send press (or manual New Chat during binding) cannot be prevented by a lock. Lock timeouts surface as an explicit AX-lock error rather than silent corruption, `session/cancel` aborts a queued AX acquisition, and `doctor` remains usable while another bridge holds the lock.
- **Code evidence**: [AXProcessLock.swift](../Sources/GeminiTaskACPKit/Support/AXProcessLock.swift), [GeminiAXDriver.swift](../Sources/GeminiTaskACPKit/Driver/GeminiAXDriver.swift), [AcpServer.swift](../Sources/GeminiTaskACPKit/ACP/AcpServer.swift), [JsonRpcTransport.swift](../Sources/GeminiTaskACPKit/ACP/JsonRpcTransport.swift), [TurnPermissionFlow.swift](../Sources/GeminiTaskACPKit/ACP/TurnPermissionFlow.swift), [RuntimeConfig.swift](../Sources/GeminiTaskACPKit/Support/RuntimeConfig.swift), [AXPrimitives.swift](../Sources/GeminiTaskACPKit/Driver/AXPrimitives.swift)
