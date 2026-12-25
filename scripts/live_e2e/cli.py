"""CLI argument parser and top-level entrypoint for the live ACP E2E harness."""

from __future__ import annotations

import argparse
import json
import secrets
import sys
from pathlib import Path
from typing import Any, Optional

from .cases import run_suite
from .client import CaseRecorder
from .context import DEFAULT_BINARY, DEFAULT_LOG_ROOT, RunContext
from .mock_server import run_mock_server
from .runner import (
    build_env,
    build_summary,
    cleanup_sandbox,
    parse_cases,
    preflight_failure_message,
    print_human_summary,
    run_preflight,
    write_artifacts,
)
from .self_test import run_self_test

def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="test_acp_live.py",
        description="Live ACP v1 E2E harness for gemini-task-acp (stdlib only).",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "Cases:\n"
            "  T1 short_fast_settle       Short reply, DB TurnLog invariants\n"
            "  T2 rich_markdown_streaming Markdown, fences, no duplicated marker\n"
            "  T3 multi_turn_followup     Same session, keyword recall, no old-reply replay\n"
            "  T4 thought_stream          Reasoning + thought chunks not duplicated in answer\n"
            "  T5 permission_approval     Run sandbox shell command; allow_once reverse permission\n"
            "  T6 cancel_and_recover      Cancel mid-answer stream, then recover in a new session\n\n"
            "Artifacts (under --log-root/<timestamp>-<runId>/):\n"
            "  run.log, rpc-trace.jsonl, stderr.log, summary.json, replay-trace.json, turn-logs/\n"
        ),
    )
    parser.add_argument(
        "--binary",
        default=str(DEFAULT_BINARY),
        help="path to gemini-task-acp binary (default: <repo>/.build/gemini-task-acp)",
    )
    parser.add_argument(
        "--cases",
        default="all",
        help="all or comma-separated subset of T1,T2,T3,T4,T5,T6",
    )
    parser.add_argument(
        "--model",
        default=None,
        help="optional model name (passed via session/new and session/set_model)",
    )
    parser.add_argument(
        "--log-root",
        default=str(DEFAULT_LOG_ROOT),
        help="artifact root directory (default: /tmp/gemini-acp-e2e)",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=120.0,
        help="per-turn timeout in seconds (default: 120)",
    )
    parser.add_argument(
        "--skip-preflight",
        action="store_true",
        help="skip binary, Gemini.app, and doctor --check-decrypt preflight",
    )
    parser.add_argument(
        "--keep-sandbox",
        action="store_true",
        help="keep /tmp/gemini-acp-e2e-sandbox-<runId> after the run",
    )
    parser.add_argument(
        "--strict-permission",
        action="store_true",
        help="T5 requires at least one session/request_permission reverse request",
    )
    parser.add_argument(
        "--strict-cancel-mid-answer",
        action="store_true",
        help="T6 requires session/cancel to be sent after answer streaming has started",
    )
    parser.add_argument(
        "--cwd",
        default=None,
        help="optional session cwd (default: sandbox dir; all workspaces allowed)",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="hermetic self-test against the internal mock ACP server",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="print final JSON summary to stdout",
    )
    parser.add_argument(
        "--_mock-server",
        dest="mock_server",
        action="store_true",
        help=argparse.SUPPRESS,
    )
    return parser


def main(argv: Optional[list[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.mock_server:
        run_mock_server()
        return 0
    if args.timeout <= 0:
        print("error: --timeout must be > 0", file=sys.stderr)
        return 2
    if args.self_test:
        return run_self_test(args)
    try:
        case_ids = parse_cases(args.cases)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    run_id = secrets.token_hex(3)
    binary_path = Path(args.binary).expanduser()
    binary_label = str(binary_path.resolve()) if binary_path.exists() else str(binary_path)
    ctx = RunContext(
        Path(args.log_root).expanduser(),
        run_id,
        binary_label,
        args.model,
        args.timeout,
        args.keep_sandbox,
        args.strict_permission,
        args.strict_cancel_mid_answer,
        args.cwd,
    )
    preflight: dict[str, Any] = {"skipped": True, "ok": False}
    results: list[CaseRecorder] = []
    try:
        ctx.progress(
            f"RUN {run_id} binary={binary_label} cases={','.join(case_ids)} logDir={ctx.run_dir}"
        )
        if args.skip_preflight:
            preflight = {"skipped": True, "ok": True}
            ctx.log("PREFLIGHT skipped via --skip-preflight")
        else:
            preflight = run_preflight(ctx, binary_path)
        if not preflight.get("ok"):
            ctx.progress("PREFLIGHT FAILED: " + str(preflight.get("error")))
            summary = build_summary(ctx, [], preflight)
            write_artifacts(ctx, [], summary)
            print(preflight_failure_message(preflight), file=sys.stderr)
            if args.json:
                print(json.dumps(summary, ensure_ascii=False, indent=2))
            return 2

        env = build_env(ctx)
        command = [str(binary_path)]
        results = run_suite(ctx, command, env, case_ids)
        summary = build_summary(ctx, results, preflight)
        write_artifacts(ctx, results, summary)
        if args.json:
            print(json.dumps(summary, ensure_ascii=False, indent=2))
        else:
            print_human_summary(summary)
        return 0 if summary["failed"] == 0 else 1
    except Exception as exc:
        ctx.log(f"FATAL {type(exc).__name__}: {exc}")
        try:
            summary = build_summary(ctx, results, preflight)
            summary["fatalError"] = f"{type(exc).__name__}: {exc}"
            write_artifacts(ctx, results, summary)
        except Exception as summary_exc:
            ctx.log(f"FATAL summary write failed: {summary_exc}")
        print(f"fatal: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 1
    finally:
        cleanup_sandbox(ctx)
        ctx.close()
