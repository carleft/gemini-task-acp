---
name: Bug report
about: Report a reproducible bug in gemini-task-acp
title: "[Bug]: "
labels: bug
assignees: ""
---

> **PRIVACY WARNING — Read before submitting:**
> - **Never paste chat content, prompts, or decrypted replies** into a public issue.
> - **Do not enable `TurnTrace` content logging** (`GEMINI_TASK_ACP_TRACE_CONTENT=1` or `trace-content.enabled`) for logs you share here.
> - **Use `gemini-task-acp bugreport`** (which automatically excludes traces, `sessions.json`, media, Keychain secrets, and chat plaintext, and redacts your username/paths).
> - **Security vulnerabilities** must be reported privately per [`SECURITY.md`](https://github.com/carleft/gemini-task-acp/blob/main/SECURITY.md), not in public issues.

## Description

<!-- What happened, and what did you expect to happen? -->

## Steps to Reproduce

1.
2.
3.

## Diagnostic Bundle (Recommended)

Run the command below and drag-and-drop the generated `.zip` file here (this is an internal diagnostic-bundle command; add `--check-decrypt` only if the issue involves missing/empty replies or protobuf drift):

```sh
gemini-task-acp bugreport
```

<!-- If you prefer not to attach a zip, run `gemini-task-acp bugreport --dir` and paste its redacted `doctor.json` (note: raw `gemini-task-acp doctor --json` is NOT redacted). `gemini-task-acp doctor` is strictly read-only and does not accept `--check-decrypt` or `--bundle`. -->

## Client Info

- Client (e.g., T3 Code, Zed, Neovim) and version:
- Installed via (`npm i -g`, `npx`, local build):
