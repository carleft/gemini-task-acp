## Summary

<!-- Briefly describe what changed and why. -->

## Tests Run

- [ ] `make test` (includes uncommitted edits in your working tree)
- [ ] `bash scripts/ci.sh` on macOS for **committed HEAD** (archive snapshot; same as CI)
- [ ] `python3 scripts/render-packaging.py --self-test`
- [ ] Live E2E on a Mac with `Gemini.app` when behavior/runtime changed (mock Node wrapper tests are not a substitute)
- [ ] Other (please specify):

## Privacy & Safety Checklist

- [ ] No chat content, prompts, or decrypted replies are included in this PR, tests, or fixtures.
- [ ] No `TurnTrace` content logs, secrets, tokens, personal local paths, or Keychain data are included.
- [ ] Relevant documentation (`README.md`, `README.zh-CN.md`, `docs/`) is updated if user-facing behavior or configuration changed.
