# Documentation Index

This directory holds the long-lived documentation that maintainers and contributors need. The project contract and contribution process live in the repository root:

- [`AGENTS.md`](../AGENTS.md): project scope, 8-layer dependency DAG, design red lines, where changes go, and pre-delivery verification.
- [`CONTRIBUTING.md`](../CONTRIBUTING.md): local development, commit conventions, PR requirements, and release maintenance.

## Maintainer Documentation

| Document | Content | When to read |
| --- | --- | --- |
| [`configuration.md`](configuration.md) | Full environment variable reference, T3 adapter detection, and defaults | When tuning timeouts, deletion policies, logging/tracing, paths, or local signing |
| [`architecture.md`](architecture.md) | Current architecture: 8-layer responsibilities, turn data flow, concurrency and error handling, log boundaries, session close/deletion, and key invariants | When first changing code, adjusting layering, or debugging turn issues |
| [`decisions.md`](decisions.md) | Record of key design decisions and trade-offs (why it is designed this way) | When you want to change existing behavior or question a constraint |
| [`gemini-db-schema.md`](gemini-db-schema.md) | `ChatInfo2.store` schema, protobuf fields, and decryption basis | When modifying `Storage/`, decryption, field mapping, or adapting to a Gemini upgrade |
| [`gemini-ui-catalog.md`](gemini-ui-catalog.md) | Gemini.app AX controls, English/Chinese copy, and selector catalog | When modifying `Driver/GeminiUICatalog.swift` or UI matching logic |

## Reading Order

1. New contributors: `AGENTS.md` → `docs/architecture.md` → `CONTRIBUTING.md`.
2. Changing the data plane: `docs/gemini-db-schema.md` → `docs/decisions.md`.
3. Changing the control plane: `docs/gemini-ui-catalog.md` → `docs/decisions.md`.

When docs and code disagree, the code and the `make test` guard results are authoritative; fix the docs accordingly.
