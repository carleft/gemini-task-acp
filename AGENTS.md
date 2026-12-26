<!-- strict-git-repo:begin -->
## Git workflow

- Never commit directly on `main`; create a short-lived branch (`git switch -c feat/<short-name>`).
- Use Conventional Commits: `<type>(<scope>): <summary>`.
- Do not edit version fields by hand (`VERSION`, `package.json`, `package-lock.json`, `pyproject.toml`, `Cargo.toml`) or create/move `v*` tags.
- Do not bypass hooks (`--no-verify`, `HUSKY=0`, `core.hooksPath`).
- Run `npx strict-git-repo doctor` to audit repo hygiene; releases are a maintainer action via `npx strict-git-repo release patch|minor|major`.
<!-- strict-git-repo:end -->

# gemini-task-acp Development Contract

## Project Scope

A zero-dependency, native macOS ACP v1 stdio server: it wraps the locally signed-in `Gemini.app` (Task mode) as a standard ACP agent that clients such as T3 Code, Zed, Neovim, and JetBrains can launch. Assistant body text is decrypted only from the read-only `ChatInfo2.store`; Accessibility (AX) is used for the control plane only.

## Required Reading

| Document | Content |
| --- | --- |
| `docs/README.md` | Documentation index and reading order |
| `docs/architecture.md` | Current architecture: 8-layer responsibilities, turn data flow, log boundaries, session close and `gc-chats` |
| `docs/decisions.md` | Key design decisions and trade-offs |
| `docs/gemini-db-schema.md` | `ChatInfo2.store` schema and protobuf field handbook |
| `docs/gemini-ui-catalog.md` | Gemini.app AX controls and English/Chinese copy catalog |

## 8-Layer Layout and Dependency DAG

`Sources/GeminiTaskACPKit/` is split into 8 layers, and dependencies may only flow downward in one direction; `scripts/check_architecture_dag.py` enforces an exact allowlist (as a `make test` check step), and `scripts/check_design_guards.py` enforces the design red lines below.

| Layer | Allowed dependencies | Responsibility |
| --- | --- | --- |
| `Support` | — | Config parsing, paths, `StderrLog`/`TurnLog`, system state |
| `Core` | Support | Domain models, `TurnEvent`, streaming diff, diagnostics structures |
| `Storage` | Support, Core | Read-only DB, WAL, Keychain, Argo decryption, protobuf, `sessions.json` |
| `Driver` | Support, Core, Storage | `AgentDriver` and the Gemini AX control plane, focus protection, deletion, export |
| `Media` | Support, Core | Temporary input-image landing, generated artifacts and cleanup |
| `Adapters` | Support, Core, Media | `ClientAdapter`/`TurnPresenter`, isolating client differences |
| `ACP` | All of the above | stdio JSON-RPC, protocol encode/decode, serialized sessions, `TurnEngine`, `TurnTrace` |
| `CLI` | All of the above | Command entry points and `doctor`/`gc-chats`/`probe-db` |

## Design Red Lines

1. **The DB is the only source of body text**: body text, thoughts, tool calls, and completion state are decrypted read-only from `ChatInfo2.store`; scraping reply body text from the AX tree as a fallback is forbidden.
2. **AX is control plane only**: it is used only to send prompts, switch/create sessions, select models, click authorization cards/stop/delete, attach clipboard images, export original images (the DB supplies image metadata and AX only triggers the native export button), dismiss transient dialogs, briefly wake an unlocked sleeping display (opt-out `GEMINI_TASK_ACP_AUTO_WAKE=0`), and read the current model name; AX must not be used to scrape reply body text.
3. **Read-only SQLite**: only `Storage/SQLiteSupport.swift` may call `sqlite3_open*`, and it must use `SQLITE_OPEN_READONLY` + `mode=ro` + `PRAGMA query_only = ON`; read-write/create modes are forbidden.
4. **Do not log decrypted body text**: logs record only lengths/counts/state; only the opt-in `TurnTrace` may persist body text to disk (`0o700`/`0o600`, `O_NOFOLLOW`).
5. **No network, no injection**: do not introduce `URLSession`/`Network`/sockets, and do not inject into or modify the Gemini process.
6. **Single foreground turn, serialized**: all turns are serialized through `turnQueue`, concurrent `session/prompt` on the same session is forbidden, and AX operations go through `LiveGeminiAXDriver.queue`. Across bridge processes, logical AX critical sections are additionally serialized by an advisory `flock` on `<stateDir>/ax-ui.lock` (read-only DB observation and permission waits stay lock-free).
7. **delete-on-close defaults to off**: `GEMINI_TASK_ACP_DELETE_ON_CLOSE` defaults to `.off`, and unknown values fall back to `.off`; the read-only DB must be confirmed readable before deletion.
8. **Client differences stay in `Adapters/` only**: client detection, prompt envelopes, and presentation differences must not leak into Driver/Storage/Core/Support/Media/CLI/ACP (the only exception is test copy in `MockAgentDriver.swift`).
9. **Zero third-party dependencies**: no `Package.swift`; only `swiftc` + system frameworks; scripts use only the standard library `python3`/`node`.
10. **stdout carries only ACP JSON-RPC**: bare `print(` is forbidden; diagnostics go through `StderrLog`/`TurnLog`.

## Where Changes Go

| What you change | Where it lands |
| --- | --- |
| ACP protocol, methods, encode/decode, turn state machine | `Sources/GeminiTaskACPKit/ACP/` |
| UI matching, selectors, copy | `Driver/GeminiUICatalog.swift` + `docs/gemini-ui-catalog.md` |
| DB decryption, protobuf, schema | `Storage/` + `docs/gemini-db-schema.md` |
| Client differences (T3/generic) | `Adapters/` (`ClientAdapter`, `*TurnPresenter`) |
| Model display and catalog | `Driver/ModelCatalog.swift`, `Core/ModelNameNormalizer.swift`, `ACP/AcpServer.swift` (observation sync) |
| Image and artifact landing | `Media/` |
| CLI subcommands | `CLI/` |

## Development Workflow

- Decide which layer a new file belongs to before writing code; cross-layer references may only flow downward per the DAG, and reverse dependencies are rejected by `check_architecture_dag.py`.
- Add unit tests (`Tests/`) or `scripts/test_acp_mock.py` cases alongside behavioral changes; for protocol changes, also run the corresponding Live E2E T1–T6.
- Changing selectors/copy requires updating `docs/gemini-ui-catalog.md`; changing the schema or protobuf requires updating `docs/gemini-db-schema.md`.
- When a design trade-off is disputed, write it into `docs/decisions.md` first; do not leave implicit conventions in code.
- Avoid piling up ever-larger files: prefer splitting new logic into small types within their layer, keeping `TurnExecutor`, decryption, and presenters at readable boundaries.
- Before delivery, run `make test` (DAG + design guards + incremental debug builds + unit tests + mock); if runtime behavior is involved, also run `make restart` (which builds and signs the optimized `.build/gemini-task-acp`).

## Prohibited

- Writing T3-specific checks or identifiers in `Driver/`, `Storage/`, `Core/`, `Support/`, `Media/`, or `CLI/`.
- Bypassing `ReadOnlySQLite` to open `ChatInfo2.store` directly, or accessing it in read-write mode.
- Printing raw prompts, decrypted body text, or key fragments in logs, `doctor`, or `probe-db`.
- Allowing concurrent `session/prompt` or changing the default deletion policy of `session/close`.
- Editing version numbers by hand, pushing directly to `main`, bypassing hooks, or committing real chat/Keychain data.

## Daily CI

- Read [docs/ci.md](docs/ci.md). Trusted owner pushes are checked automatically by local-ci under the required GitHub status `local-ci / test`. GitHub Actions remains responsible for releases.
- Run `bash scripts/ci.sh` on macOS to reproduce the full check for committed HEAD. It includes `make test`, both T3 wrapper tests, packaging checks and an offline npm install and version assertion. Use `make test` directly for uncommitted edits.
- Keep CI independent of the developer checkout, real Gemini data, Keychain, personal signing, and running providers. Never add `make restart` or live E2E to CI. The restart requirement below applies only to local development.

## Pre-delivery Verification

- After modifying `Sources/` or any build configuration that affects `.build/gemini-task-acp`, run `make test` first and then `make restart` before your final reply.
- A local fixed-signing environment requires `GEMINI_TASK_ACP_CODESIGN_IDENTITY` to be exported, or `CODESIGN_IDENTITY=…` to be passed on the command line; otherwise `make` falls back to an ad-hoc signature and may re-trigger Keychain prompts.
- `make restart` compiles and restarts T3's Gemini Task ACP provider; the script reporting ACP probe Success is the criterion.
- If the restart fails or T3 is not running, you must state this explicitly in your final reply and must not claim the service is in effect.
- When only docs or other files that do not affect the binary or runtime behavior are changed, no restart is needed.
