"""Subprocess env construction, preflight checks, artifact writing, and summaries."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import time
from pathlib import Path
from typing import Any, Optional

from .client import CaseRecorder
from .context import CASE_ORDER, RunContext, atomic_write_text, decode_bytes, elapsed_ms

def build_env(ctx: RunContext) -> dict[str, str]:
    env = os.environ.copy()
    for key in list(env):
        if key.startswith("T3CODE_"):
            env.pop(key, None)
    for key in (
        "GEMINI_TASK_ACP_BRIDGE_LOG",
        "GEMINI_TASK_ACP_LOG",
        "GEMINI_TASK_ACP_LOG_DIR",
        "GEMINI_TASK_ACP_STATE_DIR",
        "GEMINI_TASK_ACP_TURN_TIMEOUT",
        "GEMINI_TASK_ACP_TRACE_CONTENT",
        "GEMINI_TASK_ACP_TRACE_DIR",
    ):
        env.pop(key, None)
    env["GEMINI_TASK_ACP_LOG_DIR"] = str(ctx.turn_log_dir)
    env["GEMINI_TASK_ACP_LOG"] = str(ctx.turn_log_dir / "last-turn.log")
    env["GEMINI_TASK_ACP_STATE_DIR"] = str(ctx.state_dir)
    env["GEMINI_TASK_ACP_TRACE_CONTENT"] = "1"
    env["GEMINI_TASK_ACP_TRACE_DIR"] = str(ctx.trace_dir)
    return env


def doctor_subprocess_env() -> dict[str, str]:
    env = os.environ.copy()
    env["GEMINI_TASK_ACP_KEYCHAIN_INTERACTION"] = "0"
    return env


def run_doctor_cmd(ctx: RunContext, cmd: list[str], timeout: float) -> dict[str, Any]:
    t0 = time.monotonic()
    ctx.log(f"PREFLIGHT RUN {' '.join(cmd)}")
    try:
        cp = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=timeout,
            env=doctor_subprocess_env(),
        )
        doc = {
            "command": cmd,
            "exitCode": cp.returncode,
            "timedOut": False,
            "stdout": cp.stdout,
            "stderr": cp.stderr,
            "durationMs": elapsed_ms(t0),
        }
    except subprocess.TimeoutExpired as exc:
        doc = {
            "command": cmd,
            "exitCode": None,
            "timedOut": True,
            "stdout": decode_bytes(exc.stdout),
            "stderr": decode_bytes(exc.stderr),
            "durationMs": elapsed_ms(t0),
        }
    except Exception as exc:
        doc = {
            "command": cmd,
            "exitCode": None,
            "timedOut": False,
            "stdout": "",
            "stderr": f"{type(exc).__name__}: {exc}",
            "durationMs": elapsed_ms(t0),
        }
    ctx.log(
        f"PREFLIGHT doctor exit={doc['exitCode']} timedOut={doc['timedOut']} "
        f"durationMs={doc['durationMs']}"
    )
    if doc["stdout"]:
        ctx.log("PREFLIGHT doctor stdout:\n" + doc["stdout"].rstrip())
    if doc["stderr"]:
        ctx.log("PREFLIGHT doctor stderr:\n" + doc["stderr"].rstrip())
    return doc


def run_preflight(ctx: RunContext, binary: Path) -> dict[str, Any]:
    result: dict[str, Any] = {
        "skipped": False,
        "ok": False,
        "binaryExists": False,
        "binaryExecutable": False,
        "geminiRunning": False,
        "doctor": None,
    }
    ctx.progress(f"PREFLIGHT binary={binary}")
    exists = binary.is_file()
    executable = exists and os.access(binary, os.X_OK)
    result["binaryExists"] = exists
    result["binaryExecutable"] = executable
    if not executable:
        result["error"] = f"binary missing or not executable: {binary}"
        return result

    try:
        pg = subprocess.run(
            ["pgrep", "-x", "Gemini"],
            capture_output=True,
            text=True,
            timeout=5,
        )
        running = pg.returncode == 0
        result["geminiRunning"] = running
        ctx.log(
            f"PREFLIGHT pgrep -x Gemini exit={pg.returncode} stdout={pg.stdout.strip()!r} "
            f"stderr={pg.stderr.strip()!r}"
        )
    except Exception as exc:
        running = False
        result["geminiRunning"] = False
        ctx.log(f"PREFLIGHT pgrep error: {type(exc).__name__}: {exc}")
    if not running:
        result["error"] = "Gemini.app is not running (pgrep -x Gemini failed)"
        return result

    doc = run_doctor_cmd(
        ctx,
        [str(binary), "doctor", "--json"],
        timeout=15.0,
    )
    result["doctor"] = doc
    if doc["exitCode"] != 0 or doc["timedOut"]:
        result["error"] = (
            f"doctor --json failed (exit={doc['exitCode']}, timedOut={doc['timedOut']})"
        )
        return result
    try:
        report = json.loads(doc["stdout"] or "")
    except Exception as exc:
        result["error"] = f"doctor --json returned invalid JSON ({exc})"
        return result
    if not isinstance(report, dict):
        result["error"] = "doctor --json did not return a JSON object"
        return result
    result["doctorReport"] = report
    if report.get("ok") is not True or report.get("ready") is not True:
        failures: list[str] = []
        for flag_key, expected in (
            ("accessibilityTrusted", True),
            ("geminiInstalled", True),
            ("geminiRunning", True),
            ("mainWindow", True),
            ("screenLocked", False),
            ("displayAsleep", False),
            ("storeReadable", True),
        ):
            if report.get(flag_key) is not expected:
                failures.append(f"{flag_key}={report.get(flag_key)!r}")
        if report.get("geminiSignedIn") is False:
            failures.append("geminiSignedIn=False")
        keychain = report.get("keychain")
        if isinstance(keychain, dict) and keychain.get("state") != "authorized":
            failures.append(f"keychain.state={keychain.get('state')!r}")
        detail = ", ".join(failures) if failures else f"ok={report.get('ok')!r}, ready={report.get('ready')!r}"
        result["error"] = f"doctor readiness check failed ({detail})"
        return result
    keychain = report.get("keychain")
    if isinstance(keychain, dict) and keychain.get("state") != "authorized":
        result["error"] = (
            f"keychain not authorized (state={keychain.get('state')!r}); "
            "run `gemini-task-acp authorize-keychain --json` interactively or `gemini-task-acp setup`"
        )
        return result
    result["ok"] = True
    return result


def preflight_failure_message(result: dict[str, Any]) -> str:
    lines = ["Preflight failed; live tests were not started."]
    if not result.get("binaryExecutable"):
        lines.append(f"- Binary missing or not executable: {result.get('error')}")
    elif not result.get("geminiRunning"):
        lines.append(
            "- Gemini.app is not running. Launch /Applications/Gemini.app, sign in, then rerun."
        )
    else:
        doc = result.get("doctor") or {}
        if result.get("error"):
            lines.append(f"- {result.get('error')}")
        lines.append(
            f"- doctor --json exited {doc.get('exitCode')} "
            f"(timedOut={doc.get('timedOut')})."
        )
        if doc.get("stdout"):
            lines.append("  stdout: " + " | ".join(str(doc["stdout"]).strip().splitlines()[-4:]))
        if doc.get("stderr"):
            lines.append("  stderr: " + " | ".join(str(doc["stderr"]).strip().splitlines()[-4:]))
        lines.append(
            "- If macOS shows a Keychain prompt after a rebuild, grant the one-time "
            "'Always Allow' for 'Gemini Safe Storage' / 'Gemini Keys', then rerun. "
            "Do not bypass or script around the Keychain prompt."
        )
    lines.append("- Fix the issue, or use --skip-preflight only for deliberate debugging.")
    return "\n".join(lines)


def build_summary(
    ctx: RunContext,
    results: list[CaseRecorder],
    preflight: dict[str, Any],
    extra: Optional[dict[str, Any]] = None,
) -> dict[str, Any]:
    cases = [r.summary() for r in results]
    passed = sum(1 for c in cases if c["status"] == "pass")
    failed = len(cases) - passed
    summary: dict[str, Any] = {
        "runId": ctx.run_id,
        "binary": ctx.binary_label,
        "startedAt": ctx.started_wall,
        "durationSec": round(time.monotonic() - ctx.started_mono, 3),
        "preflight": preflight,
        "cases": cases,
        "passed": passed,
        "failed": failed,
        "model": ctx.model,
        "logDir": str(ctx.run_dir),
        "sandboxDir": str(ctx.sandbox_dir),
        "sandboxKept": ctx.keep_sandbox,
    }
    if extra:
        summary.update(extra)
    return summary


def write_artifacts(ctx: RunContext, results: list[CaseRecorder], summary: dict[str, Any]) -> None:
    replay = {
        "runId": ctx.run_id,
        "cases": [
            {
                "id": rec.case_id,
                "turns": [
                    {
                        "label": turn.label,
                        "timeline": [
                            {
                                "elapsedMs": e["elapsedMs"],
                                "totalChars": e["totalChars"],
                                "chunkLen": e["chunkLen"],
                                "kind": e["kind"],
                            }
                            for e in turn.outcome.timeline
                        ],
                        "turnLogObs": turn.turn_log.to_dict(),
                        "permissionObs": [
                            {
                                "elapsedMs": p.elapsed_ms,
                                "emittedBefore": p.emitted_before,
                                "thoughtBefore": p.thought_before,
                                "toolKind": p.tool_kind,
                                "optionId": p.option_id,
                                "responseMs": p.response_ms,
                                "allow": p.allow,
                            }
                            for p in turn.outcome.permission_events
                        ],
                    }
                    for turn in rec.turns
                ],
            }
            for rec in results
        ],
    }
    atomic_write_text(ctx.replay_path, json.dumps(replay, ensure_ascii=False, indent=2) + "\n")
    atomic_write_text(ctx.summary_path, json.dumps(summary, ensure_ascii=False, indent=2) + "\n")
    ctx.log(f"ARTIFACT summary={ctx.summary_path}")
    ctx.log(f"ARTIFACT replay={ctx.replay_path}")


def cleanup_sandbox(ctx: RunContext) -> None:
    if ctx.keep_sandbox:
        ctx.log(f"SANDBOX kept path={ctx.sandbox_dir}")
        return
    try:
        for root, _dirs, files in os.walk(ctx.sandbox_dir):
            for name in files:
                try:
                    os.chmod(Path(root) / name, 0o600)
                except OSError:
                    pass
        shutil.rmtree(ctx.sandbox_dir, ignore_errors=True)
        ctx.log(f"SANDBOX removed path={ctx.sandbox_dir}")
    except Exception as exc:
        ctx.log(f"SANDBOX cleanup failed: {exc}")


def print_human_summary(summary: dict[str, Any]) -> None:
    print(f"Live ACP E2E run {summary['runId']}  binary={summary['binary']}")
    print(f"Logs: {summary['logDir']}  duration={summary['durationSec']}s")
    for case in summary["cases"]:
        print(
            f"  {case['id']} {case['name']}: {case['status'].upper()} "
            f"({case['durationSec']}s, stopReason={case['stopReason']}, "
            f"chunks={case['chunkCount']}, thoughts={case['thoughtChunkCount']}, "
            f"emitted={case['emittedChars']}, permissions={case['permissionCount']})"
        )
        if "traceVerified" in case:
            print(
                f"    trace: verified={case.get('traceVerified')} "
                f"answerExact={case.get('traceAnswerExactMatch')} "
                f"orderDrift={case.get('traceThoughtOrderDrift')} "
                f"glued={case.get('traceThoughtsGlued')} "
                f"thoughts={case.get('traceThoughtsPreview')!r}"
            )
            turns = case.get("turns") or []
            if len(turns) > 1 or not case.get("traceVerified"):
                for turn in turns:
                    print(
                        f"      {turn.get('label')}: verified={turn.get('traceVerified')} "
                        f"answerExact={turn.get('traceAnswerExactMatch')} "
                        f"orderDrift={turn.get('traceThoughtOrderDrift')} "
                        f"glued={turn.get('traceThoughtsGlued')} "
                        f"thoughts={turn.get('traceThoughtsPreview')!r}"
                    )
        for assertion in case["assertions"]:
            if not assertion["passed"]:
                print(f"    FAIL {assertion['name']}: {assertion['detail']}")
    print(f"Passed: {summary['passed']}  Failed: {summary['failed']}")


def parse_cases(raw: str) -> list[str]:
    if raw is None or raw.strip().lower() == "all":
        return list(CASE_ORDER)
    selected: list[str] = []
    for part in raw.split(","):
        cid = part.strip().upper()
        if not cid:
            continue
        if cid not in CASE_ORDER:
            raise ValueError(
                f"unknown case {part!r}; expected a comma-separated subset of {', '.join(CASE_ORDER)}"
            )
        if cid not in selected:
            selected.append(cid)
    if not selected:
        raise ValueError("no cases selected")
    return [cid for cid in CASE_ORDER if cid in selected]
