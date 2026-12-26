# Documentation Index

This directory holds the long-lived documentation that maintainers and contributors need. The project contract and contribution process live in the repository root:

- [`AGENTS.md`](../AGENTS.md): project scope, 8-layer dependency DAG, design red lines, where changes go, and pre-delivery verification.
- [`CONTRIBUTING.md`](../CONTRIBUTING.md): local development, commit conventions, PR requirements, and release maintenance.

## Setup and troubleshooting

- [English setup guide](setup.md)
- [简体中文手动接入与权限排查](setup.zh-CN.md)

## Maintainer Documentation

| Document | Content | When to read |
| --- | --- | --- |
| [`ci.md`](ci.md) | Daily macOS checks, owner trust, launchd and recovery | When changing CI or investigating a missing status |
| [`configuration.md`](configuration.md) | Full environment variable reference, T3 adapter detection, and defaults | When tuning timeouts, deletion policies, logging/tracing, paths, or local signing |
| [`architecture.md`](architecture.md) | Current architecture: 8-layer responsibilities, turn data flow, concurrency and error handling, log boundaries, session close/deletion, and key invariants | When first changing code, adjusting layering, or debugging turn issues |
| [`decisions.md`](decisions.md) | Record of key design decisions and trade-offs (why it is designed this way) | When you want to change existing behavior or question a constraint |
| [`gemini-db-schema.md`](gemini-db-schema.md) | `ChatInfo2.store` schema, protobuf fields, and decryption basis | When modifying `Storage/`, decryption, field mapping, or adapting to a Gemini upgrade |
| [`gemini-ui-catalog.md`](gemini-ui-catalog.md) | Gemini.app AX controls, English/Chinese copy, and selector catalog | When modifying `Driver/GeminiUICatalog.swift` or UI matching logic |
| [`gemini-compatibility.md`](gemini-compatibility.md) | Live Gemini.app version × UI language × operation matrix, recording rules, and what counts as live evidence | When recording Live E2E results or judging whether a Gemini version/language is actually verified |

## README Visual Assets (`docs/assets/`)

All README images live under `docs/assets/` and are referenced via GitHub raw URLs so they render on both GitHub and npm.

| Asset | Purpose | Maintenance note |
| --- | --- | --- |
| `hero.jpg` | Top-of-README hero shared by English and Simplified Chinese, showing `gemini-task-acp` bridging `Gemini.app` alongside other ACP providers (Codex, Claude, Antigravity) in T3 Code and other clients | One shared `1344×756` image referenced by both READMEs; regenerate from the master artwork when the overview changes |
| `t3-setup-flow-en.png` / `t3-setup-flow.png` | Sanitized real T3 Code `0.1.17` three-step `Local ACP command` setup screenshots (`Executable`, `Arguments` / `Variables`, `Label` & `Instance ID`) | Re-shoot and re-composite both languages whenever T3 Code form labels or recommended defaults change; keep device names blurred and the cursor hidden |
| `architecture.svg` / `architecture.zh-CN.svg` | Local architecture diagram covering the ACP stdio boundary, AX control plane, and read-only DB data plane | Keep English and Chinese layouts and technical labels strictly synchronized; update when layer boundaries, locking, or storage/control paths change |

## Reading Order

1. New contributors: `AGENTS.md` → `docs/architecture.md` → `CONTRIBUTING.md`.
2. Changing the data plane: `docs/gemini-db-schema.md` → `docs/decisions.md`.
3. Changing the control plane: `docs/gemini-ui-catalog.md` → `docs/decisions.md`.
4. Recording live Gemini compatibility: `docs/gemini-compatibility.md` after a Live E2E run.

When docs and code disagree, the code and the `make test` guard results are authoritative; fix the docs accordingly.
