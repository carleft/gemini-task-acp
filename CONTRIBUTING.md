# Contributing to gemini-task-acp

Contributions are welcome. `gemini-task-acp` is a zero-dependency Swift macOS binary compiled directly with `swiftc`.

Before changing code, read [`AGENTS.md`](AGENTS.md) (project contract, layer DAG, design red lines), [`docs/README.md`](docs/README.md) (documentation index) and [`docs/architecture.md`](docs/architecture.md) (current architecture).

## Local Development

Requirements: macOS 14+ with Xcode Command Line Tools (`swiftc`), Python 3, and Node.js 18+.

```sh
# Build .build/gemini-task-acp
make

# Run local signing, layer DAG check, design-guard check, Swift unit tests and mock ACP protocol tests
# (CI-safe; does not touch Gemini.app or Keychain)
make test

# Run packaging template and wrapper self-tests
python3 scripts/render-packaging.py --self-test
```

`make test` runs, in order: local code signing (`scripts/codesign-local.sh`), `scripts/check_architecture_dag.py` (8-layer dependency allowlist), `scripts/check_design_guards.py` (read-only SQLite entry point, no network API, no bare `print(`, no T3 leakage outside `Adapters/`, default `delete-on-close=off`, zero third-party dependency manifests), the Swift unit tests, and `scripts/test_acp_mock.py`. New files must belong to an existing layer; reverse or cross-layer dependencies outside the DAG fail the check.

## Git & Commit Conventions

- Branch off `main` (`git switch -c feat/<short-name>` or `fix/<short-name>`); do not commit directly to `main`.
- Use [Conventional Commits](https://www.conventionalcommits.org/): `<type>(<scope>): <summary>` (for example, `feat(packaging): ...`, `fix(driver): ...`, `docs: ...`).
- **Do not edit version fields by hand** (such as `Product.version` or `package.json`) and **do not create or move `v*` tags**. Release versioning and tagging are maintainer actions via `npx strict-git-repo release patch|minor|major`; the release workflow builds and publishes the resulting `v*` tag.
- Do not bypass repository git hooks (`--no-verify`).

## Pull Requests

- Keep changes focused and include unit tests for behavioral changes.
- Verify `make test` and `python3 scripts/render-packaging.py --self-test` pass before opening a PR.
- Avoid committing personal paths, local machine identifiers, or real chat/Keychain data in tests or fixtures.

## Maintainer / Debugging Commands

The following commands and flags are intentionally hidden from end-user `--help` and `README.md`, but remain available for development, testing, and compatibility:

| Invocation | Purpose |
| --- | --- |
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

## Release Maintenance

Maintainers do not edit `Product.version` by hand when releasing. `scripts/build-release.sh` copies the sources to a temporary directory, rewrites the version there, and then compiles, without modifying `Sources/` or writing into `.build/`:

```sh
scripts/build-release.sh --version <semver> [--arch arm64|x86_64|universal] \
  [--out-dir dist] [--sign-identity <id>] [--keychain <path>] [--dry-run]
```

The defaults are `--arch universal` and `--out-dir dist`. `GEMINI_TASK_ACP_MACOS_TARGET` overrides the deployment target (default `14.0`). When `--sign-identity` is not passed, the script performs an ad-hoc signature after `lipo` and attaches a unified identifier (`com.github.carleft.gemini-task-acp`). The artifacts are `dist/gemini-task-acp-v<version>-darwin-<arch>.tar.gz` and a matching `.sha256`; the archive contains `gemini-task-acp` and `LICENSE`.

`scripts/render-packaging.py --version <semver> --sha256 <digest> --binary <path> --out <dir>` verifies that `--binary` is a signed `arm64` + `x86_64` Mach-O and renders a **self-contained** npm package (copying `--binary` to `vendor/gemini-task-acp` with mode `0755`, plus the root `LICENSE` and `README.md`, with no `postinstall`) and a Homebrew formula. Maintainers release via `npx strict-git-repo release patch|minor|major`; GitHub Actions ([`.github/workflows/release.yml`](.github/workflows/release.yml)) runs the tests on the resulting `v*` tag or a manual `workflow_dispatch`, builds the universal archive, extracts the binary to pass to `render-packaging.py`, and publishes a GitHub Release. Signing, notarization, npm, and the Homebrew tap are all optional secrets; if absent, an ad-hoc-signed Release is still published with the corresponding steps skipped:

- Signing (optional): `APPLE_DEVELOPER_ID_CERT_P12`, `APPLE_DEVELOPER_ID_CERT_PASSWORD`, and optionally `APPLE_SIGNING_IDENTITY`
- Notarization (optional): `APPLE_NOTARY_KEY` + `APPLE_NOTARY_KEY_ID` + `APPLE_NOTARY_ISSUER_ID`, or `APPLE_NOTARY_APPLE_ID` + `APPLE_NOTARY_PASSWORD` + `APPLE_NOTARY_TEAM_ID`
- npm: `NPM_TOKEN`. Published self-contained; stable releases use `latest`, and SemVer prereleases use the `next` dist-tag
- Homebrew: `HOMEBREW_TAP_TOKEN` and `HOMEBREW_TAP_REPO`. Requires public GitHub Release assets for `brew` to download; only stable versions push the formula, while the rendered `gemini-task-acp.rb` is always uploaded as a Release asset
