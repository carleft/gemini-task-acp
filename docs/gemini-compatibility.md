# Gemini.app compatibility matrix

Live compatibility of `gemini-task-acp` with installed `Gemini.app` versions and **actual UI language**. Append new rows by version, verified UI language, and run batch. Do not overwrite historical cells.

This matrix records **live** send, streaming, permission, cancel, and model-switch results. Catalog scans, `GeminiCompatibilityBaseline` version ranges, bilingual unit tests, `make test`, ACP mock, and `scripts/test_acp_live.py --self-test` are **not** live evidence and must never fill a cell as passed.

## Current matrix

A blank cell is invalid. Do not treat an app-preference language override as the live UI language.

| Gemini.app | UI | 发送 | 流式回复 | 授权 | 取消 | 模型切换 |
| --- | --- | --- | --- | --- | --- | --- |
| `1.159.5.1849` | `en` | 通过 | 通过 | 未测 | 通过 | 通过 |
| `1.159.5.1849` | `zh-Hans` | 未测 | 未测 | 未测 | 未测 | 未测 |
| `1.159.4.1815` | `en` | 未测 | 未测 | 未测 | 未测 | 未测 |
| `1.159.4.1815` | `zh-Hans` | 未测 | 未测 | 未测 | 未测 | 未测 |

Allowed cell values: `未测`, `通过`, `失败`. Every `通过` or `失败` must cite a recorded live run (see [Recording rules](#recording-rules)). `未测` stays until that operation is actually exercised on that version and **verified** UI language.

The `1.159.5.1849` × `en` cells above cite [Live run 2026-12-26](#live-run-2026-12-26-english). 授权 stays `未测` because T5 completed a tool call without a permission card.

## Historical matrix (pre-live, 2026-12-26)

Initial cells were all `未测`. The `en` row was labeled from the app preference override only.

| Gemini.app | UI | 发送 | 流式回复 | 授权 | 取消 | 模型切换 |
| --- | --- | --- | --- | --- | --- | --- |
| `1.159.5.1849` | `en`（应用覆盖，未现场确认） | 未测 | 未测 | 未测 | 未测 | 未测 |
| `1.159.5.1849` | `zh-Hans` | 未测 | 未测 | 未测 | 未测 | 未测 |
| `1.159.4.1815` | `en` | 未测 | 未测 | 未测 | 未测 | 未测 |
| `1.159.4.1815` | `zh-Hans` | 未测 | 未测 | 未测 | 未测 | 未测 |

## Environment observation (2026-12-26)

Read-only observation before the approved live run. This did **not** send prompts, switch UI language, or downgrade Gemini.

| Field | Observed |
| --- | --- |
| Date | 2026-12-26 |
| Installed `Gemini.app` | `1.159.5.1849` |
| macOS | `26.7.5` |
| System language | `zh-Hans-CN` |
| App preference override | `en` |
| Live UI language | later confirmed on screen during the English live run (see below) |

`1.159.4.1815` is the previous catalog baseline (`docs/gemini-ui-catalog.md`). Catalog and schema notes for that version are **not** operation-pass evidence for this matrix.

## Live run 2026-12-26 (English)

Approved English-only live E2E after `make restart`. UI language was **not** switched. `zh-Hans` and `1.159.4.1815` were not exercised.

| Field | Recorded |
| --- | --- |
| Date | 2026-12-26 |
| macOS | `26.7.5` |
| Bridge | `v0.4.0 + uncommitted fix/post-row-reliability` (HEAD `33abd08`, optimized `.build/gemini-task-acp` rebuilt by `make restart`) |
| Restart | `make restart` exit 0; T3 Gemini Task ACP probe `Success` |
| Model | Live E2E default `Neon`; model-switch `Neon → Helium → Neon` |
| UI language | **Verified `en`**. Basis: live AX labels `New chat`, `Assign a task` / `What’s next?`, `Search`, `Library`, `Neon, Choose model` / `Helium, Choose model`; `AXPreferredLanguage=en`; `doctor --json` `geminiUILanguage=en` with source `ax`. Preference override alone was not used as the language basis. |
| Run identity | T1–T6 run `1a09e9` (`python3 scripts/test_acp_live.py --strict-permission --strict-cancel-mid-answer`); model-switch run `modelsw-3ee35f` |
| Content | No raw traces, prompts, decrypted replies, chat titles, or Keychain material recorded here |

| Operation | Result | Reason |
| --- | --- | --- |
| 发送 | 通过 | T1 `end_turn` and T3 follow-up on the bound session both passed |
| 流式回复 | 通过 | T2 observed 7 incremental answer chunks; T4 observed 5 incremental answer chunks plus thought chunks |
| 授权 | 未测 | T5 ran a sandbox tool (`permissionCount=0`); no `session/request_permission` card appeared, so `--strict-permission` failed the harness case. Cell stays `未测` per operation mapping |
| 取消 | 通过 | T6 cancelled mid-answer (`cancelPhase=mid_answer`), then a new session recovered with `end_turn` |
| 模型切换 | 通过 | Independent check: `Neon → Helium`, post-send AX `Helium, Choose model`, restore `Neon`, post-send AX `Neon, Choose model` |

Harness totals for run `1a09e9`: T1–T4 and T6 passed; T5 failed strict permission because no card appeared. That T5 harness failure is recorded as 授权 `未测`, not `通过`.

## What does not count as live evidence

Do **not** mark a cell `通过` from any of the following:

- Older catalog AX scans or bilingual copy tables
- `GeminiCompatibilityBaseline` min/max “verified” ranges
- Swift unit tests, including bilingual catalog or locale tests
- `make test`, ACP mock (`scripts/test_acp_mock.py`), or live-harness `--self-test`
- A single `session/set_model` success without a later send and a read of the actual model name
- An inferred UI language from system locale or app preference alone

Without user confirmation, do not switch UI language, downgrade Gemini, or drive a real Gemini session just to fill this table.

## Operation mapping

Each operation maps to a specific live check. Partial harness success is not enough.

| Operation | Live verification |
| --- | --- |
| 发送 | Live E2E **T1** (short reply + fast settle) and **T3** (multi-turn follow-up). Both send and follow-up must complete on the bound session. |
| 流式回复 | Live E2E **T2** (rich Markdown streaming) and **T4** (thought streaming). The run must observe **incremental** updates, not only a final settled body. |
| 授权 | Live E2E **T5** (permission approval). A real permission prompt must appear and be completed. If no card appears, the cell stays `未测`. |
| 取消 | Live E2E **T6** (cancel and recover). Cancel **mid-stream**, then confirm a **new session** can recover and complete a later turn. |
| 模型切换 | Independent live check, not covered by T1–T6 alone: switch **A → B**, send after the switch, read the **actual** model name, then **restore** the original selection. A successful `set_model` by itself is not a pass. |

Run live cases serially with the existing harness, for example:

```sh
python3 scripts/test_acp_live.py --strict-permission --strict-cancel-mid-answer
```

Model switch A → B → restore is a separate live step after T1–T6. See [`CONTRIBUTING.md`](../CONTRIBUTING.md#live-e2e-scriptstest_acp_livepy) for harness prerequisites.

## Recording rules

For every future live E2E batch, append a run record and then update only the cells that the run actually exercised. Record:

| Field | What to write |
| --- | --- |
| Date | Calendar date of the live run |
| macOS | Host macOS version |
| Bridge | Commit and/or build identifier of `gemini-task-acp` |
| Model | Gemini model used for the run |
| UI language | **Verified** live UI language, plus the basis (on-screen AX/copy, not preference alone) |
| Run identity | Sanitized run ID and case list (T1–T6, model switch). No raw traces |
| Result | `通过` / `失败` / `未测` for each operation, with a brief reason |
| Content | Never commit raw traces, prompts, decrypted replies, chat titles, or Keychain material |

Keep historical rows. When a new Gemini version or a newly confirmed UI language is tested, add rows rather than rewriting older results.

## Risks

- Treating the app preference override (`en`) as confirmed live UI language.
- Copying a pass from one version or language onto another.
- Counting mock, catalog, or bilingual unit tests as live operation evidence.
- Marking 模型切换 `通过` after `set_model` without a post-send model-name check and restore.
- Marking 授权 `通过` when T5 completes a tool call without a permission card.

## Related docs

- [`gemini-ui-catalog.md`](gemini-ui-catalog.md): AX selectors and English/Chinese copy (control plane; not this matrix)
- [`gemini-db-schema.md`](gemini-db-schema.md): read-only `ChatInfo2.store` schema (data plane)
- [`architecture.md`](architecture.md): turn data flow and AX vs DB boundaries
