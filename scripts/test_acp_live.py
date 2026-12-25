#!/usr/bin/env python3
"""Live ACP v1 end-to-end harness for gemini-task-acp.

Stdlib only. Runs six serial golden cases (T1..T6) against a live
`gemini-task-acp` binary, or against the built-in hermetic mock ACP server
when invoked with `--self-test`.

Implementation lives in the `scripts/live_e2e/` package; this file is the
executable CLI entrypoint and backwards-compatible facade.

Artifacts are written under:
  <log-root>/<yyyyMMdd-HHmmss>-<runId>/
    run.log
    rpc-trace.jsonl
    stderr.log
    summary.json
    replay-trace.json
    turn-logs/
"""

from __future__ import annotations

import sys
from pathlib import Path

_SCRIPTS_DIR = str(Path(__file__).resolve().parent)
if _SCRIPTS_DIR not in sys.path:
    sys.path.insert(0, _SCRIPTS_DIR)

from live_e2e import *  # noqa: F401,F403,E402
from live_e2e.cli import build_parser, main  # noqa: F401,E402

if __name__ == "__main__":
    sys.exit(main())
