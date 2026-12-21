# Contributing to gemini-task-acp

Contributions are welcome. `gemini-task-acp` is a zero-dependency Swift macOS binary compiled directly with `swiftc`.

## Local Development

Requirements: macOS 14+ with Xcode Command Line Tools (`swiftc`), Python 3, and Node.js 18+.

```sh
# Build .build/gemini-task-acp
make

# Run Swift unit tests and mock ACP protocol tests (CI-safe; does not touch Gemini.app or Keychain)
make test

# Run packaging template and wrapper self-tests
python3 scripts/render-packaging.py --self-test
```

## Git & Commit Conventions

- Branch off `main` (`git switch -c feat/<short-name>` or `fix/<short-name>`); do not commit directly to `main`.
- Use [Conventional Commits](https://www.conventionalcommits.org/): `<type>(<scope>): <summary>` (for example, `feat(packaging): ...`, `fix(driver): ...`, `docs: ...`).
- **Do not edit version fields by hand** (such as `Product.version` or `package.json`) and **do not create or move `v*` tags**. Release versioning and tagging are maintainer actions via `npx strict-git-repo release patch|minor|major`; the release workflow builds and publishes the resulting `v*` tag.
- Do not bypass repository git hooks (`--no-verify`).

## Pull Requests

- Keep changes focused and include unit tests for behavioral changes.
- Verify `make test` and `python3 scripts/render-packaging.py --self-test` pass before opening a PR.
- Avoid committing personal paths, local machine identifiers, or real chat/Keychain data in tests or fixtures.
