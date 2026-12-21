# Security Policy

## Privacy When Filing Issues

- **Do not paste chat content, prompts, or decrypted replies** in public issues or pull requests.
- **Do not enable `TurnTrace` content logging** (`GEMINI_TASK_ACP_TRACE_CONTENT=1` or `trace-content.enabled`) when capturing logs to share publicly. Default `last-turn.log` and `doctor` / `doctor --check-decrypt` output metadata only, with no decrypted message text.
- Redact local usernames, workspace paths, tokens, and Keychain details before posting diagnostics.

## Reporting a Vulnerability

If you discover a security vulnerability (for example, unintended Keychain key access, local privilege escalation, command injection, or data leakage in logs), **do not open a public GitHub issue**.

Instead, report it privately through GitHub Security Advisories on this repository (**Security** → **Advisories** → **Report a vulnerability**). If that option is not yet available, do not post vulnerability details in a public issue; contact the maintainer privately through GitHub until the private reporting channel is enabled. Include:

- A brief description of the issue and affected component.
- Steps to reproduce or a minimal proof of concept.
- Your macOS version and `gemini-task-acp --version` output.

You can expect an initial response acknowledging receipt and a plan for remediation.
