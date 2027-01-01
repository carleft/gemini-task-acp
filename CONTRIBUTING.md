# Contributing to gemini-task-acp

Contributions are welcome. `gemini-task-acp` is a zero-dependency Swift macOS binary compiled directly with `swiftc` (no `Package.swift` or other dependency manifests at the repo root; see [`docs/decisions.md` §7](docs/decisions.md#7-zero-third-party-dependencies--8-layer-dag)).

Before changing code, read [`AGENTS.md`](AGENTS.md) (project contract, layer DAG, design red lines), [`docs/README.md`](docs/README.md) (documentation index), [`docs/architecture.md`](docs/architecture.md) (current architecture), and our [`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md). For usage help or bug reports, see [`SUPPORT.md`](SUPPORT.md) and use the repository issue templates (never paste chat content, prompts, decrypted replies, secrets, or Keychain details in public issues).

By contributing, you agree that your contributions are licensed under the project's [MIT + NO CLAUDE License (MITNC-1.0)](LICENSE). This repository is source-available, not OSI-approved open source.

## Local Development

Requirements: macOS 14+ with Xcode Command Line Tools (`swiftc`), Python 3, and Node.js 18+.

```sh
# Build .build/gemini-task-acp
make

# Run layer DAG check, design-guard check, Swift unit tests and mock ACP protocol tests
# (debug builds; CI-safe; does not touch Gemini.app or Keychain)
make test

# Run a single unit test suite (or a comma-separated list) for quick local iteration
make test-suite SUITE=AcpServer

# Run packaging template and wrapper self-tests
python3 scripts/render-packaging.py --self-test

# Run npm setup/uninstall wrapper unit tests
node --test scripts/test_setup_t3.mjs scripts/test_uninstall_t3.mjs
```

`make test` runs, in order: `scripts/check_architecture_dag.py` (8-layer dependency allowlist), `scripts/check_design_guards.py` (read-only SQLite entry point, no network API, no bare `print(`, no T3 leakage outside `Adapters/`, default `delete-on-close=off`, no package/dependency manifests at the repo root for the `swiftc`-only build), incremental debug builds of `.build/gemini-task-acp-tests` and `.build/gemini-task-acp-debug`, then the Swift unit tests and `scripts/test_acp_mock.py --binary .build/gemini-task-acp-debug` in parallel. The unit suites are sharded across parallel processes by `scripts/run_unit_shards.py` (longest-first); the mock scenarios (CLI help, protocol, T3 client, generic client) also run concurrently, and the script enforces a 90-second total timeout. `make test-suite SUITE=AcpServer` runs one unit suite (or a comma-separated list) against `.build/gemini-task-acp-tests` for quick local iteration. The optimized `.build/gemini-task-acp` is built and signed only by `make sign` / `make restart`. Checks and tests **do not access Keychain or launch Gemini.app**, making them suitable for CI and day-to-day regression. New files must belong to an existing layer; reverse or cross-layer dependencies outside the DAG fail the check.

`make restart` builds and signs the optimized `.build/gemini-task-acp`, then restarts T3's Gemini Task ACP provider (`gemini`, legacy `acpRegistry_acp`, or a unique `gemini-task-acp` instance) via `scripts/restart-gemini-task-acp.mjs` and confirms the ACP probe succeeds (the restart script requires Node.js 22+). `make clean` removes `.build/`.

### Live E2E: `scripts/test_acp_live.py`

Requires a locally built `.build/gemini-task-acp`, a running `Gemini.app`, and Keychain authorization. Runs the six cases **T1–T6** serially:

| Case | Name |
| --- | --- |
| T1 | Short reply + fast settle |
| T2 | Rich Markdown streaming |
| T3 | Multi-turn follow-up |
| T4 | Thought streaming |
| T5 | Permission approval |
| T6 | Cancel and recover |

Each run archives `run.log`, `rpc-trace.jsonl`, `stderr.log`, `summary.json`, `replay-trace.json`, and `turn-logs/` under `/tmp/gemini-acp-e2e/<timestamp>-<runId>/`. Record live results in [`docs/gemini-compatibility.md`](docs/gemini-compatibility.md): mock, catalog, and bilingual unit tests are not live evidence, and cells stay `未测` until that version and verified UI language are actually exercised. Offline self-test (built-in mock server, does not touch Gemini):

```sh
python3 scripts/test_acp_live.py --self-test
```

### Local `.tgz` Testing

Package and install a self-contained npm test package without a public release (bundles a universal native binary, ad-hoc signed by default to match the external user environment):

```sh
make npm-pack                              # generates dist/gemini-task-acp-0.0.0-dev.1.tgz by default
npm i -g ./dist/gemini-task-acp-0.0.0-dev.1.tgz
```

Use `NPM_VERSION=<semver>` to specify the test version (does not modify `Product.version` in source).

### Local Code Signing (Reducing Keychain Prompts on Rebuild)

macOS Keychain checks both the **Designated Requirement (DR)** and the **Partition ID**. A self-signed certificate can only stabilize the DR; with `TeamIdentifier=not set`, the Partition ID still falls back to the changing `cdhash`. An **Apple Development** certificate from Xcode (a free Apple ID works) carries a stable `teamid:` and avoids a Keychain prompt on every rebuild:

```sh
security find-identity -v -p codesigning   # find the "Apple Development: ..." identity name
export GEMINI_TASK_ACP_CODESIGN_IDENTITY="Apple Development: Your Name (XXXXXXXXXX)"
make
# or: make CODESIGN_IDENTITY="Apple Development: Your Name (XXXXXXXXXX)"

scripts/codesign-local.sh --check         # inspect signature and DR
```

`make` / `make sign` and `make restart` all check the signature before running; whenever `CODESIGN_IDENTITY` / `GEMINI_TASK_ACP_CODESIGN_IDENTITY` is non-empty, they re-sign with the specified identity automatically. In the `Makefile`, a non-empty `CODESIGN_IDENTITY` takes precedence when both are set; direct `scripts/codesign-local.sh` calls read `GEMINI_TASK_ACP_CODESIGN_IDENTITY`. When unset, they fall back to ad-hoc and print a warning; each rebuild will still re-trigger Keychain authorization. Click "Always Allow" once the first time you run with a new identity.

This signing path covers `gemini-task-acp` only. Signing `gemini-task-acp` with Apple Development stabilizes its Keychain Designated Requirement and Partition ID; it does **not** change the TCC Accessibility subject. macOS attributes Accessibility to the **responsible process** that launches the provider—for T3 Code, the T3 launcher (normally `~/.t3/runtime/launcher/t3`), not `gemini-task-acp` and not the terminal running `setup`.

### Optional: Stable Signing for an External Custom T3 Build

This repository does not build, sign, or update `t3-custom` or `~/.t3/runtime/launcher/t3`, and `make sign`, `make restart`, and `setup` never modify that launcher. If you maintain an external custom T3 build and want its Accessibility grant to survive rebuilds, sign the launcher yourself with a fixed Apple Development certificate/team and a unique stable identifier. Do **not** reuse official T3's `t3` identifier:

```sh
# Quit T3 first.
codesign --force --sign "Apple Development: Your Name (TEAMID)" \
  --identifier dev.local.t3-custom \
  "$HOME/.t3/runtime/launcher/t3"
codesign --verify --strict --verbose=2 "$HOME/.t3/runtime/launcher/t3"
codesign -dvv "$HOME/.t3/runtime/launcher/t3"
```

- Use the same Apple Development certificate/team and the same identifier on every rebuild; a changed code identity invalidates the Accessibility record.
- Re-sign after any T3 update that replaces the launcher; a one-time in-place signature is not durable across updater rewrites.
- Do not add `--deep` or hardened-runtime flags unless your external T3 build already requires them.
- After changing the signature, quit T3, remove any stale T3/`t3` entry in **System Settings → Privacy & Security → Accessibility**, relaunch T3, and rerun `gemini-task-acp setup` from an interactive terminal. The setup output shows a read-only launcher signature summary (identifier, team ID or `ad-hoc`, short CDHash) and warns when the launcher is ad-hoc signed.

## Git & Commit Conventions

- Branch off `main` (`git switch -c feat/<short-name>` or `fix/<short-name>`); do not commit directly to `main`.
- Use [Conventional Commits](https://www.conventionalcommits.org/): `<type>(<scope>): <summary>` (for example, `feat(packaging): ...`, `fix(driver): ...`, `docs: ...`).
- **Do not edit version fields by hand** (such as `Product.version` or `package.json`) and **do not create or move `v*` tags**. Release versioning and tagging are maintainer actions via `npx strict-git-repo release patch|minor|major`; the release workflow builds and publishes the resulting `v*` tag.
- Do not bypass repository git hooks (`--no-verify`).

## Localization

- Route all human-facing text (CLI output, ACP client-visible messages, `BaseTurnPresenter` reply chrome, and user-visible errors) through `Sources/GeminiTaskACPKit/Support/L10n*.swift` using `L10n.pick(locale, en:zh:)`.
- Keep **English** as the default locale. Do not add custom locale environment variables or read `AppleLanguages`.
- In unit tests, pass an explicit `locale:` parameter to pure rendering functions instead of mutating process environment variables.
- Keep JSON / `--json` payloads, JSON-RPC `code` and `data`, metadata keys, exit codes, `StderrLog` / `TurnLog` diagnostics, and `doctor` status badges invariant English.
- AX matching must stay locale-independent: `GeminiUICatalog` matches English and Simplified Chinese unconditionally (identifier/role first, copy fallback second) and must never be gated on `L10n.current`.
- Never translate UI-matching Chinese literals in `GeminiUICatalog.swift`, `ThinkingPlaceholder.swift`, `GeminiAXDriver+Folder.swift`, `GeminiAXDriver+ToolCard.swift`, or `ApprovalRequest.swift`—they match `Gemini.app`'s Chinese accessibility tree.

## Pull Requests

- Keep changes focused and include unit tests for behavioral changes.
- Run `bash scripts/ci.sh` on the committed HEAD before opening a PR. See [daily CI](docs/ci.md) for the required `local-ci / test` status, trusted push policy, docs-only checks and recovery. Forks are not automatically executed on the maintainer’s Mac.
- Avoid committing personal paths, local machine identifiers, or real chat/Keychain data in tests or fixtures.

## Maintainer / Debugging Commands

The following commands and flags are intentionally hidden from end-user `--help` and `README.md`, but remain available for development, testing, and compatibility:

| Invocation | Purpose |
| --- | --- |
| `gemini-task-acp authorize-keychain [--json]` | Internal explicit Keychain authorization command invoked by `setup` (alias: `setup t3`; interactive TTY). Outputs JSON metadata (`keychainAuthorized`, `decryptVerified`, `keystoreState`, optional `error`) without exposing secrets or chat content. |
| `gemini-task-acp bugreport [--dir] [--check-decrypt] [--out <path>]` | Collects a redacted diagnostic bundle (zip or directory) excluding traces, `sessions.json`, media, Keychain secrets, and chat plaintext. |
| `gemini-task-acp gc-chats [--apply] [--delegated-only\|--all] [--older-than <sec>] [--json]` | Preview or clean expired empty shells and closed/orphan Gemini conversations from `sessions.json` (dry-run by default). |
| `--mock` | Starts the fake ACP server without touching Gemini.app or Keychain. Used by `scripts/test_acp_mock.py` and `scripts/test_acp_live.py --self-test`. |
| `gemini-task-acp probe-db [flags]` | Read-only decryption metadata timeline for the latest assistant row in `ChatInfo2.store` (`pk`, `chars`, `comp=`, `thChars=`, etc.). Exit codes: `0` success, `1` execution/DB error, `2` invalid arguments. |

`probe-db` flags:

| Flag | Description |
| --- | --- |
| `--json` | Machine-readable report (includes `keystore` and `samples`) |
| `--watch` | Repeat sampling at the interval. Samples 8 times when `--samples` is omitted |
| `--samples N` | Number of samples, 1–60. Defaults to 1 when not watching |
| `--interval-ms N` | Sampling interval in milliseconds, default `250`, allowed `50`–`5000` |
| `--chat <uuid>` | Specify `ZCHATUUID`; uses the currently active session when omitted |
| `--pk <N>` | Inspect metadata for a single row primary key |
| `--dump-proto` | Requires `--pk`. Prints protobuf wire structure (field numbers, types, and byte lengths only — no decrypted string content) |
| `--no-interaction` | Disables interactive Keychain prompts (equivalent to `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0`) |

## Internal and Build/Test Environment Variables

Public configuration keys and the 2 public env vars live in [`docs/configuration.md`](docs/configuration.md). The following internal runtime, adapter, state/log/trace, timing, debugging, build, and test variables remain functional for contributors, debugging, and CI:

| Variable | Default | Description |
| --- | --- | --- |
| `GEMINI_TASK_ACP_STATE_DIR` | `~/.config/gemini-task-acp` | Override state directory for `config.json`, sessions, and locks. |
| `GEMINI_TASK_ACP_CLIENT_ADAPTER` | Auto | Force `generic` or `t3` adapter. |
| `GEMINI_TASK_ACP_SCRATCH_DIRS` | empty | Colon-separated dirs where generic adapter skips `[Working Directory: ...]`. |
| `GEMINI_TASK_ACP_KEYCHAIN_INTERACTION` | on | Set `0` / `false` / `no` to disable interactive Keychain prompts. |
| `GEMINI_TASK_ACP_T3_PROMPT_MODE` | `compact` | T3 prompt trimming mode (`compact` or `raw`). |
| `GEMINI_TASK_ACP_MODELS` | dynamic | Comma-separated model list overriding dynamic discovery. |
| `GEMINI_TASK_ACP_TRACE_CONTENT` | off | `1` / `true` / `on` enables opt-in `TurnTrace` JSONL logs. |
| `GEMINI_TASK_ACP_TRACE_DIR` | `<LOG_DIR>/traces` | Override the opt-in `TurnTrace` archive directory. |
| `GEMINI_TASK_ACP_LOG_DIR` | `~/.config/gemini-task-acp` | Log directory for `bridge.log`, `last-turn.log`, and `turns/`. Metadata only. |
| `GEMINI_TASK_ACP_LOG` | `(see LOG_DIR)/last-turn.log` | Override the `last-turn.log` path (max 200 lines per turn). |
| `GEMINI_TASK_ACP_BRIDGE_LOG` | `(see LOG_DIR)/bridge.log` | Override persistent out-of-turn metadata log path (256 KiB rotating). Set `0`/`false`/`no`/`off`/`none` to disable file persistence. |
| `GEMINI_TASK_ACP_CHAT_STORE` | `~/Library/Caches/com.google.GeminiMacOS/Gemini/<alias>/ChatInfo2.store` | Directly specify the read-only `ChatInfo2.store` path. |
| `GEMINI_TASK_ACP_USER_ALIAS` | Auto-detected | Override Gemini account alias resolution. |
| `GEMINI_TASK_ACP_ACCOUNT_CONFIG` | `~/Library/Application Support/com.google.GeminiMacOS/account_config` | Override account config path (active alias is protobuf field 4). |
| `GEMINI_TASK_ACP_PLIST` | `~/Library/Preferences/com.google.GeminiMacOS.plist` | Override plist containing associated-folder bookmarks. |
| `GEMINI_TASK_ACP_GC_MIN_AGE` | `3600` | Default minimum age in seconds for `gc-chats` and `doctor` cleanup stats (closed chats bypass this default). Explicit `--older-than` covers all records using the later of update and closure. |
| `GEMINI_TASK_ACP_AX_LOCK_TIMEOUT` | `30` | Seconds to wait for the cross-process AX queue lock `<stateDir>/ax-ui.lock`. Finite positive values only. |
| `GEMINI_TASK_ACP_STALL_TIMEOUT` | 600 | Seconds of silence after the first assistant row. Active streaming tasks get three times this interval. Accepts positive finite seconds, including fractions, with a finite triple. Permission and user waits are excluded. |
| `GEMINI_TASK_ACP_TURN_TIMEOUT` | unlimited | Whole-turn timeout in seconds. Unset, non-numeric, or `<= 0` means no cap. |
| `GEMINI_TASK_ACP_ERROR_GRACE` | `15` | End the turn after an observation error persists this many seconds (`0` fails on first error). |
| `GEMINI_TASK_ACP_DB_SETTLE` | `2.0` | How long DB content must stay stable before flush (seconds). |
| `GEMINI_TASK_ACP_DB_COMPLETE_SETTLE` | `0.15` | Settle time (seconds) after proto reports complete/stopped. |
| `GEMINI_TASK_ACP_DELETE_ON_CLOSE_TIMEOUT` | `12` | Timeout in seconds for `session/close` AX deletion and DB confirmation (`1...30`). |
| `GEMINI_TASK_ACP_IMAGE_AX_EXPORT` | on | Internal toggle used by tests for verifiable image-export coordination. Live `Gemini.app` original-image `Copy image` is disabled before `Copy` due to lack of independent byte-source proof ([`docs/decisions.md` §16](docs/decisions.md)); this toggle does not re-enable unverified Live clipboard copying (and P0.7 live host behavior remains unverified). |
| `GEMINI_TASK_ACP_DECODE_F13_CONSENT` | on | Internal toggle used by tests for `f13` consent decoding. |
| `GEMINI_TASK_ACP_UNRESOLVED_CONSENT_GRACE` | `4.0` | Internal grace timeout (seconds) used by tests for unresolved consent cards. |
| `GEMINI_TASK_ACP_PERMISSION_CONVERGENCE_TIMEOUT` | `12.0` | Timeout (seconds) for post-click convergence on host-level denies and unexpected secondary dialogs (non-negative finite values). |
| `GEMINI_TASK_ACP_ALLOW_PERMISSION_CONVERGENCE_TIMEOUT` | `45.0` | Timeout (seconds) for post-click convergence on normal allow/deny clicks and expected folder sheets (non-negative finite values). |
| `GEMINI_TASK_ACP_NO_USER_ROW_TIMEOUT` | `45.0` | Timeout (seconds) while waiting for a new user row to appear in the DB after submission (positive finite values). |
| `GEMINI_TASK_ACP_BIN` | Bundled `vendor/gemini-task-acp` | Override the binary path launched by the npm wrapper script (for example, `.build/gemini-task-acp`). |
| `GEMINI_TASK_ACP_OPEN_BIN` | `/usr/bin/open` | Test override for the macOS `open` binary used by `setup`. |
| `GEMINI_TASK_ACP_TEST_BINARY` | `.build/gemini-task-acp` | Override binary path used by `scripts/test_acp_mock.py`. |
| `GEMINI_TASK_ACP_VERSION_OVERRIDE` | empty | Build/test version override. |
| `GEMINI_TASK_ACP_CODESIGN_IDENTITY` | empty | Signing identity name read by `scripts/codesign-local.sh`. |
| `CODESIGN_IDENTITY` | empty | `Makefile` signing identity (takes precedence over `GEMINI_TASK_ACP_CODESIGN_IDENTITY`). |
| `GEMINI_TASK_ACP_MACOS_TARGET` | `14.0` | Deployment target override in `scripts/build-release.sh`. |
| `E2E_*` | unset | Live E2E harness plumbing variables (see `scripts/live_e2e/`). |

## Release Maintenance

Maintainers do not edit `Product.version` by hand when releasing. `scripts/build-release.sh` copies the sources to a temporary directory, rewrites the version there, and then compiles, without modifying `Sources/` or writing into `.build/`:

```sh
scripts/build-release.sh --version <semver> [--arch arm64|x86_64|universal] \
  [--out-dir dist] [--sign-identity <id>] [--keychain <path>] [--dry-run]
```

The defaults are `--arch universal` and `--out-dir dist`. `GEMINI_TASK_ACP_MACOS_TARGET` overrides the deployment target (default `14.0`). When `--sign-identity` is not passed, the script performs an ad-hoc signature after `lipo` and attaches a unified identifier (`com.github.carleft.gemini-task-acp`). The artifacts are `dist/gemini-task-acp-v<version>-darwin-<arch>.tar.gz` and a matching `.sha256`; the archive contains `gemini-task-acp` and `LICENSE`.

`scripts/render-packaging.py --version <semver> --binary <path> --out <dir>` verifies that `--binary` is a signed `arm64` + `x86_64` Mach-O and renders a **self-contained** npm package (copying `--binary` to `vendor/gemini-task-acp` with mode `0755`, plus the root `LICENSE` and `README.md`, with no `postinstall`). Maintainers release via `npx strict-git-repo release patch|minor|major`; GitHub Actions ([`.github/workflows/release.yml`](.github/workflows/release.yml)) runs the tests on the resulting `v*` tag or a manual `workflow_dispatch`, builds the universal archive, extracts the binary to pass to `render-packaging.py`, and publishes a GitHub Release. Signing and notarization are optional secrets; if absent, an ad-hoc-signed Release is still published with the corresponding steps skipped. npm publishing uses GitHub Actions OIDC Trusted Publishing (no secret required) after configuring a trusted publisher on npmjs.com for `carleft/gemini-task-acp` with workflow filename `release.yml`:

- Signing (optional): `APPLE_DEVELOPER_ID_CERT_P12`, `APPLE_DEVELOPER_ID_CERT_PASSWORD`, and optionally `APPLE_SIGNING_IDENTITY`
- Notarization (optional): `APPLE_NOTARY_KEY` + `APPLE_NOTARY_KEY_ID` + `APPLE_NOTARY_ISSUER_ID`, or `APPLE_NOTARY_APPLE_ID` + `APPLE_NOTARY_PASSWORD` + `APPLE_NOTARY_TEAM_ID`
- npm: published self-contained via OIDC Trusted Publishing; stable releases use `latest`, and SemVer prereleases use the `next` dist-tag. The workflow grants `id-token: write` and upgrades npm to a Trusted-Publishing-capable version
