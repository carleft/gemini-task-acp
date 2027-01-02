"""Hermetic self-test suite exercising T1..T6 and verifier edge cases against MockAcpServer."""

from __future__ import annotations

import argparse
import json
import os
import re
import secrets
import subprocess
import sys
from pathlib import Path
from typing import Any, Optional

from .cases import run_suite
from .context import CASE_ORDER, ENTRYPOINT, RunContext, now_iso, parse_turn_log
from .markdown import (
    code_block_has_adjacent_lines,
    find_sentinel_leaks,
    first_emitted_thought,
    followup_thoughts_leak_prior_turn,
    has_markdown_table,
    last_emitted_thought,
    markdown_code_blocks,
    markdown_format_issues,
    markdown_prose_paragraphs,
    table_header_delimiter_contiguous,
)
from .runner import (
    build_env,
    build_summary,
    cleanup_sandbox,
    print_human_summary,
    run_preflight,
    write_artifacts,
)
from .trace import verify_turn_trace

def run_self_test(args: argparse.Namespace) -> int:
    run_id = secrets.token_hex(3)
    mock_cmd = [sys.executable, str(ENTRYPOINT), "--_mock-server"]
    binary_label = "mock: " + " ".join(mock_cmd)
    model = args.model or "mock-e2e-model"
    ctx = RunContext(
        Path(args.log_root).expanduser(),
        run_id,
        binary_label,
        model,
        args.timeout,
        args.keep_sandbox,
        args.strict_permission,
        args.strict_cancel_mid_answer,
        args.cwd,
    )
    failures: list[str] = []

    def check(name: str, condition: bool, detail: str = "") -> None:
        if condition:
            ctx.log(f"SELFTEST {name} PASS {detail}")
        else:
            ctx.log(f"SELFTEST {name} FAIL {detail}")
            failures.append(f"{name}: {detail}")

    try:
        ctx.progress(f"SELFTEST runId={run_id} logDir={ctx.run_dir}")
        env = build_env(ctx)
        results = run_suite(ctx, mock_cmd, env, list(CASE_ORDER))
        preflight = {"skipped": True, "ok": True, "selfTest": True}
        summary = build_summary(ctx, results, preflight, {"selfTest": True})
        write_artifacts(ctx, results, summary)

        by_id = {c["id"]: c for c in summary["cases"]}
        check(
            "all_cases_present",
            [c["id"] for c in summary["cases"]] == list(CASE_ORDER),
            f"cases={[c['id'] for c in summary['cases']]}",
        )
        check(
            "all_cases_passed",
            summary["failed"] == 0 and summary["passed"] == len(CASE_ORDER),
            f"passed={summary['passed']} failed={summary['failed']}",
        )
        required_fields = (
            "id",
            "name",
            "status",
            "durationSec",
            "stopReason",
            "chunkCount",
            "thoughtChunkCount",
            "emittedChars",
            "thoughtChars",
            "permissionCount",
            "turnLogMeta",
            "assertions",
            "traceVerified",
            "traceAnswerExactMatch",
            "traceThoughtOrderDrift",
            "traceThoughtsPreview",
        )
        for cid in CASE_ORDER:
            case = by_id.get(cid)
            check(
                f"case_{cid}_fields",
                bool(case) and all(k in case for k in required_fields),
                "required fields present",
            )
            check(
                f"case_{cid}_assertions_pass",
                bool(case) and all(a["passed"] for a in case["assertions"]),
                f"failed={[a['name'] for a in (case or {}).get('assertions', []) if not a['passed']]}",
            )
        check(
            "t5_permission_observed",
            by_id["T5"]["permissionCount"] >= 1,
            f"permissionCount={by_id['T5']['permissionCount']}",
        )
        check(
            "t5_sandbox_flag_created",
            by_id["T5"].get("sandboxFlagCreated") is True,
            f"sandboxFlagCreated={by_id['T5'].get('sandboxFlagCreated')}",
        )
        t5_permission_events = [
            event
            for turn in by_id["T5"].get("turns", [])
            for event in turn.get("permissionEvents", [])
        ]
        check(
            "t5_shell_permission_event",
            any(
                event.get("toolKind") == "execute"
                and event.get("selectedOptionId") == "allow-once"
                and "emittedCharsBeforePermission" in event
                and "thoughtCharsBeforePermission" in event
                and "toolTitle" in event
                for event in t5_permission_events
            ),
            f"events={t5_permission_events}",
        )
        check(
            "t4_thought_observed",
            by_id["T4"]["thoughtChunkCount"] >= 1,
            f"thoughtChunkCount={by_id['T4']['thoughtChunkCount']}",
        )
        t3_turns = by_id["T3"].get("turns") or []
        t3a_thoughts = ""
        t3b_thoughts = ""
        if len(t3_turns) >= 2:
            t3a_thoughts = str(t3_turns[0].get("traceThoughtsPreview") or "").replace("↵", "\n")
            t3b_thoughts = str(t3_turns[1].get("traceThoughtsPreview") or "").replace("↵", "\n")
        t3_assertions = {
            item.get("name"): item for item in by_id["T3"].get("assertions") or []
        }
        leak_assertion = t3_assertions.get("t3b.no_prior_turn_thought_leak") or {}
        check(
            "t3_cross_turn_thought_gate_present",
            bool(leak_assertion),
            f"assertion={leak_assertion}",
        )
        check(
            "t3_cross_turn_thought_gate_passed",
            leak_assertion.get("passed") is True
            and not followup_thoughts_leak_prior_turn(t3a_thoughts, t3b_thoughts),
            f"passed={leak_assertion.get('passed')} "
            f"t3aLast={last_emitted_thought(t3a_thoughts)!r} "
            f"t3bFirst={first_emitted_thought(t3b_thoughts)!r}",
        )
        leaked_prior = (
            "Drafting your requested keyword response\n\n"
            "Storing your specific keyword for future retrieval\n\n"
            "Stored the requested keyword securely."
        )
        leaked_followup = (
            "Stored the requested keyword securely.\n\n"
            "Retrieving your requested keyword from previous communication\n\n"
            "Identified and returned the requested keyword."
        )
        clean_followup = (
            "Retrieving your requested keyword from previous communication\n\n"
            "Identified and returned the requested keyword."
        )
        check(
            "t3_cross_turn_thought_gate_detects_live_leak",
            followup_thoughts_leak_prior_turn(leaked_prior, leaked_followup),
            "live T3 leak fixture must fail the gate",
        )
        check(
            "t3_cross_turn_thought_gate_accepts_clean_followup",
            not followup_thoughts_leak_prior_turn(leaked_prior, clean_followup),
            "clean follow-up thoughts must pass the gate",
        )
        check(
            "trace_env_isolated",
            env.get("GEMINI_TASK_ACP_TRACE_CONTENT") == "1"
            and env.get("GEMINI_TASK_ACP_TRACE_DIR") == str(ctx.trace_dir)
            and str(ctx.trace_dir).startswith(str(ctx.run_dir) + os.sep),
            f"traceDir={env.get('GEMINI_TASK_ACP_TRACE_DIR')} runDir={ctx.run_dir}",
        )
        check(
            "all_cases_trace_verified",
            all(by_id[cid].get("traceVerified") is True for cid in CASE_ORDER),
            f"traceVerified={[by_id[cid].get('traceVerified') for cid in CASE_ORDER]}",
        )
        check(
            "all_cases_trace_answer_exact",
            all(by_id[cid].get("traceAnswerExactMatch") is True for cid in CASE_ORDER),
            f"answerExact={[by_id[cid].get('traceAnswerExactMatch') for cid in CASE_ORDER]}",
        )
        check(
            "t4_trace_thoughts_preview_has_newlines",
            "↵" in str(by_id["T4"].get("traceThoughtsPreview") or "")
            and by_id["T4"].get("traceThoughtOrderDrift") is False,
            f"preview={by_id['T4'].get('traceThoughtsPreview')!r} "
            f"orderDrift={by_id['T4'].get('traceThoughtOrderDrift')}",
        )
        check(
            "t4_trace_per_step_thought_message_ids",
            by_id["T4"].get("tracePerStepThoughtMessageIds") is True
            and by_id["T4"].get("tracePostAnswerThought") is False,
            f"perStepMessageIds={by_id['T4'].get('tracePerStepThoughtMessageIds')} "
            f"postAnswerThought={by_id['T4'].get('tracePostAnswerThought')}",
        )
        t4_turns = by_id["T4"].get("turns") or []
        t4_dropped = (
            t4_turns[0].get("traceT3DroppedThoughts", []) if t4_turns else []
        )
        check(
            "t4_duplicate_cross_source_drop_excluded",
            "Let the ball cost x cents." in t4_dropped
            and by_id["T4"].get("traceVerified") is True
            and not any(
                "thoughts dropped" in str(error)
                for error in (by_id["T4"].get("traceErrors") or [])
            ),
            f"traceT3DroppedThoughts={t4_dropped} errors={by_id['T4'].get('traceErrors')}",
        )
        t6_cancel_turn = next(
            (t for t in by_id["T6"].get("turns", []) if t.get("cancelSent")), {}
        )
        t6_cancel_emitted = (t6_cancel_turn.get("cancelTrigger") or {}).get("emittedChars", 0)
        check(
            "t6_cancel_phase_mid_answer",
            by_id["T6"].get("cancelPhase") == "mid_answer",
            f"cancelPhase={by_id['T6'].get('cancelPhase')}",
        )
        check(
            "t6_cancel_after_60_chars",
            t6_cancel_emitted >= 60,
            f"emittedCharsBeforeCancel={t6_cancel_emitted}",
        )
        check(
            "t6_cancel_and_recovery",
            by_id["T6"]["stopReason"] == "cancelled"
            and by_id["T6"].get("recoveryStopReason") == "end_turn",
            f"stopReason={by_id['T6']['stopReason']} "
            f"recoveryStopReason={by_id['T6'].get('recoveryStopReason')}",
        )

        artifacts = (
            ("run.log", ctx.run_log_path),
            ("rpc-trace.jsonl", ctx.rpc_trace_path),
            ("stderr.log", ctx.stderr_path),
            ("summary.json", ctx.summary_path),
            ("replay-trace.json", ctx.replay_path),
        )
        for name, path in artifacts:
            size = path.stat().st_size if path.is_file() else 0
            check(f"artifact_{name}", path.is_file() and size > 0, f"path={path} size={size}")
        turns_dir = ctx.turn_log_dir / "turns"
        turn_log_files = list(turns_dir.glob("*.log")) if turns_dir.is_dir() else []
        check(
            "artifact_turn_logs",
            bool(turn_log_files) or (ctx.turn_log_dir / "last-turn.log").is_file(),
            f"turns={len(turn_log_files)} dir={ctx.turn_log_dir}",
        )
        trace_files = list(ctx.trace_dir.glob("*.jsonl")) if ctx.trace_dir.is_dir() else []
        check(
            "artifact_traces",
            len(trace_files) >= len(CASE_ORDER)
            and (ctx.trace_dir / "last-trace.jsonl").is_file(),
            f"traces={len(trace_files)} dir={ctx.trace_dir}",
        )
        on_disk_summary = json.loads(ctx.summary_path.read_text(encoding="utf-8"))
        check(
            "summary_json_valid",
            on_disk_summary.get("passed") == len(CASE_ORDER)
            and on_disk_summary.get("failed") == 0
            and len(on_disk_summary.get("cases", [])) == len(CASE_ORDER),
            f"passed={on_disk_summary.get('passed')} failed={on_disk_summary.get('failed')}",
        )
        parsed_turnlogs = []
        for path in turn_log_files:
            try:
                parsed_turnlogs.append(
                    parse_turn_log(path.read_text(encoding="utf-8"), path, ctx.run_dir)
                )
            except OSError:
                pass
        check(
            "turn_logs_parse",
            any(m.stop_reason == "end_turn" for m in parsed_turnlogs)
            and any(m.stop_reason == "cancelled" for m in parsed_turnlogs),
            f"files={len(parsed_turnlogs)} stopReasons={[m.stop_reason for m in parsed_turnlogs]}",
        )

        rpc_lines = ctx.rpc_trace_path.read_text(encoding="utf-8").splitlines()
        parsed: list[dict[str, Any]] = []
        rpc_ok = bool(rpc_lines)
        for line in rpc_lines:
            try:
                record = json.loads(line)
            except Exception:
                rpc_ok = False
                continue
            parsed.append(record)
            if (
                not all(k in record for k in ("ts", "elapsedMs", "dir", "msg"))
                or record.get("dir") not in ("in", "out")
                or not isinstance(record.get("msg"), dict)
            ):
                rpc_ok = False
        check("rpc_trace_valid_jsonl", rpc_ok, f"lines={len(rpc_lines)}")
        out_methods = [r["msg"].get("method") for r in parsed if r["dir"] == "out"]
        in_methods = [r["msg"].get("method") for r in parsed if r["dir"] == "in"]
        check("rpc_trace_initialize", "initialize" in out_methods, "initialize")
        check(
            "rpc_trace_prompts",
            out_methods.count("session/prompt") >= 6,
            f"count={out_methods.count('session/prompt')}",
        )
        check(
            "rpc_trace_permission",
            "session/request_permission" in in_methods,
            "session/request_permission",
        )
        check("rpc_trace_cancel", "session/cancel" in out_methods, "session/cancel")
        check("rpc_trace_set_model", "session/set_model" in out_methods, "session/set_model")
        check("rpc_trace_updates", "session/update" in in_methods, "session/update")

        replay_text = ctx.replay_path.read_text(encoding="utf-8")
        replay = json.loads(replay_text)
        check(
            "replay_has_cases",
            len(replay.get("cases", [])) == len(CASE_ORDER),
            f"cases={len(replay.get('cases', []))}",
        )
        timeline_ok = True
        for case in replay.get("cases", []):
            for turn in case.get("turns", []):
                for entry in turn.get("timeline", []):
                    if set(("elapsedMs", "totalChars", "chunkLen", "kind")) - set(entry):
                        timeline_ok = False
                    if entry.get("kind") not in ("agent_message_chunk", "agent_thought_chunk"):
                        timeline_ok = False
                if not isinstance(turn.get("turnLogObs"), dict):
                    timeline_ok = False
        check(
            "replay_timeline_shape",
            timeline_ok,
            "timeline entries have elapsedMs/totalChars/chunkLen/kind",
        )
        forbidden = re.search(r"BEGIN-|END-|SANDBOX-|KEY-", replay_text)
        check(
            "replay_no_plaintext_markers",
            forbidden is None,
            f"match={forbidden.group(0) if forbidden else None}",
        )

        run_log = ctx.run_log_path.read_text(encoding="utf-8")
        check("run_log_pass", "PASS" in run_log and "FAIL" not in run_log, "PASS present, FAIL absent")
        check(
            "run_log_chunk_metrics",
            "chunkLen=" in run_log and "totalLen=" in run_log and "+" in run_log,
            "chunk arrival lines",
        )
        check(
            "run_log_permission",
            "PERMISSION recv" in run_log
            and "PERMISSION resp" in run_log
            and "emittedCharsBeforePermission=" in run_log
            and "thoughtCharsBeforePermission=" in run_log
            and "toolTitle=" in run_log
            and "selectedOptionId=" in run_log,
            "permission timing and metadata",
        )
        check(
            "run_log_cancel",
            "CANCEL send" in run_log and "CANCEL response" in run_log,
            "cancel timing",
        )
        check(
            "run_log_turnlog",
            "TURNLOG" in run_log or "turnLog=" in run_log,
            "TurnLog summary extraction",
        )
        stderr_text = ctx.stderr_path.read_text(encoding="utf-8")
        check(
            "stderr_log_nonempty",
            "mock ACP server ready" in stderr_text,
            f"bytes={len(stderr_text)}",
        )

        layered_log_sample = (
            "2026-12-20T08:00:00.000Z +00000ms [engine] turnId=abcd1234 obsSeq=0 begin "
            "session/prompt sessionId=sess_1 chatUUID=chat-1 promptLen=42 replySource=db "
            "buffering=line dbSettle=2 dbCompleteSettle=0.15\n"
            "2026-12-20T08:00:00.010Z +00010ms [acp] turnId=abcd1234 obsSeq=0 send_prompt "
            "elapsedMs=12 ok=1\n"
            "2026-12-20T08:00:00.020Z +00020ms [db] turnId=abcd1234 obsSeq=0 baseline "
            "chatUUID=chat-1 dbValid=1 dbIdx=3 dbPK=42 axCount=1\n"
            "2026-12-20T08:00:00.100Z +00100ms [db] turnId=abcd1234 obsSeq=1 db_change "
            "changed=1 src=db pk=43 opt=1 idx=4 rows=2 act=1 stop=0 comp=complete "
            "signal=complete deliv=delivered goal=unspecified answerLen=20 thLen=9 "
            "remyLines=2 remyChars=18 consent=0 elicit=0 wait=0 err=0\n"
            "2026-12-20T08:00:00.110Z +00110ms [engine] turnId=abcd1234 obsSeq=1 "
            "phase_change from=streaming to=settling reason=db-complete\n"
            "2026-12-20T08:00:00.120Z +00120ms [engine] turnId=abcd1234 obsSeq=1 "
            "diff_decision kind=flush stream=answer shared=0 prevEmitted=0 curLen=20 "
            "emittedLen=20 authLen=20 held=0 flushedChars=20 reason=complete reflow=0\n"
            "2026-12-20T08:00:00.130Z +00130ms [presenter] turnId=abcd1234 obsSeq=1 "
            "presenter_emit stream=thought client=t3 messageId=thought-abcd1234 textLen=9 "
            "totalLen=9 chunkIdx=1 reflowed=0 source=f21\n"
            "2026-12-20T08:00:00.140Z +00140ms [presenter] turnId=abcd1234 obsSeq=1 "
            "presenter_drop stream=thought client=t3 reason=late_thought_after_answer "
            "textLen=5 source=f21 messageId=thought-abcd1234\n"
            "2026-12-20T08:00:00.145Z +00145ms [presenter] turnId=abcd1234 obsSeq=1 "
            "presenter_drop stream=status client=t3 reason=suppressed_f31_status "
            "textLen=8 source=f31 messageId=thought-abcd1234\n"
            "2026-12-20T08:00:00.150Z +00150ms [acp] turnId=abcd1234 obsSeq=1 acp_send "
            "kind=agent_thought_chunk messageId=thought-abcd1234 textLen=9 cumulativeLen=9 "
            "reflowed=0 source=f21\n"
            "2026-12-20T08:00:00.155Z +00155ms [acp] turnId=abcd1234 obsSeq=1 acp_send "
            "kind=tool_call toolCallIdLen=12 toolCallIdSuffix=abc123 toolKind=search "
            "status=in_progress source=f31_tool\n"
            "2026-12-20T08:00:00.156Z +00156ms [acp] turnId=abcd1234 obsSeq=1 acp_send "
            "kind=tool_call_update toolCallIdLen=12 toolCallIdSuffix=abc123 "
            "toolKind=search status=completed source=f31_tool\n"
            "2026-12-20T08:00:00.157Z +00157ms [acp] turnId=abcd1234 obsSeq=1 acp_send "
            "kind=agent_message_chunk messageId=msg-img textLen=32 mimeType=image/png "
            "byteSize=2048 imageKey=abcdef0123456789 renderMode=markdown_file source=image\n"
            "2026-12-20T08:00:00.160Z +00160ms [acp] turnId=abcd1234 obsSeq=1 "
            "permission_req method=session/request_permission kind=execute optionCount=2\n"
            "2026-12-20T08:00:00.170Z +00170ms [acp] turnId=abcd1234 obsSeq=1 "
            "permission_res outcome=selected decision=allow kind=execute optionCount=2 "
            "elapsedMs=5\n"
            "2026-12-20T08:00:00.180Z +00180ms [ax] turnId=abcd1234 obsSeq=1 click "
            "decision=allow result=true\n"
            "2026-12-20T08:00:00.190Z +00190ms [ax] turnId=abcd1234 obsSeq=1 observe "
            "ms=12 stop=0 consent=0 src=db\n"
            "2026-12-20T08:00:00.200Z +00200ms [engine] turnId=abcd1234 obsSeq=1 "
            "confirm_read fromDB=1 comp=complete answerLen=20 emittedLen=20 authLen=20 "
            "reflowed=0\n"
            "2026-12-20T08:00:00.210Z +00210ms [ax] turnId=- obsSeq=0 rename applied "
            "chat=chat-1 source=t3 titleLen=10\n"
            "2026-12-20T08:00:00.220Z +00220ms [engine] turnId=abcd1234 obsSeq=1 end "
            "stopReason=end_turn because=db-complete elapsedMs=220 polls=3 answerChunks=1 "
            "thoughtChunks=1 statusChunks=0 toolCalls=1 images=1 reflows=0 emittedLen=20 authLen=20 "
            "thoughtLen=9 src=db\n"
        )
        layered_log_meta = parse_turn_log(
            layered_log_sample, Path("layered.log"), Path("/tmp")
        )
        check(
            "parser_layered_turnlog_format",
            layered_log_meta.has_layers is True
            and layered_log_meta.prompt_len == 42
            and layered_log_meta.stop_reason == "end_turn"
            and layered_log_meta.because == "db-complete"
            and layered_log_meta.emitted_len == 20
            and layered_log_meta.answer_len == 20
            and layered_log_meta.auth_len == 20
            and layered_log_meta.thought_len == 9
            and layered_log_meta.reflows == 0
            and layered_log_meta.status_chunks == 0
            and layered_log_meta.presenter_drops == 2
            and layered_log_meta.suppressed_status_drops == 1
            and layered_log_meta.unexpected_drops == 1
            and layered_log_meta.tools == 1
            and layered_log_meta.images == 1
            and layered_log_meta.tool_call_chunks == 2
            and layered_log_meta.image_chunks == 1
            and not layered_log_meta.image_leaks
            and layered_log_meta.remy_lines == 2
            and layered_log_meta.client_adapter == "t3"
            and layered_log_meta.src == "db",
            layered_log_meta.one_line(),
        )
        duplicate_image_log_sample = (
            "2026-12-20T08:00:00.000Z +00000ms [engine] turnId=dupi1 obsSeq=0 begin "
            "session/prompt sessionId=sess_1 chatUUID=chat-1 promptLen=12 replySource=db "
            "buffering=line dbSettle=2 dbCompleteSettle=0.15\n"
            "2026-12-20T08:00:00.120Z +00120ms [acp] turnId=dupi1 obsSeq=1 acp_send "
            "kind=agent_message_chunk messageId=msg-img textLen=0 mimeType=image/png "
            "byteSize=2048 imageKey=slot:pk418:f19.f21:0:0 renderMode=markdown_file source=image\n"
            "2026-12-20T08:00:00.130Z +00130ms [presenter] turnId=dupi1 obsSeq=1 "
            "presenter_drop stream=image client=t3 reason=duplicate_image_content textLen=0 "
            "source=image messageId=msg-img imageKey=slot:pk418:f19.f21:0:1\n"
            "2026-12-20T08:00:00.220Z +00220ms [engine] turnId=dupi1 obsSeq=1 end "
            "stopReason=end_turn because=db-complete elapsedMs=220 polls=2 answerChunks=0 "
            "thoughtChunks=0 statusChunks=0 toolCalls=0 images=2 reflows=0 emittedLen=0 "
            "authLen=0 thoughtLen=0 src=db\n"
        )
        duplicate_image_log_meta = parse_turn_log(
            duplicate_image_log_sample, Path("dupi.log"), Path("/tmp")
        )
        check(
            "parser_layered_turnlog_duplicate_image_content",
            duplicate_image_log_meta.has_layers is True
            and duplicate_image_log_meta.presenter_drops == 1
            and duplicate_image_log_meta.suppressed_status_drops == 0
            and duplicate_image_log_meta.duplicate_image_drops == 1
            and duplicate_image_log_meta.unexpected_drops == 0
            and duplicate_image_log_meta.image_chunks == 1
            and not duplicate_image_log_meta.image_leaks,
            duplicate_image_log_meta.one_line(),
        )
        layered_cancel_sample = (
            "2026-12-20T08:00:00.000Z +00000ms [engine] turnId=cancel01 obsSeq=0 begin "
            "session/prompt sessionId=sess_1 chatUUID=chat-1 promptLen=8 replySource=db "
            "buffering=line dbSettle=2 dbCompleteSettle=0.15\n"
            "2026-12-20T08:00:00.050Z +00050ms [db] turnId=cancel01 obsSeq=1 db_change "
            "changed=1 src=db pk=1 opt=1 idx=1 rows=2 act=1 stop=0 comp=streaming "
            "signal=streaming deliv=delivered goal=running answerLen=20 thLen=0 "
            "remyLines=0 remyChars=0 consent=0 elicit=0 wait=0 err=0\n"
            "2026-12-20T08:00:00.100Z +00100ms [engine] turnId=cancel01 obsSeq=1 cancel "
            "because=permission\n"
            "2026-12-20T08:00:00.110Z +00110ms [engine] turnId=cancel01 obsSeq=1 end "
            "stopReason=cancelled because=permission elapsedMs=110 polls=1 answerChunks=0 "
            "thoughtChunks=0 statusChunks=0 reflows=0 emittedLen=8 authLen=20 "
            "thoughtLen=0 src=db\n"
        )
        layered_cancel_meta = parse_turn_log(
            layered_cancel_sample, Path("layered-cancel.log"), Path("/tmp")
        )
        check(
            "parser_layered_turnlog_cancel",
            layered_cancel_meta.has_layers is True
            and layered_cancel_meta.stop_reason == "cancelled"
            and layered_cancel_meta.because == "permission"
            and layered_cancel_meta.answer_len == 20
            and layered_cancel_meta.emitted_len == 8
            and layered_cancel_meta.auth_len == 20,
            layered_cancel_meta.one_line(),
        )
        layered_in_progress_sample = (
            "2026-12-20T08:00:00.000Z +00000ms [engine] turnId=live0001 obsSeq=0 begin "
            "session/prompt sessionId=sess_1 chatUUID=chat-1 promptLen=12 replySource=db "
            "buffering=line dbSettle=2 dbCompleteSettle=0.15\n"
            "2026-12-20T08:00:00.100Z +00100ms [db] turnId=live0001 obsSeq=1 db_change "
            "changed=1 src=db pk=7 opt=1 idx=2 rows=1 act=1 stop=1 comp=streaming "
            "signal=streaming deliv=delivered goal=running answerLen=6 thLen=3 "
            "remyLines=1 remyChars=7 consent=0 elicit=0 wait=0 err=0\n"
            "2026-12-20T08:00:00.150Z +00150ms [presenter] turnId=live0001 obsSeq=1 "
            "presenter_emit stream=answer client=t3 messageId=msg-live textLen=6 "
            "totalLen=6 chunkIdx=1 reflowed=0 source=-\n"
        )
        layered_live_meta = parse_turn_log(
            layered_in_progress_sample, Path("layered-live.log"), Path("/tmp")
        )
        check(
            "parser_layered_turnlog_in_progress",
            layered_live_meta.has_layers is True
            and layered_live_meta.stop_reason is None
            and layered_live_meta.answer_len == 6
            and layered_live_meta.remy_lines == 1
            and layered_live_meta.client_adapter == "t3"
            and layered_live_meta.src == "db",
            layered_live_meta.one_line(),
        )
        legacy_unlayered_sample = (
            "2026-12-19T08:00:00.000Z +00000ms begin session/prompt turnId=legacy01 "
            "sessionId=sess_1 chatUUID=chat-1 promptLen=42 replySource=db tailHoldback=24 "
            "dbSettle=2 dbCompleteSettle=0.15 dbThoughts=1\n"
            "2026-12-19T08:00:00.500Z +00500ms obs opt=1 src=db stop=0 comp=complete "
            "signal=complete deliv=- goal=- rows=2 answerLen=20 emittedLen=12 authLen=20 "
            "held=8 thLen=9 wait=0 card=- lw=0\n"
            "2026-12-19T08:00:01.000Z +01000ms end stopReason=end_turn because=db-complete "
            "elapsedMs=1000 polls=4 answerChunks=3 thoughtChunks=2 reflows=0 emittedLen=20 "
            "authLen=20 thoughtLen=9 src=db\n"
        )
        legacy_unlayered_meta = parse_turn_log(
            legacy_unlayered_sample, Path("legacy-unlayered.log"), Path("/tmp")
        )
        check(
            "parser_rejects_legacy_unlayered",
            legacy_unlayered_meta.has_layers is False,
            legacy_unlayered_meta.one_line(),
        )
        unit_trace_dir = ctx.run_dir / "unit-traces"
        unit_trace_dir.mkdir(parents=True, exist_ok=True)

        def write_unit_trace(
            name: str,
            *,
            db_answer: str,
            client_answer: str,
            db_thoughts: list[str],
            client_thoughts: str,
            thought_chunks: int,
            held_tail: str = "",
            stop_reason: str = "end_turn",
            acp_sends: Optional[list[dict[str, Any]]] = None,
            reflow_count: int = 0,
            thought_order_drift: Optional[bool] = None,
            source: str = "db",
            client_adapter: Optional[str] = None,
            obs_extra: Optional[dict[str, Any]] = None,
            extra_events: Optional[list[dict[str, Any]]] = None,
            end_extra: Optional[dict[str, Any]] = None,
        ) -> Path:
            begin_event: dict[str, Any] = {
                "v": 1,
                "type": "turn_begin",
                "ts": now_iso(),
                "elapsedMs": 0,
                "turnId": name,
                "sessionId": f"sess_{name}",
                "chatUUID": f"c_{name}",
                "promptLen": 12,
                "promptPreview": "self-test",
                "traceTrigger": "file",
                "obsSeq": 0,
                "clientAdapter": client_adapter or "t3",
            }
            thought_text = "\n\n".join(db_thoughts)
            observation_event: dict[str, Any] = {
                "v": 1,
                "type": "observation_change",
                "ts": now_iso(),
                "elapsedMs": 1,
                "turnId": name,
                "seq": 1,
                "obsSeq": 1,
                "source": source,
                "stopVisible": True,
                "waitingForInput": False,
                "approvalTitle": None,
                "answer": db_answer,
                "answerLen": len(db_answer),
                "answerChangeKind": "initial",
                "thoughts": db_thoughts,
                "thoughtText": thought_text,
                "thoughtChangeKind": "initial",
                "completionSignal": "complete",
                "deliveryStatus": "delivered(index:2)",
                "wasStopped": False,
                "abortReason": "",
                "activityBlockCount": 1,
                "operationCount": 1,
                "hasToolConsentBlock": False,
                "hasTaskArtifacts": False,
                "rowCount": 1,
                "latestRowPK": 1,
                "unknownVarints": [],
                "thoughtField21Count": len(db_thoughts),
                "remyStatusLines": [],
                "remyStatusCount": 0,
                "toolCallCount": 0,
                "generatedImageCount": 0,
                "goalStatus": "running",
                "hasElicitationsBlock": False,
                "browserWaitingForUser": False,
                "remyTaskComplete": False,
            }
            tool_calls_in_sends = [
                send
                for send in (acp_sends or [])
                if send.get("kind") in ("tool_call", "tool_call_update")
            ]
            if tool_calls_in_sends:
                observation_event["toolCallCount"] = len(
                    {
                        str(send.get("toolCallId") or "")
                        for send in tool_calls_in_sends
                    }
                )
            image_sends_in_list = [
                send
                for send in (acp_sends or [])
                if send.get("kind") == "agent_message_chunk"
                and send.get("source") == "image"
            ]
            if image_sends_in_list:
                observation_event["generatedImageCount"] = len(
                    {
                        str(send.get("imageKey") or "")
                        for send in image_sends_in_list
                    }
                )
            if obs_extra:
                observation_event.update(obs_extra)
            events = [
                begin_event,
                observation_event,
                {
                    "v": 1,
                    "type": "engine_event",
                    "ts": now_iso(),
                    "elapsedMs": 2,
                    "turnId": name,
                    "obsSeq": 1,
                    "event": "confirm_read",
                    "phase": "settling",
                    "reason": "db-complete",
                },
            ]
            for seq, send in enumerate(acp_sends or [], start=1):
                send_kind = send.get("kind")
                send_source = send.get("source")
                if "source" not in send:
                    if send_kind in ("tool_call", "tool_call_update"):
                        send_source = "f31_tool"
                    elif send_kind == "agent_thought_chunk":
                        send_source = "f21"
                    else:
                        send_source = None
                is_tool_send = send_kind in ("tool_call", "tool_call_update")
                is_image_send = (
                    send_kind == "agent_message_chunk" and send_source == "image"
                )
                tool_chunks_so_far = sum(
                    1
                    for item in (acp_sends or [])[: seq - 1]
                    if item.get("kind") in ("tool_call", "tool_call_update")
                ) + (1 if is_tool_send else 0)
                image_chunks_so_far = sum(
                    1
                    for item in (acp_sends or [])[: seq - 1]
                    if item.get("kind") == "agent_message_chunk"
                    and item.get("source") == "image"
                ) + (1 if is_image_send else 0)
                send_event: dict[str, Any] = {
                    "v": 1,
                    "type": "acp_send",
                    "ts": now_iso(),
                    "elapsedMs": seq + 2,
                    "turnId": name,
                    "seq": seq,
                    "kind": send_kind,
                    "text": send.get("text", ""),
                    "deltaLen": len(str(send.get("text", ""))),
                    "cumulativeLen": send.get("cumulativeLen"),
                    "reflowed": bool(send.get("reflowed")),
                    "messageId": send.get("messageId"),
                    "obsSeq": 1,
                    "source": send_source,
                }
                if is_tool_send:
                    send_event.update(
                        {
                            "messageId": None,
                            "text": "",
                            "deltaLen": 0,
                            "cumulativeLen": 0,
                            "toolCallId": send.get("toolCallId"),
                            "toolKind": send.get("toolKind", "other"),
                            "status": send.get("status", "in_progress"),
                            "toolCallChunkCount": send.get(
                                "toolCallChunkCount", tool_chunks_so_far
                            ),
                        }
                    )
                if is_image_send:
                    send_event.update(
                        {
                            "messageId": None,
                            "text": "",
                            "deltaLen": send.get("deltaLen", 0),
                            "cumulativeLen": 0,
                            "mimeType": send.get("mimeType", "image/png"),
                            "byteSize": send.get("byteSize", 1024),
                            "imageKey": send.get("imageKey", "slot:pk418:f19.f21:0:0"),
                            "renderMode": send.get(
                                "renderMode", "markdown_file"
                            ),
                            "imageChunkCount": send.get(
                                "imageChunkCount", image_chunks_so_far
                            ),
                        }
                    )
                events.append(send_event)
                if is_tool_send:
                    presenter_stream = "toolCall"
                    presenter_reason = (
                        "tool_call_update"
                        if send_kind == "tool_call_update"
                        else "tool_call"
                    )
                    presenter_text_len = send.get("textLen", 12)
                elif is_image_send:
                    presenter_stream = "image"
                    presenter_reason = send.get("renderMode", "markdown_file")
                    presenter_text_len = send.get("textLen", 0)
                elif send_kind == "agent_thought_chunk" and send_source != "f31":
                    presenter_stream = "thought"
                    presenter_reason = "emit"
                    presenter_text_len = len(str(send.get("text", "")))
                elif send_kind == "agent_thought_chunk":
                    presenter_stream = "status"
                    presenter_reason = "emit"
                    presenter_text_len = len(str(send.get("text", "")))
                else:
                    presenter_stream = "answer"
                    presenter_reason = "emit"
                    presenter_text_len = len(str(send.get("text", "")))
                events.append(
                    {
                        "v": 1,
                        "type": "presenter_decision",
                        "ts": now_iso(),
                        "elapsedMs": seq + 2,
                        "turnId": name,
                        "seq": seq,
                        "obsSeq": 1,
                        "client": client_adapter or "t3",
                        "stream": presenter_stream,
                        "action": "emit",
                        "reason": presenter_reason,
                        "source": send_source,
                        "messageId": send.get("toolCallId")
                        if is_tool_send
                        else send.get("messageId"),
                        "text": send.get("text", ""),
                        "textLen": presenter_text_len,
                        "cumulativeLen": send.get("cumulativeLen"),
                        "reflowed": False,
                    }
                )
            for extra in extra_events or []:
                extra_event: dict[str, Any] = {
                    "v": 1,
                    "ts": now_iso(),
                    "elapsedMs": len(acp_sends or []) + 4,
                    "turnId": name,
                }
                extra_event.update(extra)
                events.append(extra_event)
            events.extend(
                [
                    {
                        "v": 1,
                        "type": "diff_decision",
                        "ts": now_iso(),
                        "elapsedMs": len(acp_sends or []) + 4,
                        "turnId": name,
                        "stream": "answer",
                        "kind": "holdback" if held_tail else "flush_tail",
                        "heldTail": held_tail,
                        "emittedLen": (
                            0 if held_tail else len(db_answer)
                        ),
                        "authoritativeLen": len(db_answer),
                        "delta": "",
                        "note": "",
                        "obsSeq": 1,
                    },
                    {
                        "v": 1,
                        "type": "turn_end",
                        "ts": now_iso(),
                        "elapsedMs": len(acp_sends or []) + 5,
                        "turnId": name,
                        "stopReason": stop_reason,
                        "because": "db-complete",
                        "finalDbAnswer": db_answer,
                        "finalClientAnswer": client_answer,
                        "answerExactMatch": db_answer == client_answer,
                        "finalDbThoughts": db_thoughts,
                        "finalClientThoughts": client_thoughts,
                        "thoughtChunkCount": thought_chunks,
                        "answerChunkCount": sum(
                            1
                            for send in (acp_sends or [])
                            if send.get("kind") == "agent_message_chunk"
                            and send.get("source") != "image"
                        ),
                        "reflowCount": reflow_count,
                        "finalCompletionSignal": "complete",
                        "finalDeliveryStatus": "delivered(index:2)",
                        "finalWasStopped": False,
                        "finalActivityBlockCount": 1,
                        "finalOperationCount": 1,
                        "statusChunkCount": sum(
                            1
                            for send in (acp_sends or [])
                            if send.get("kind") == "agent_thought_chunk"
                            and send.get("source") == "f31"
                        ),
                        "presenterDropCount": sum(
                            1
                            for ev in (extra_events or [])
                            if ev.get("type") == "presenter_decision"
                            and ev.get("action") == "drop"
                        ),
                        "finalClientStatus": "",
                        "finalRemyStatusLines": [],
                        "finalGoalStatus": "done",
                        "finalHasElicitationsBlock": False,
                        "finalBrowserWaitingForUser": False,
                        "finalRemyTaskComplete": False,
                        "toolCallCount": observation_event.get("toolCallCount", 0),
                        "toolCallChunkCount": len(tool_calls_in_sends),
                        "dbImageCount": observation_event.get(
                            "generatedImageCount", 0
                        ),
                        "emittedImageCount": len(
                            {
                                str(send.get("imageKey") or "")
                                for send in image_sends_in_list
                            }
                        ),
                        "imageChunkCount": len(image_sends_in_list),
                    },
                ]
            )
            if end_extra:
                events[-1].update(end_extra)
            if thought_order_drift is not None:
                events[-1]["thoughtOrderDrift"] = thought_order_drift
            path = unit_trace_dir / f"{name}.jsonl"
            path.write_text(
                "\n".join(json.dumps(ev, ensure_ascii=False) for ev in events) + "\n",
                encoding="utf-8",
            )
            return path

        clean_trace = verify_turn_trace(
            write_unit_trace(
                "clean",
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Line A", "Line B"],
                client_thoughts="Line A\n\nLine B",
                thought_chunks=2,
                thought_order_drift=False,
            )
        )
        check(
            "trace_verify_clean",
            clean_trace.ok
            and clean_trace.answer_exact_match is True
            and clean_trace.thought_order_drift is False
            and clean_trace.reflow_count == 0
            and clean_trace.final_source == "db"
            and not clean_trace.ephemeral_search_thought,
            f"ok={clean_trace.ok} errors={clean_trace.errors}",
        )
        reflow_trace = verify_turn_trace(
            write_unit_trace(
                "reflow-storm",
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Line A"],
                client_thoughts="Line A",
                thought_chunks=1,
                reflow_count=21,
                thought_order_drift=False,
            )
        )
        check(
            "trace_verify_reflow_fails",
            not reflow_trace.ok
            and reflow_trace.reflow_count == 21
            and any(
                "zero_answer_reflow" in error and "reflowCount=21" in error
                for error in reflow_trace.errors
            ),
            f"ok={reflow_trace.ok} errors={reflow_trace.errors}",
        )
        explicit_drift_trace = verify_turn_trace(
            write_unit_trace(
                "explicit-drift",
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Line A", "Line B"],
                client_thoughts="Line A\n\nLine B",
                thought_chunks=2,
                thought_order_drift=True,
            )
        )
        check(
            "trace_verify_explicit_order_drift_fails",
            not explicit_drift_trace.ok
            and explicit_drift_trace.thought_order_drift is True
            and any(
                "no_thought_order_drift" in error
                for error in explicit_drift_trace.errors
            ),
            f"ok={explicit_drift_trace.ok} errors={explicit_drift_trace.errors}",
        )
        ephemeral_search_trace = verify_turn_trace(
            write_unit_trace(
                "ephemeral-search",
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Line A"],
                client_thoughts="**Searching the web**\n\nLine A",
                thought_chunks=1,
                thought_order_drift=False,
            )
        )
        check(
            "trace_verify_ephemeral_search_thought_fails",
            not ephemeral_search_trace.ok
            and ephemeral_search_trace.ephemeral_search_thought is True
            and ephemeral_search_trace.ephemeral_search_count >= 1
            and any(
                "no_ephemeral_search_thought" in error
                for error in ephemeral_search_trace.errors
            ),
            f"ok={ephemeral_search_trace.ok} errors={ephemeral_search_trace.errors}",
        )
        glued_trace = verify_turn_trace(
            write_unit_trace(
                "glued",
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Line A", "Line B"],
                client_thoughts="Line ALine B",
                thought_chunks=2,
            )
        )
        check(
            "trace_verify_glued",
            not glued_trace.ok
            and glued_trace.thoughts_glued
            and any(
                "glued" in error and "newline" in error
                for error in glued_trace.errors
            ),
            f"errors={glued_trace.errors}",
        )
        drifted_trace = verify_turn_trace(
            write_unit_trace(
                "drifted",
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Line A", "Line B"],
                client_thoughts="Line B\n\nLine A",
                thought_chunks=2,
            )
        )
        check(
            "trace_verify_order_drift",
            not drifted_trace.ok
            and drifted_trace.thought_order_drift is True
            and not drifted_trace.thoughts_glued
            and any(
                "no_thought_order_drift" in error
                for error in drifted_trace.errors
            ),
            f"ok={drifted_trace.ok} drift={drifted_trace.thought_order_drift} "
            f"errors={drifted_trace.errors}",
        )
        truncated_trace = verify_turn_trace(
            write_unit_trace(
                "truncated",
                db_answer="Complete answer text",
                client_answer="Complete answer",
                db_thoughts=["Line A"],
                client_thoughts="Line A",
                thought_chunks=1,
            )
        )
        check(
            "trace_verify_truncated",
            not truncated_trace.ok
            and truncated_trace.answer_exact_match is False
            and truncated_trace.answer_diff is not None
            and any("answer mismatch" in error for error in truncated_trace.errors),
            f"errors={truncated_trace.errors}",
        )
        holdback_trace = verify_turn_trace(
            write_unit_trace(
                "holdback",
                db_answer="Answer text",
                client_answer="Answer text",
                db_thoughts=["Line A"],
                client_thoughts="Line A",
                thought_chunks=1,
                held_tail="text",
            )
        )
        check(
            "trace_verify_unreleased_holdback",
            not holdback_trace.ok
            and any("holdback" in error for error in holdback_trace.errors),
            f"errors={holdback_trace.errors}",
        )
        post_answer_trace = verify_turn_trace(
            write_unit_trace(
                "post-answer-thought",
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Line A"],
                client_thoughts="Line A",
                thought_chunks=2,
                acp_sends=[
                    {
                        "kind": "agent_message_chunk",
                        "text": "Answer",
                        "messageId": "msg-1",
                    },
                    {
                        "kind": "agent_thought_chunk",
                        "text": "Late thought after answer",
                        "messageId": "thought-t1-pa000001-1",
                    },
                ],
            )
        )
        check(
            "trace_verify_post_answer_thought",
            not post_answer_trace.ok
            and post_answer_trace.post_answer_thought
            and post_answer_trace.post_answer_thought_count == 1
            and any(
                "post_answer_thought" in error
                and "Late thought after answer" in error
                for error in post_answer_trace.errors
            ),
            f"ok={post_answer_trace.ok} errors={post_answer_trace.errors}",
        )
        per_step_trace = verify_turn_trace(
            write_unit_trace(
                "per-step-thought-ids",
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Line A", "Line B"],
                client_thoughts="Line A\n\nLine B",
                thought_chunks=2,
                acp_sends=[
                    {
                        "kind": "agent_thought_chunk",
                        "text": "Line A",
                        "messageId": "thought-t1-abcd1234-1",
                    },
                    {
                        "kind": "agent_thought_chunk",
                        "text": "Line B",
                        "messageId": "thought-t1-abcd1234-2",
                    },
                    {
                        "kind": "agent_message_chunk",
                        "text": "Answer",
                        "messageId": "msg-1",
                    },
                ],
            )
        )
        check(
            "trace_verify_per_step_thought_message_ids",
            per_step_trace.ok
            and per_step_trace.per_step_thought_message_ids is True
            and per_step_trace.thought_order_drift is False
            and per_step_trace.thought_message_ids
            == ["thought-t1-abcd1234-1", "thought-t1-abcd1234-2"]
            and per_step_trace.final_client_thoughts == "Line A\n\nLine B",
            f"ok={per_step_trace.ok} errors={per_step_trace.errors}",
        )
        collapsed_trace = verify_turn_trace(
            write_unit_trace(
                "collapsed-thought-id",
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Line A", "Line B"],
                client_thoughts="Line A\n\nLine B",
                thought_chunks=2,
                acp_sends=[
                    {
                        "kind": "agent_thought_chunk",
                        "text": "Line A",
                        "messageId": "thought-t1-abcd1235-1",
                    },
                    {
                        "kind": "agent_thought_chunk",
                        "text": "\n\nLine B",
                        "messageId": "thought-t1-abcd1235-1",
                    },
                    {
                        "kind": "agent_message_chunk",
                        "text": "Answer",
                        "messageId": "msg-1",
                    },
                ],
            )
        )
        check(
            "trace_verify_collapsed_thought_message_id_fails",
            not collapsed_trace.ok
            and collapsed_trace.per_step_thought_message_ids is False
            and any(
                "per_step_thought_message_ids" in error
                and "blank-line separator" in error
                for error in collapsed_trace.errors
            ),
            f"ok={collapsed_trace.ok} errors={collapsed_trace.errors}",
        )
        streaming_trace = verify_turn_trace(
            write_unit_trace(
                "streaming-thought-id",
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Planning more"],
                client_thoughts="Planning more",
                thought_chunks=2,
                acp_sends=[
                    {
                        "kind": "agent_thought_chunk",
                        "text": "Planning",
                        "messageId": "thought-t1-abcd1236-1",
                    },
                    {
                        "kind": "agent_thought_chunk",
                        "text": " more",
                        "messageId": "thought-t1-abcd1236-1",
                    },
                    {
                        "kind": "agent_message_chunk",
                        "text": "Answer",
                        "messageId": "msg-1",
                    },
                ],
            )
        )
        check(
            "trace_verify_same_id_streaming_append_allowed",
            streaming_trace.ok
            and streaming_trace.per_step_thought_message_ids is True
            and streaming_trace.final_client_thoughts == "Planning more",
            f"ok={streaming_trace.ok} errors={streaming_trace.errors}",
        )
        generic_post_answer_trace = verify_turn_trace(
            write_unit_trace(
                "generic-post-answer",
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Line A"],
                client_thoughts="Line A",
                thought_chunks=2,
                client_adapter="generic",
                acp_sends=[
                    {
                        "kind": "agent_message_chunk",
                        "text": "Answer",
                        "messageId": "msg-1",
                    },
                    {
                        "kind": "agent_thought_chunk",
                        "text": "Late thought block",
                        "messageId": "thought-generic-1",
                    },
                ],
            )
        )
        check(
            "trace_verify_generic_post_answer_allowed",
            generic_post_answer_trace.ok
            and generic_post_answer_trace.client_adapter == "generic"
            and generic_post_answer_trace.post_answer_thought,
            f"ok={generic_post_answer_trace.ok} errors={generic_post_answer_trace.errors}",
        )
        layered_trace = verify_turn_trace(
            write_unit_trace(
                "layered-trace",
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Line A", "Line B", "late", "Duplicate"],
                client_thoughts="Line A\n\nLine B",
                thought_chunks=2,
                client_adapter="t3",
                obs_extra={
                    "obsSeq": 1,
                    "remyStatusLines": ["Working", "Done"],
                    "remyStatusCount": 2,
                    "goalStatus": "unspecified",
                    "hasElicitationsBlock": False,
                    "browserWaitingForUser": False,
                    "remyTaskComplete": True,
                },
                acp_sends=[
                    {
                        "kind": "agent_thought_chunk",
                        "text": "Line A",
                        "messageId": "thought-t1-abcd1237-1",
                        "source": "f21",
                    },
                    {
                        "kind": "agent_thought_chunk",
                        "text": "Line B",
                        "messageId": "thought-t1-abcd1237-2",
                        "source": "f21",
                    },
                    {
                        "kind": "tool_call",
                        "toolCallId": "call_01_search",
                        "toolKind": "search",
                        "status": "in_progress",
                        "textLen": 12,
                    },
                    {
                        "kind": "tool_call_update",
                        "toolCallId": "call_01_search",
                        "toolKind": "search",
                        "status": "completed",
                        "textLen": 12,
                    },
                    {
                        "kind": "agent_message_chunk",
                        "source": "image",
                        "mimeType": "image/png",
                        "byteSize": 2048,
                        "imageKey": "{{SECRET_cm6vf2na}}",
                        "renderMode": "markdown_file",
                        "textLen": 40,
                    },
                    {
                        "kind": "agent_message_chunk",
                        "text": "Answer",
                        "messageId": "msg-1",
                    },
                ],
                extra_events=[
                    {
                        "type": "engine_event",
                        "obsSeq": 0,
                        "event": "phase_change",
                        "fromPhase": "idle",
                        "toPhase": "streaming",
                        "phase": "streaming",
                        "reason": "db-change",
                    },
                    {
                        "type": "engine_event",
                        "obsSeq": 1,
                        "event": "finish",
                        "emittedLen": 6,
                        "authoritativeLen": 6,
                    },
                    {
                        "type": "presenter_decision",
                        "seq": 1,
                        "obsSeq": 1,
                        "client": "t3",
                        "stream": "thought",
                        "action": "emit",
                        "reason": "emit",
                        "source": "f21",
                        "messageId": "thought-t1-abcd1237-1",
                        "text": "Line A",
                        "textLen": 6,
                        "cumulativeLen": 6,
                        "reflowed": False,
                    },
                    {
                        "type": "presenter_decision",
                        "seq": 2,
                        "obsSeq": 1,
                        "client": "t3",
                        "stream": "answer",
                        "action": "emit",
                        "reason": "emit",
                        "source": None,
                        "messageId": "msg-1",
                        "text": "Answer",
                        "textLen": 6,
                        "cumulativeLen": 6,
                        "reflowed": False,
                    },
                    {
                        "type": "presenter_decision",
                        "seq": 3,
                        "obsSeq": 1,
                        "client": "t3",
                        "stream": "thought",
                        "action": "drop",
                        "reason": "late_thought_after_answer",
                        "source": "f21",
                        "messageId": "thought-t1-abcd1237-2",
                        "text": "late",
                        "textLen": 4,
                        "cumulativeLen": 10,
                        "reflowed": False,
                    },
                    {
                        "type": "presenter_decision",
                        "seq": 4,
                        "obsSeq": 1,
                        "client": "t3",
                        "stream": "thought",
                        "action": "drop",
                        "reason": "duplicate_cross_source",
                        "source": "f21",
                        "messageId": "thought-t1-abcd1237-3",
                        "text": "Duplicate",
                        "textLen": 9,
                        "cumulativeLen": 10,
                        "reflowed": False,
                    },
                    {
                        "type": "presenter_decision",
                        "seq": 5,
                        "obsSeq": 1,
                        "client": "t3",
                        "stream": "status",
                        "action": "drop",
                        "reason": "suppressed_f31_status",
                        "source": "f31",
                        "messageId": "thought-t1-abcd1237-3",
                        "text": "Status: Working",
                        "textLen": 4,
                        "cumulativeLen": 10,
                        "reflowed": False,
                    },
                ],
                end_extra={
                    "statusChunkCount": 0,
                    "presenterDropCount": 3,
                    "finalClientStatus": "",
                    "finalRemyStatusLines": ["Working", "Done"],
                    "finalGoalStatus": "unspecified",
                    "finalHasElicitationsBlock": False,
                    "finalBrowserWaitingForUser": False,
                    "finalRemyTaskComplete": True,
                    "toolCallCount": 1,
                    "toolCallChunkCount": 2,
                    "dbImageCount": 1,
                    "emittedImageCount": 1,
                    "imageChunkCount": 1,
                },
                thought_order_drift=False,
            )
        )
        check(
            "trace_verify_layered_new_schema",
            layered_trace.ok
            and layered_trace.answer_exact_match is True
            and not layered_trace.post_answer_thought
            and layered_trace.per_step_thought_message_ids is True
            and layered_trace.thought_order_drift is False
            and layered_trace.thought_chunk_count == 2
            and layered_trace.status_chunk_count == 0
            and layered_trace.presenter_drop_count == 3
            and layered_trace.suppressed_status_drop_count == 1
            and layered_trace.unexpected_drop_count == 2
            and layered_trace.tool_call_count == 1
            and layered_trace.tool_call_chunk_count == 2
            and layered_trace.db_image_count == 1
            and layered_trace.emitted_image_count == 1
            and layered_trace.image_chunk_count == 1
            and not layered_trace.status_prefix_in_thoughts
            and layered_trace.t3_dropped_thoughts == ["Duplicate", "late"]
            and layered_trace.engine_event_count == 3
            and layered_trace.presenter_decision_count == 11
            and layered_trace.final_client_status == ""
            and layered_trace.final_remy_status_lines == 2,
            f"ok={layered_trace.ok} statusChunks={layered_trace.status_chunk_count} "
            f"drops={layered_trace.presenter_drop_count} "
            f"errors={layered_trace.errors}",
        )
        status_prefix_trace = verify_turn_trace(
            write_unit_trace(
                "status-prefix-leak",
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Status: Working", "Line A"],
                client_thoughts="Status: Working\n\nLine A",
                thought_chunks=2,
                acp_sends=[
                    {
                        "kind": "agent_thought_chunk",
                        "text": "Status: Working",
                        "messageId": "thought-t1-abcd1238-1",
                        "source": "f21",
                    },
                    {
                        "kind": "agent_thought_chunk",
                        "text": "Line A",
                        "messageId": "thought-t1-abcd1238-2",
                        "source": "f21",
                    },
                    {
                        "kind": "agent_message_chunk",
                        "text": "Answer",
                        "messageId": "msg-1",
                    },
                ],
            )
        )
        check(
            "trace_verify_status_prefix_in_thoughts_fails",
            not status_prefix_trace.ok
            and status_prefix_trace.status_prefix_in_thoughts is True
            and any(
                "no_status_prefix_in_thoughts" in error
                for error in status_prefix_trace.errors
            ),
            f"ok={status_prefix_trace.ok} errors={status_prefix_trace.errors}",
        )
        pure_image_trace = verify_turn_trace(
            write_unit_trace(
                "pure-image-turn",
                db_answer="",
                client_answer="",
                db_thoughts=[],
                client_thoughts="",
                thought_chunks=0,
                acp_sends=[
                    {
                        "kind": "agent_message_chunk",
                        "source": "image",
                        "mimeType": "image/png",
                        "byteSize": 4096,
                        "imageKey": "{{SECRET_z2cv05e1}}",
                        "renderMode": "acp_image_block",
                        "textLen": 4096,
                    },
                ],
            )
        )
        check(
            "trace_verify_pure_image_turn_allows_empty_markdown",
            pure_image_trace.ok
            and pure_image_trace.answer_exact_match is True
            and pure_image_trace.db_image_count == 1
            and pure_image_trace.emitted_image_count == 1
            and pure_image_trace.image_chunk_count == 1,
            f"ok={pure_image_trace.ok} errors={pure_image_trace.errors}",
        )
        url_only_image_trace = verify_turn_trace(
            write_unit_trace(
                "url-only-image-turn",
                db_answer="Caption",
                client_answer="Caption",
                db_thoughts=[],
                client_thoughts="",
                thought_chunks=0,
                acp_sends=[
                    {
                        "kind": "agent_message_chunk",
                        "source": "image",
                        "mimeType": None,
                        "byteSize": 0,
                        "imageKey": "url:abcdef0123456789",
                        "renderMode": "markdown_url",
                    },
                    {
                        "kind": "agent_message_chunk",
                        "text": "Caption",
                        "messageId": "msg-url-only",
                    },
                ],
            )
        )
        check(
            "trace_verify_url_only_markdown_image_schema",
            url_only_image_trace.ok
            and url_only_image_trace.answer_exact_match is True
            and url_only_image_trace.status_chunk_count == 0
            and url_only_image_trace.final_client_status == "",
            f"ok={url_only_image_trace.ok} errors={url_only_image_trace.errors}",
        )
        slot_image_trace = verify_turn_trace(
            write_unit_trace(
                "slot-image-duplicate-content",
                db_answer="Caption",
                client_answer="Caption",
                db_thoughts=[],
                client_thoughts="",
                thought_chunks=0,
                acp_sends=[
                    {
                        "kind": "agent_message_chunk",
                        "source": "image",
                        "mimeType": "image/png",
                        "byteSize": 2048,
                        "imageKey": "slot:pk418:f19.f21:0:0",
                        "renderMode": "markdown_file",
                        "textLen": 40,
                    },
                    {
                        "kind": "agent_message_chunk",
                        "text": "Caption",
                        "messageId": "msg-slot-image",
                    },
                ],
                extra_events=[
                    {
                        "type": "presenter_decision",
                        "seq": 99,
                        "obsSeq": 1,
                        "client": "t3",
                        "stream": "image",
                        "action": "drop",
                        "reason": "duplicate_image_content",
                        "source": "image",
                        "messageId": "msg-slot-image",
                        "imageKey": "slot:pk418:f19.f21:0:1",
                        "text": "",
                        "textLen": 0,
                        "cumulativeLen": 0,
                        "reflowed": False,
                    },
                ],
                end_extra={
                    "presenterDropCount": 1,
                    "dbImageCount": 2,
                    "emittedImageCount": 1,
                    "imageChunkCount": 1,
                },
            )
        )
        check(
            "trace_verify_slot_image_key_and_duplicate_content_drop",
            slot_image_trace.ok
            and slot_image_trace.answer_exact_match is True
            and slot_image_trace.presenter_drop_count == 1
            and slot_image_trace.duplicate_image_drop_count == 1
            and slot_image_trace.suppressed_status_drop_count == 0
            and slot_image_trace.unexpected_drop_count == 0
            and slot_image_trace.db_image_count == 2
            and slot_image_trace.emitted_image_count == 1
            and slot_image_trace.image_chunk_count == 1
            and not slot_image_trace.image_leaks,
            f"ok={slot_image_trace.ok} errors={slot_image_trace.errors} "
            f"drops={slot_image_trace.presenter_drop_count} "
            f"dup={slot_image_trace.duplicate_image_drop_count} "
            f"unexpected={slot_image_trace.unexpected_drop_count}",
        )
        slot_image_unexplained_trace = verify_turn_trace(
            write_unit_trace(
                "slot-image-unexplained-gap",
                db_answer="Caption",
                client_answer="Caption",
                db_thoughts=[],
                client_thoughts="",
                thought_chunks=0,
                acp_sends=[
                    {
                        "kind": "agent_message_chunk",
                        "source": "image",
                        "mimeType": "image/png",
                        "byteSize": 2048,
                        "imageKey": "slot:pk418:f19.f21:0:0",
                        "renderMode": "markdown_file",
                        "textLen": 40,
                    },
                    {
                        "kind": "agent_message_chunk",
                        "text": "Caption",
                        "messageId": "msg-slot-image",
                    },
                ],
                end_extra={
                    "presenterDropCount": 0,
                    "dbImageCount": 2,
                    "emittedImageCount": 1,
                    "imageChunkCount": 1,
                },
            )
        )
        check(
            "trace_verify_slot_image_unexplained_gap_still_fails",
            not slot_image_unexplained_trace.ok
            and any(
                "image_count_mismatch" in error
                for error in slot_image_unexplained_trace.errors
            ),
            f"ok={slot_image_unexplained_trace.ok} "
            f"errors={slot_image_unexplained_trace.errors}",
        )
        image_not_emitted_trace = verify_turn_trace(
            write_unit_trace(
                "image-not-emitted",
                db_answer="",
                client_answer="",
                db_thoughts=[],
                client_thoughts="",
                thought_chunks=0,
                end_extra={
                    "dbImageCount": 1,
                    "emittedImageCount": 0,
                    "imageChunkCount": 0,
                },
            )
        )
        check(
            "trace_verify_db_image_without_emission_fails",
            not image_not_emitted_trace.ok
            and any(
                "image_not_emitted" in error
                for error in image_not_emitted_trace.errors
            ),
            f"ok={image_not_emitted_trace.ok} errors={image_not_emitted_trace.errors}",
        )
        base64_leak_trace = verify_turn_trace(
            write_unit_trace(
                "image-base64-leak",
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=[],
                client_thoughts="",
                thought_chunks=0,
                acp_sends=[
                    {
                        "kind": "agent_message_chunk",
                        "text": "Answer",
                        "messageId": "msg-1",
                    },
                ],
                extra_events=[
                    {
                        "type": "acp_send",
                        "seq": 99,
                        "kind": "agent_message_chunk",
                        "source": "image",
                        "text": "data:image/png;base64,"
                        + "A" * 300,
                        "mimeType": "image/png",
                        "byteSize": 300,
                        "imageKey": "{{SECRET_k3r6v1me}}",
                        "renderMode": "acp_image_block",
                        "imageChunkCount": 1,
                        "toolCallChunkCount": 0,
                        "obsSeq": 1,
                    },
                ],
            )
        )
        check(
            "trace_verify_image_base64_leak_fails",
            not base64_leak_trace.ok
            and bool(base64_leak_trace.image_leaks)
            and any(
                "image_base64_leak" in error
                for error in base64_leak_trace.errors
            ),
            f"ok={base64_leak_trace.ok} errors={base64_leak_trace.errors}",
        )
        check(
            "leak_detector",
            find_sentinel_leaks("x BEGIN-Sabc123 y", ["BEGIN-Sabc123", "END-Sabc123"])
            == ["BEGIN-Sabc123"],
            "detects sentinel",
        )
        check(
            "leak_detector_clean",
            find_sentinel_leaks("promptLen=10 answerLen=20", ["BEGIN-Sabc123"]) == [],
            "clean",
        )
        normalized_markdown = (
            "First prose paragraph explains the result.\n\n"
            "Second prose paragraph stays a separate block.\n\n"
            "| Step | Detail |\n"
            "| --- | --- |\n"
            "| Parse | Read frames |\n\n"
            "```swift\n"
            "let a = 1\n"
            "\n"
            "let b = 2\n"
            "```\n"
        )
        normalized_issues = markdown_format_issues(normalized_markdown)
        check(
            "markdown_format_accepts_normalized",
            normalized_issues == []
            and len(markdown_prose_paragraphs(normalized_markdown)) == 2,
            f"issues={normalized_issues} "
            f"paragraphs={markdown_prose_paragraphs(normalized_markdown)}",
        )
        corrupted_table = (
            "Intro paragraph.\n\n"
            "| Step | Detail |\n"
            "\n"
            "| --- | --- |\n"
            "| Parse | Read frames |\n"
        )
        corrupted_issues = markdown_format_issues(corrupted_table)
        check(
            "markdown_format_rejects_split_table_header",
            any(
                "table header" in issue and "delimiter" in issue
                for issue in corrupted_issues
            ),
            f"issues={corrupted_issues}",
        )
        split_rows = (
            "| Step | Detail |\n"
            "| --- | --- |\n"
            "| Parse | Read frames |\n"
            "\n"
            "| Stream | Emit chunks |\n"
        )
        split_row_issues = markdown_format_issues(split_rows)
        check(
            "markdown_format_rejects_split_table_rows",
            any("table rows split" in issue for issue in split_row_issues),
            f"issues={split_row_issues}",
        )
        collapsed_prose = (
            "First prose paragraph.\n"
            "Second prose paragraph.\n\n"
            "| Step | Detail |\n"
            "| --- | --- |\n"
            "| Parse | Read frames |\n"
        )
        collapsed_issues = markdown_format_issues(collapsed_prose)
        check(
            "markdown_format_rejects_collapsed_prose",
            any("prose paragraph collapsed" in issue for issue in collapsed_issues),
            f"issues={collapsed_issues}",
        )
        intact_code = '```swift\nlet message = "streamed"\nprint(message)\n```\n'
        broken_code = '```swift\nlet message = "streamed"\n\nprint(message)\n```\n'
        check(
            "markdown_code_adjacency_gate",
            code_block_has_adjacent_lines(
                markdown_code_blocks(intact_code),
                'let message = "streamed"',
                "print(message)",
            )
            and not code_block_has_adjacent_lines(
                markdown_code_blocks(broken_code),
                'let message = "streamed"',
                "print(message)",
            ),
            "detects blank line inserted between code lines",
        )
        pipeless_table = "Name | Value\n--- | ---\nA | B\n"
        check(
            "markdown_format_accepts_pipeless_table",
            markdown_format_issues(pipeless_table) == []
            and has_markdown_table(pipeless_table)
            and table_header_delimiter_contiguous(pipeless_table),
            f"issues={markdown_format_issues(pipeless_table)}",
        )
        list_cont = "- item\n  continued line\nSecond paragraph.\n\n"
        check(
            "markdown_prose_skips_list_continuation",
            "prose paragraph collapsed" not in " ".join(markdown_format_issues(list_cont)),
            f"issues={markdown_format_issues(list_cont)}",
        )
        math_block = "Before.\n\n\\[\na = 1\n\\]\n\nAfter.\n"
        check(
            "markdown_prose_skips_bracket_math",
            "prose paragraph collapsed" not in " ".join(markdown_format_issues(math_block)),
            f"issues={markdown_format_issues(math_block)}",
        )
        hard_break = "First sentence ends.  \nSecond line.\n\n"
        check(
            "markdown_prose_skips_hard_break",
            "prose paragraph collapsed" not in " ".join(markdown_format_issues(hard_break)),
            f"issues={markdown_format_issues(hard_break)}",
        )

        # Verify build_env strips GEMINI_TASK_ACP_BRIDGE_LOG and run_preflight rejects exit-0 unready doctor JSON.
        saved_bridge_env = os.environ.get("GEMINI_TASK_ACP_BRIDGE_LOG")
        try:
            os.environ["GEMINI_TASK_ACP_BRIDGE_LOG"] = "/tmp/host-bridge-should-be-stripped.log"
            built_env = build_env(ctx)
            check(
                "build_env_strips_bridge_log_override",
                "GEMINI_TASK_ACP_BRIDGE_LOG" not in built_env,
                f"GEMINI_TASK_ACP_BRIDGE_LOG={built_env.get('GEMINI_TASK_ACP_BRIDGE_LOG')!r}",
            )
        finally:
            if saved_bridge_env is None:
                os.environ.pop("GEMINI_TASK_ACP_BRIDGE_LOG", None)
            else:
                os.environ["GEMINI_TASK_ACP_BRIDGE_LOG"] = saved_bridge_env

        unready_bin = ctx.sandbox_dir / "fake-unready-doctor"
        unready_bin.write_text(
            "#!/usr/bin/env python3\n"
            "import json, sys\n"
            "print(json.dumps({'ok': False, 'ready': False, 'accessibilityTrusted': False, "
            "'geminiInstalled': True, 'geminiRunning': True, 'mainWindow': True, "
            "'screenLocked': False, 'displayAsleep': False, 'storeReadable': True}))\n"
            "sys.exit(0)\n",
            encoding="utf-8",
        )
        os.chmod(unready_bin, 0o755)
        import unittest.mock as _umock
        with _umock.patch("live_e2e.runner.subprocess.run") as mock_subproc:
            def _fake_subproc(cmd, *pargs, **pkwargs):
                if cmd and cmd[0] == "pgrep":
                    return subprocess.CompletedProcess(cmd, 0, stdout="12345\n", stderr="")
                return subprocess.CompletedProcess(
                    cmd,
                    0,
                    stdout=json.dumps({
                        "ok": False,
                        "ready": False,
                        "accessibilityTrusted": False,
                        "geminiInstalled": True,
                        "geminiRunning": True,
                        "mainWindow": True,
                        "screenLocked": False,
                        "displayAsleep": False,
                        "storeReadable": True,
                    }),
                    stderr="",
                )
            mock_subproc.side_effect = _fake_subproc
            pf_unready = run_preflight(ctx, unready_bin)
            check(
                "preflight_rejects_exit0_unready_doctor",
                pf_unready.get("ok") is False
                and "accessibilityTrusted=False" in str(pf_unready.get("error")),
                f"pf_unready={pf_unready}",
            )

        if failures:
            print("SELF-TEST FAILED", file=sys.stderr)
            for item in failures:
                print(f" - {item}", file=sys.stderr)
            if args.json:
                print(json.dumps(summary, ensure_ascii=False, indent=2))
            return 1
        artifacts_note = (
            f"artifacts in {ctx.run_dir}"
            if args.keep_sandbox
            else "artifacts cleaned; pass --keep-sandbox to retain"
        )
        ctx.progress(
            f"SELFTEST PASS ({summary['passed']}/{len(summary['cases'])}) {artifacts_note}"
        )
        if args.json:
            print(json.dumps(summary, ensure_ascii=False, indent=2))
        else:
            print_human_summary(summary)
            print(
                f"Self-test passed: {summary['passed']}/{len(summary['cases'])} cases; "
                f"{artifacts_note}"
            )
        return 0
    except Exception as exc:
        ctx.log(f"SELFTEST fatal {type(exc).__name__}: {exc}")
        print(f"SELF-TEST FAILED: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 1
    finally:
        cleanup_sandbox(ctx)
        ctx.close()
        if not failures and not args.keep_sandbox:
            import shutil

            shutil.rmtree(ctx.run_dir, ignore_errors=True)
