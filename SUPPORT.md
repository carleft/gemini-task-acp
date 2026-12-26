# Support

Need help with `gemini-task-acp`? Here is where to look first:

1. **Documentation:** Start with [`README.md`](README.md) (or [`README.zh-CN.md`](README.zh-CN.md)), the [documentation index](docs/README.md), and [`docs/configuration.md`](docs/configuration.md).
2. **Local diagnostics:** Run `gemini-task-acp doctor` (strictly read-only) to check Accessibility (shell + last ACP-host snapshot), non-interactive Keychain state, `Gemini.app`, sign-in state, lock/display status, and local database readability. If Keychain is not authorized, re-run `gemini-task-acp setup` (alias: `setup t3`) from an interactive terminal.
3. **Bug reports and questions:** Open a GitHub issue on [`carleft/gemini-task-acp`](https://github.com/carleft/gemini-task-acp/issues) using the appropriate issue template.
   - **Privacy warning:** Never paste chat content, prompts, or decrypted replies in public issues. Do not enable `TurnTrace` content logging (`GEMINI_TASK_ACP_TRACE_CONTENT=1` or `trace-content.enabled`) for logs you share publicly. Redact local usernames, paths, tokens, and Keychain details.
4. **Security vulnerabilities:** Do **not** open a public issue. Follow [`SECURITY.md`](SECURITY.md) to report vulnerabilities privately via GitHub Security Advisories.
