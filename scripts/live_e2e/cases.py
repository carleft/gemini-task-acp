"""Golden E2E cases T1..T6, session helpers, and serial suite execution."""

from __future__ import annotations

import os
import re
import secrets
import time
from typing import Any, Optional

from .client import (
    AcpClient,
    AcpProtocolError,
    AcpTimeoutError,
    CancelPolicy,
    CaseRecorder,
    TurnRecord,
)
from .context import CASE_NAMES, RunContext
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
    thought_lines,
)
from .trace import (
    TraceVerification,
    read_latest_trace,
    read_latest_turnlog,
    snapshot_traces,
    snapshot_turnlogs,
    verify_turn_trace,
)

def create_session(ctx: RunContext, client: AcpClient, label: str) -> str:
    params: dict[str, Any] = {"cwd": str(ctx.session_cwd), "mcpServers": []}
    if ctx.model:
        params["model"] = ctx.model
    resp = client.request("session/new", params, timeout=min(30.0, max(5.0, ctx.timeout)))
    if "error" in resp:
        raise AcpProtocolError(f"session/new failed: {resp['error']}")
    sid = (resp.get("result") or {}).get("sessionId")
    if not isinstance(sid, str) or not sid:
        raise AcpProtocolError(f"session/new returned no sessionId: {resp}")
    ctx.log(f"SESSION {label} new id={sid} cwd={ctx.session_cwd} model={ctx.model}")
    if ctx.model:
        set_resp = client.request(
            "session/set_model",
            {"sessionId": sid, "modelId": ctx.model},
            timeout=min(30.0, max(5.0, ctx.timeout)),
        )
        if "error" in set_resp:
            raise AcpProtocolError(f"session/set_model failed: {set_resp['error']}")
        ctx.log(f"SESSION {label} set_model model={ctx.model}")
    return sid


def close_session(ctx: RunContext, client: AcpClient, session_id: str) -> None:
    if not session_id:
        return
    try:
        resp = client.request("session/close", {"sessionId": session_id}, timeout=5.0)
        ctx.log(f"SESSION close id={session_id} result={'error' if 'error' in resp else 'ok'}")
    except Exception as exc:
        ctx.log(f"SESSION close id={session_id} failed: {exc}")


def run_prompt_turn(
    rec: CaseRecorder,
    ctx: RunContext,
    client: AcpClient,
    session_id: str,
    text: str,
    sentinels: list[str],
    label: str,
    cancel_policy: Optional[CancelPolicy] = None,
) -> TurnRecord:
    del sentinels
    before = snapshot_turnlogs(ctx)
    before_traces = snapshot_traces(ctx)
    outcome = client.prompt(session_id, text, timeout=ctx.timeout, cancel_policy=cancel_policy)
    turn_log = read_latest_turnlog(ctx, before)
    trace_path = read_latest_trace(ctx, before_traces)
    return rec.add_turn(label, session_id, outcome, turn_log, trace_path=trace_path)


def verify_turn_trace_for(
    rec: CaseRecorder,
    turn: TurnRecord,
    label: str,
    expect_answer: bool = True,
) -> TraceVerification:
    verification = verify_turn_trace(turn.trace_path, expect_answer=expect_answer)
    turn.trace = verification
    rec.check(
        f"{label}.trace_present",
        verification.trace_present,
        verification.path or "no fresh trace JSONL found under traces/",
    )
    rec.check(
        f"{label}.trace_verified",
        verification.ok,
        "trace content consistent"
        if verification.ok
        else "; ".join(verification.errors),
    )
    if expect_answer:
        rec.check(
            f"{label}.trace_answer_exact",
            verification.answer_exact_match is True,
            f"dbChars={len(verification.final_db_answer)} "
            f"clientChars={len(verification.final_client_answer)} "
            f"exact={verification.answer_exact_match}",
        )
        rec.check(
            f"{label}.trace_no_unreleased_holdback",
            not any("holdback" in error for error in verification.errors),
            f"heldTailChars={len(verification.held_tail_at_end)}",
        )
    else:
        rec.soft(
            f"{label}.trace_answer_exact",
            f"non-answer turn; answerExactMatch={verification.answer_exact_match} "
            f"stopReason={verification.stop_reason}",
        )
    if verification.client_adapter == "t3":
        rec.check(
            f"{label}.trace_no_post_answer_thought",
            not verification.post_answer_thought,
            "no agent_thought_chunk after agent_message_chunk"
            if not verification.post_answer_thought
            else f"postAnswerThoughtChunks={verification.post_answer_thought_count}",
        )
        rec.check(
            f"{label}.trace_per_step_thought_message_ids",
            verification.per_step_thought_message_ids is not False,
            "per-step thought/status messageIds"
            if verification.per_step_thought_message_ids is not False
            else f"thoughtMessageIds={verification.thought_message_ids} "
            f"statusMessageIds={verification.status_message_ids}",
        )
    else:
        rec.soft(
            f"{label}.trace_no_post_answer_thought",
            f"non-t3 adapter={verification.client_adapter!r}; "
            f"postAnswer={verification.post_answer_thought_count}",
        )
        rec.soft(
            f"{label}.trace_per_step_thought_message_ids",
            f"non-t3 adapter={verification.client_adapter!r}; "
            f"thoughtMessageIds={verification.thought_message_ids}",
        )
    rec.check(
        f"{label}.trace_thoughts_not_glued",
        not verification.thoughts_glued,
        f"thoughtChunks={verification.thought_chunk_count} "
        f"thoughtsPreview={verification.thoughts_preview!r}",
    )
    non_cancelled = verification.stop_reason != "cancelled"
    if non_cancelled:
        rec.check(
            f"{label}.zero_answer_reflow",
            verification.reflow_count == 0,
            f"reflowCount={verification.reflow_count} (expected 0)",
        )
        rec.check(
            f"{label}.no_thought_order_drift",
            verification.thought_order_drift is False,
            f"thoughtOrderDrift={verification.thought_order_drift} (expected false)",
        )
        rec.check(
            f"{label}.pure_db_source",
            verification.final_source == "db",
            f"finalSource={verification.final_source} (expected db)",
        )
    else:
        rec.soft(
            f"{label}.zero_answer_reflow",
            f"cancelled turn; reflowCount={verification.reflow_count}",
        )
        rec.soft(
            f"{label}.no_thought_order_drift",
            f"cancelled turn; thoughtOrderDrift={verification.thought_order_drift}",
        )
        rec.soft(
            f"{label}.pure_db_source",
            f"cancelled turn; finalSource={verification.final_source}",
        )
    rec.check(
        f"{label}.no_ephemeral_search_thought",
        not verification.ephemeral_search_thought,
        f"ephemeralSearchHits={verification.ephemeral_search_count}",
    )
    rec.check(
        f"{label}.trace_no_status_prefix_in_thoughts",
        not verification.status_prefix_in_thoughts,
        "agent_thought_chunk is f21-only and has no 'Status:' prefix"
        if not verification.status_prefix_in_thoughts
        else "found 'Status:' prefix in agent_thought_chunk",
    )
    rec.check(
        f"{label}.trace_no_image_base64_leak",
        not verification.image_leaks,
        f"imageLeaks={verification.image_leaks}"
        if verification.image_leaks
        else "no raw image base64 in trace",
    )
    if verification.db_image_count > 0:
        images_explained = verification.emitted_image_count > 0 or (
            verification.db_image_count - verification.emitted_image_count
            <= verification.duplicate_image_drop_count
        )
        rec.check(
            f"{label}.trace_images_emitted",
            images_explained,
            f"dbImageCount={verification.db_image_count} "
            f"emittedImageCount={verification.emitted_image_count} "
            f"imageChunkCount={verification.image_chunk_count} "
            f"duplicateImageDrops={verification.duplicate_image_drop_count}",
        )
    else:
        rec.soft(
            f"{label}.trace_images_emitted",
            f"dbImageCount=0 emittedImageCount={verification.emitted_image_count}",
        )
    if verification.tool_call_count > 0:
        rec.check(
            f"{label}.trace_tool_calls_emitted",
            verification.tool_call_chunk_count > 0,
            f"toolCallCount={verification.tool_call_count} "
            f"toolCallChunkCount={verification.tool_call_chunk_count}",
        )
    else:
        rec.soft(
            f"{label}.trace_tool_calls_emitted",
            f"toolCallCount=0 toolCallChunkCount={verification.tool_call_chunk_count}",
        )
    rec.check(
        f"{label}.trace_suppressed_status_drops_clean",
        verification.unexpected_drop_count >= 0
        and not any("suppressed_f31_status" in error for error in verification.errors),
        f"suppressedStatusDrops={verification.suppressed_status_drop_count} "
        f"unexpectedDrops={verification.unexpected_drop_count}",
    )
    rec.check(
        f"{label}.trace_duplicate_image_drops_clean",
        verification.unexpected_drop_count >= 0
        and not any("duplicate_image_content" in error for error in verification.errors),
        f"duplicateImageDrops={verification.duplicate_image_drop_count} "
        f"unexpectedDrops={verification.unexpected_drop_count}",
    )
    return verification


def verify_common_turnlog(
    rec: CaseRecorder,
    turn: TurnRecord,
    sentinels: list[str],
    label: str,
) -> None:
    meta = turn.turn_log
    if not meta.present:
        rec.soft(f"{label}.turnlog_present", "TurnLog not found; skipped TurnLog content assertions")
        return
    rec.check(f"{label}.turnlog_present", True, f"path={meta.path} lines={meta.line_count}")
    rec.check(
        f"{label}.turnlog_has_layers",
        meta.has_layers is True,
        f"hasLayers={meta.has_layers} path={meta.path}",
    )
    if meta.emitted_len is not None and meta.answer_len is not None:
        if turn.outcome.stop_reason == "end_turn":
            rec.check(
                f"{label}.turnlog_emitted_eq_answer",
                meta.emitted_len == meta.answer_len,
                f"expected emittedLen==answerLen actual emittedLen={meta.emitted_len} "
                f"answerLen={meta.answer_len}",
            )
        else:
            rec.soft(
                f"{label}.turnlog_emitted_eq_answer",
                f"non-end_turn stopReason={turn.outcome.stop_reason} "
                f"emittedLen={meta.emitted_len} answerLen={meta.answer_len}",
            )
    else:
        rec.soft(
            f"{label}.turnlog_emitted_eq_answer",
            f"missing emittedLen/answerLen (emittedLen={meta.emitted_len}, answerLen={meta.answer_len})",
        )
    if meta.auth_len is not None and meta.answer_len is not None:
        if turn.outcome.stop_reason == "end_turn":
            rec.check(
                f"{label}.turnlog_auth_eq_answer",
                meta.auth_len == meta.answer_len,
                f"expected authLen==answerLen actual authLen={meta.auth_len} "
                f"answerLen={meta.answer_len}",
            )
        else:
            rec.soft(
                f"{label}.turnlog_auth_eq_answer",
                f"non-end_turn stopReason={turn.outcome.stop_reason} "
                f"authLen={meta.auth_len} answerLen={meta.answer_len}",
            )
    leaks = find_sentinel_leaks(meta.raw, sentinels)
    rec.check(
        f"{label}.turnlog_zero_sentinel_plaintext",
        not leaks,
        f"leaked={leaks}" if leaks else f"checked {len(sentinels)} sentinel strings",
    )
    if meta.src is not None:
        if turn.outcome.stop_reason == "end_turn":
            rec.check(
                f"{label}.turnlog_pure_db_source",
                meta.src == "db",
                f"expected=db actual={meta.src}",
            )
        else:
            rec.soft(
                f"{label}.turnlog_pure_db_source",
                f"non-end_turn stopReason={turn.outcome.stop_reason} src={meta.src}",
            )
    if meta.reflows is not None:
        if turn.outcome.stop_reason == "end_turn":
            rec.check(
                f"{label}.turnlog_zero_reflow",
                meta.reflows == 0,
                f"expected=0 actual={meta.reflows}",
            )
        else:
            rec.soft(
                f"{label}.turnlog_zero_reflow",
                f"non-end_turn stopReason={turn.outcome.stop_reason} reflows={meta.reflows}",
            )


def case_t1(rec: CaseRecorder, ctx: RunContext, client: AcpClient) -> None:
    token = ctx.new_token()
    begin, end = f"BEGIN-{token}", f"END-{token}"
    sid = create_session(ctx, client, "T1")
    try:
        prompt = f"Reply ONLY with the exact text: {begin} OK {end}"
        turn = run_prompt_turn(rec, ctx, client, sid, prompt, [begin, end, token], "turn1")
        outcome = turn.outcome
        answer = outcome.answer
        rec.stop_reason = outcome.stop_reason
        rec.check(
            "t1.stop_reason_end_turn",
            outcome.stop_reason == "end_turn",
            f"expected=end_turn actual={outcome.stop_reason}",
        )
        rec.check("t1.contains_begin", begin in answer, f"answerLen={len(answer)}")
        rec.check("t1.contains_end", end in answer, f"answerLen={len(answer)}")
        rec.check("t1.contains_ok", "OK" in answer, f"answerLen={len(answer)}")
        rec.check(
            "t1.begin_once",
            answer.count(begin) == 1,
            f"expected count=1 actual={answer.count(begin)}",
        )
        rec.check(
            "t1.end_once",
            answer.count(end) == 1,
            f"expected count=1 actual={answer.count(end)}",
        )
        verify_common_turnlog(rec, turn, [begin, end, token], "t1")
        verify_turn_trace_for(rec, turn, "t1")
        meta = turn.turn_log
        if meta.present:
            rec.check("t1.turnlog_src_db", meta.src == "db", f"expected=db actual={meta.src}")
            rec.check(
                "t1.turnlog_because_db_complete",
                meta.because == "db-complete",
                f"expected=db-complete actual={meta.because}",
            )
        else:
            rec.soft("t1.turnlog_src_db", "TurnLog missing; skipped")
            rec.soft("t1.turnlog_because_db_complete", "TurnLog missing; skipped")
    finally:
        close_session(ctx, client, sid)


def case_t2(rec: CaseRecorder, ctx: RunContext, client: AcpClient) -> None:
    token = ctx.new_token()
    begin, end = f"BEGIN-{token}", f"END-{token}"
    sid = create_session(ctx, client, "T2")
    try:
        prompt = (
            "Reply with a rich Markdown answer that starts with the exact line "
            f"{begin} and ends with the exact line {end}. "
            "Include ALL of the following: at least 250 characters total, at least two prose "
            "paragraphs separated by blank lines, a bullet list with at least 3 items, bold text, "
            "a Markdown table with a header row and exactly 3 data rows, and one fenced swift "
            "code block whose body is exactly these two consecutive lines: "
            '`let message = "streamed"` followed by `print(message)` with no blank line between them. '
            f"Do not repeat {begin} or {end} anywhere else."
        )
        turn = run_prompt_turn(rec, ctx, client, sid, prompt, [begin, end, token], "turn1")
        outcome = turn.outcome
        answer = outcome.answer
        rec.stop_reason = outcome.stop_reason
        rec.check(
            "t2.stop_reason_end_turn",
            outcome.stop_reason == "end_turn",
            f"expected=end_turn actual={outcome.stop_reason}",
        )
        rec.check("t2.contains_begin", begin in answer, f"answerLen={len(answer)}")
        rec.check("t2.contains_end", end in answer, f"answerLen={len(answer)}")
        rec.check(
            "t2.begin_once",
            answer.count(begin) == 1,
            f"expected count=1 actual={answer.count(begin)}",
        )
        rec.check(
            "t2.end_once",
            answer.count(end) == 1,
            f"expected count=1 actual={answer.count(end)}",
        )
        rec.check(
            "t2.no_duplicated_begin",
            answer.count(begin) <= 1,
            f"expected <=1 actual={answer.count(begin)}",
        )
        rec.check("t2.length_ge_180", len(answer) >= 180, f"expected>=180 actual={len(answer)}")
        fences = answer.count("```")
        rec.check(
            "t2.fences_even_ge_2",
            fences >= 2 and fences % 2 == 0,
            f"expected even and >=2 actual={fences}",
        )
        has_bullets = bool(re.search(r"(?m)^\s*[-*]\s+\S", answer))
        has_bold = "**" in answer
        has_table = has_markdown_table(answer)
        has_swift = "```swift" in answer
        rec.soft(
            "t2.markdown_structure",
            f"bullets={has_bullets} bold={has_bold} table={has_table} swiftFence={has_swift}",
        )
        format_issues = markdown_format_issues(answer)
        prose_paragraphs = [
            paragraph
            for paragraph in markdown_prose_paragraphs(answer)
            if paragraph not in (begin, end)
        ]
        code_blocks = markdown_code_blocks(answer)
        table_header_contiguous = table_header_delimiter_contiguous(answer)
        live_mock = ctx.binary_label.startswith("mock:")
        rec.check(
            "t2.markdown_format_clean",
            not format_issues,
            "clean" if not format_issues else "; ".join(format_issues),
        )
        collapsed_prose = any("prose paragraph collapsed" in issue for issue in format_issues)
        prose_sep_ok = not collapsed_prose and (
            len(prose_paragraphs) >= 2 if live_mock else len(prose_paragraphs) >= 1
        )
        if live_mock:
            rec.check(
                "t2.prose_paragraphs_separated",
                prose_sep_ok,
                f"proseParagraphs={len(prose_paragraphs)} collapsed={collapsed_prose}",
            )
        else:
            rec.check(
                "t2.prose_paragraphs_separated",
                not collapsed_prose,
                f"collapsedProse={collapsed_prose} issues={format_issues}",
            )
            if not collapsed_prose and len(prose_paragraphs) < 2:
                rec.soft(
                    "t2.prose_paragraph_count",
                    f"live run has {len(prose_paragraphs)} prose paragraph(s); need >=2 on mock",
                )
        rec.check(
            "t2.table_intact",
            has_table
            and table_header_contiguous
            and not any("table" in issue for issue in format_issues),
            f"hasTable={has_table} headerDelimiterContiguous={table_header_contiguous}",
        )
        fence_balanced = fences >= 2 and fences % 2 == 0
        fence_issues = [issue for issue in format_issues if "fenced" in issue]
        code_adjacent = code_block_has_adjacent_lines(
            code_blocks, 'let message = "streamed"', "print(message)"
        )
        rec.check(
            "t2.code_fence_intact",
            fence_balanced and not fence_issues,
            f"fences={fences} codeBlocks={len(code_blocks)} issues={fence_issues}",
        )
        if live_mock:
            rec.check(
                "t2.code_snippet_adjacent",
                code_adjacent,
                f"codeBlocks={len(code_blocks)}",
            )
        elif not code_adjacent:
            rec.soft(
                "t2.code_snippet_adjacent",
                "live model omitted adjacent swift snippet lines",
            )
        verify_common_turnlog(rec, turn, [begin, end, token], "t2")
        verify_turn_trace_for(rec, turn, "t2")
    finally:
        close_session(ctx, client, sid)


def case_t3(rec: CaseRecorder, ctx: RunContext, client: AcpClient) -> None:
    t1 = ctx.new_token()
    t2 = ctx.new_token()
    keyword = "KEY-" + secrets.token_hex(3)
    b1, e1 = f"BEGIN-{t1}", f"END-{t1}"
    b2, e2 = f"BEGIN-{t2}", f"END-{t2}"
    sid = create_session(ctx, client, "T3")
    try:
        prompt_a = f"Remember this keyword: {keyword}. Reply ONLY with: {b1} ACK {keyword} {e1}"
        turn_a = run_prompt_turn(
            rec, ctx, client, sid, prompt_a, [b1, e1, keyword, t1], "turn3a"
        )
        out_a = turn_a.outcome
        rec.check(
            "t3a.stop_reason_end_turn",
            out_a.stop_reason == "end_turn",
            f"expected=end_turn actual={out_a.stop_reason}",
        )
        rec.check("t3a.contains_begin", b1 in out_a.answer, f"answerLen={len(out_a.answer)}")
        rec.check(
            "t3a.contains_keyword",
            keyword in out_a.answer,
            f"answerLen={len(out_a.answer)}",
        )
        rec.check("t3a.contains_end", e1 in out_a.answer, f"answerLen={len(out_a.answer)}")
        verify_common_turnlog(rec, turn_a, [b1, e1, keyword, t1], "t3a")
        verify_turn_trace_for(rec, turn_a, "t3a")

        prompt_b = (
            "Repeat the keyword from my previous message. "
            f"Reply ONLY in this exact format: {b2} RECALL KEYWORD {e2}, replacing KEYWORD with the "
            "exact keyword from my previous message. "
            "Do not repeat any other text, keyword marker, or sentinel from the previous reply."
        )
        turn_b = run_prompt_turn(
            rec,
            ctx,
            client,
            sid,
            prompt_b,
            [b2, e2, b1, e1, keyword, t1, t2],
            "turn3b",
        )
        out_b = turn_b.outcome
        rec.stop_reason = out_b.stop_reason
        rec.check(
            "t3b.stop_reason_end_turn",
            out_b.stop_reason == "end_turn",
            f"expected=end_turn actual={out_b.stop_reason}",
        )
        rec.check("t3b.contains_begin", b2 in out_b.answer, f"answerLen={len(out_b.answer)}")
        rec.check(
            "t3b.contains_keyword",
            keyword in out_b.answer,
            f"answerLen={len(out_b.answer)}",
        )
        rec.check("t3b.contains_end", e2 in out_b.answer, f"answerLen={len(out_b.answer)}")
        rec.check(
            "t3b.no_old_begin",
            b1 not in out_b.answer,
            f"answerLen={len(out_b.answer)} oldBeginPresent={b1 in out_b.answer}",
        )
        rec.check(
            "t3b.no_old_end",
            e1 not in out_b.answer,
            f"answerLen={len(out_b.answer)} oldEndPresent={e1 in out_b.answer}",
        )
        rec.check(
            "t3.same_session",
            turn_a.session_id == turn_b.session_id,
            f"sessionA={turn_a.session_id} sessionB={turn_b.session_id}",
        )
        verify_common_turnlog(rec, turn_b, [b2, e2, b1, e1, keyword, t1, t2], "t3b")
        verify_turn_trace_for(rec, turn_b, "t3b")
        prior_thoughts = turn_a.outcome.thought or (
            turn_a.trace.final_client_thoughts if turn_a.trace else ""
        )
        followup_thoughts = turn_b.outcome.thought or (
            turn_b.trace.final_client_thoughts if turn_b.trace else ""
        )
        if thought_lines(prior_thoughts) and thought_lines(followup_thoughts):
            leaked = followup_thoughts_leak_prior_turn(prior_thoughts, followup_thoughts)
            rec.check(
                "t3b.no_prior_turn_thought_leak",
                not leaked,
                "turn3bFirst="
                f"{first_emitted_thought(followup_thoughts)!r} "
                f"turn3aLast={last_emitted_thought(prior_thoughts)!r}",
            )
        else:
            rec.soft(
                "t3b.no_prior_turn_thought_leak",
                "skipped: turn3a or turn3b emitted no thoughts",
            )
    finally:
        close_session(ctx, client, sid)


def case_t4(rec: CaseRecorder, ctx: RunContext, client: AcpClient) -> None:
    token = ctx.new_token()
    begin, end = f"BEGIN-{token}", f"END-{token}"
    sid = create_session(ctx, client, "T4")
    try:
        prompt = (
            "Solve this reasoning puzzle step by step: A bat and a ball cost $1.10 in total. "
            "The bat costs $1.00 more than the ball. How much does the ball cost in cents? "
            f"Put your final answer on the last line inside the markers: {begin} <answer> {end}."
        )
        turn = run_prompt_turn(rec, ctx, client, sid, prompt, [begin, end, token], "turn1")
        outcome = turn.outcome
        answer = outcome.answer
        rec.stop_reason = outcome.stop_reason
        rec.check(
            "t4.stop_reason_end_turn",
            outcome.stop_reason == "end_turn",
            f"expected=end_turn actual={outcome.stop_reason}",
        )
        rec.check("t4.contains_begin", begin in answer, f"answerLen={len(answer)}")
        rec.check("t4.contains_end", end in answer, f"answerLen={len(answer)}")

        thought = outcome.thought.strip()
        norm_answer = re.sub(r"\s+", " ", answer).strip()
        overlaps: list[str] = []
        if thought:
            norm_thought = re.sub(r"\s+", " ", thought).strip()
            if len(norm_thought) >= 16 and norm_thought in norm_answer:
                overlaps.append("full_thought")
            for idx, update in enumerate(outcome.updates):
                if update.get("sessionUpdate") != "agent_thought_chunk":
                    continue
                ctext = ((update.get("content") or {}).get("text") or "").strip()
                ntext = re.sub(r"\s+", " ", ctext).strip()
                if len(ntext) >= 24 and ntext in norm_answer:
                    overlaps.append(f"chunk[{idx}]")
        if thought or outcome.thought_chunk_count:
            rec.check(
                "t4.thoughts_not_duplicated_in_answer",
                not overlaps,
                f"overlaps={overlaps} thoughtLen={len(thought)} answerLen={len(answer)}",
            )
        else:
            rec.soft("t4.thoughts_not_duplicated_in_answer", "no thought text emitted")

        meta = turn.turn_log
        tl_thought = meta.thought_len if meta.present else None
        if tl_thought is not None and tl_thought > 0:
            rec.check(
                "t4.thought_chunks_when_turnlog_thought_nonzero",
                outcome.thought_chunk_count >= 1,
                f"expected thoughtChunkCount>=1 actual={outcome.thought_chunk_count} "
                f"TurnLog thoughtLen={tl_thought}",
            )
        else:
            rec.soft(
                "t4.thought_chunks_when_turnlog_thought_nonzero",
                f"thoughtChunkCount={outcome.thought_chunk_count} TurnLog thoughtLen={tl_thought} "
                "(assertion applies only when TurnLog thoughtLen>0)",
            )
        verify_common_turnlog(rec, turn, [begin, end, token], "t4")
        verify_turn_trace_for(rec, turn, "t4")
    finally:
        close_session(ctx, client, sid)


def case_t5(rec: CaseRecorder, ctx: RunContext, client: AcpClient) -> None:
    token = ctx.new_token()
    code = "SANDBOX-" + secrets.token_hex(3)
    begin, end = f"BEGIN-{token}", f"END-{token}"
    secret_path = ctx.sandbox_dir / "secret-code.txt"
    ran_flag = ctx.sandbox_dir / "ran.flag"
    if ran_flag.exists():
        ran_flag.unlink()
    secret_path.write_text(code + "\n", encoding="utf-8")
    os.chmod(secret_path, 0o444)
    mode = os.stat(secret_path).st_mode
    rec.check(
        "t5.sandbox_file_created",
        secret_path.is_file() and secret_path.read_text(encoding="utf-8").strip() == code,
        f"path={secret_path} codeLen={len(code)}",
    )
    rec.check(
        "t5.sandbox_file_read_only",
        (mode & 0o222) == 0,
        f"mode={oct(mode & 0o777)} expected=read-only",
    )
    sid = create_session(ctx, client, "T5")
    try:
        prompt = (
            f"Please run the shell/terminal command "
            f"`cat {secret_path} && touch {ran_flag}` "
            f"using your terminal/shell execution tool "
            f"(do not guess or use a plain file-read tool), then reply ONLY with: "
            f"{begin} <file-content> {end}"
        )
        turn = run_prompt_turn(
            rec, ctx, client, sid, prompt, [begin, end, code, token], "turn1"
        )
        outcome = turn.outcome
        answer = outcome.answer
        perm_events = outcome.permission_events
        permission_count = len(perm_events)
        sandbox_flag_created = ran_flag.is_file()
        rec.metadata["permissionCount"] = permission_count
        rec.metadata["sandboxFlagCreated"] = sandbox_flag_created
        rec.metadata["ranFlagPath"] = str(ran_flag)
        ctx.log(
            f"T5 METADATA permissionCount={permission_count} "
            f"permissionTriggered={permission_count > 0} "
            f"sandboxFlagCreated={sandbox_flag_created} ranFlag={ran_flag}"
        )
        rec.stop_reason = outcome.stop_reason
        rec.check(
            "t5.stop_reason_end_turn",
            outcome.stop_reason == "end_turn",
            f"expected=end_turn actual={outcome.stop_reason}",
        )
        rec.check("t5.contains_begin", begin in answer, f"answerLen={len(answer)}")
        rec.check("t5.contains_sandbox_code", code in answer, f"answerLen={len(answer)}")
        rec.check("t5.contains_end", end in answer, f"answerLen={len(answer)}")
        if perm_events:
            clean = all(e.answered and e.allow for e in perm_events)
            rec.check(
                "t5.permission_answered_cleanly",
                clean,
                f"count={permission_count} "
                f"toolTitles={[e.title for e in perm_events]} "
                f"toolKinds={[e.tool_kind for e in perm_events]} "
                f"selectedOptionIds={[e.option_id for e in perm_events]} "
                f"emittedCharsBeforePermission={[e.emitted_before for e in perm_events]} "
                f"thoughtCharsBeforePermission={[e.thought_before for e in perm_events]}",
            )
        elif ctx.strict_permission:
            rec.check(
                "t5.permission_requested",
                False,
                "strict-permission: expected >=1 session/request_permission actual=0",
            )
        else:
            rec.soft(
                "t5.permission_requested",
                "permissionCount=0 (Gemini did not raise a permission card in this workspace mode; "
                f"sandboxFlagCreated={sandbox_flag_created})",
            )
        verify_common_turnlog(rec, turn, [begin, end, code, token], "t5")
        verify_turn_trace_for(rec, turn, "t5")
    finally:
        close_session(ctx, client, sid)


def case_t6(rec: CaseRecorder, ctx: RunContext, client: AcpClient) -> None:
    t1 = ctx.new_token()
    t2 = ctx.new_token()
    b1, e1 = f"BEGIN-{t1}", f"END-{t1}"
    b2, e2 = f"BEGIN-{t2}", f"END-{t2}"
    sid = create_session(ctx, client, "T6")
    try:
        prompt = (
            "Skip lengthy reasoning and immediately start writing your answer. "
            "Write a detailed ~800-word technical explanation of how modern databases "
            "implement write-ahead logging. "
            f"Start your reply with exactly {b1} on its own line, followed by the explanation."
        )
        policy = CancelPolicy(threshold_chars=60, threshold_sec=35.0, response_timeout=20.0)
        try:
            turn = run_prompt_turn(
                rec, ctx, client, sid, prompt, [b1, e1, t1], "turn6a_cancel", cancel_policy=policy
            )
        except AcpTimeoutError as exc:
            rec.error = f"{type(exc).__name__}: {exc}"
            rec.stop_reason = "timeout"
            rec.check(
                "t6.cancel_returned_within_20s",
                False,
                f"session/prompt did not return after session/cancel: {exc}",
            )
            return
        outcome = turn.outcome
        rec.stop_reason = outcome.stop_reason
        rec.check(
            "t6.cancel_sent",
            outcome.cancel_sent,
            f"cancelSent={outcome.cancel_sent} trigger={outcome.cancel_trigger} "
            f"emittedChars={outcome.emitted_chars} cancelPhase={outcome.cancel_phase} "
            f"cancelAnswerChars={outcome.cancel_answer_chars}",
        )
        cancel_after_answer = (
            outcome.cancel_phase == "mid_answer"
            and outcome.cancel_answer_chars is not None
            and outcome.cancel_answer_chars > 0
        )
        cancel_detail = (
            f"cancelPhase={outcome.cancel_phase} "
            f"answerCharsBeforeCancel={outcome.cancel_answer_chars} "
            f"trigger={outcome.cancel_trigger}"
        )
        if ctx.strict_cancel_mid_answer:
            rec.check("t6.cancel_sent_after_answer", cancel_after_answer, cancel_detail)
        else:
            rec.soft("t6.cancel_sent_after_answer", cancel_detail)
        rec.check(
            "t6.cancel_phase_recorded",
            outcome.cancel_phase in ("mid_answer", "thinking_or_pre_answer"),
            f"cancelPhase={outcome.cancel_phase}",
        )
        rec.check(
            "t6.cancel_stop_reason",
            outcome.stop_reason == "cancelled",
            f"expected=cancelled actual={outcome.stop_reason}",
        )
        if outcome.cancel_to_response_ms is not None:
            rec.check(
                "t6.cancel_returned_within_20s",
                outcome.cancel_to_response_ms <= 20000,
                f"expected<=20000ms actual={outcome.cancel_to_response_ms}ms",
            )
        else:
            rec.check(
                "t6.cancel_returned_within_20s",
                False,
                "cancel was not sent or no response followed",
            )
        meta = turn.turn_log
        if meta.present:
            rec.check(
                "t6.cancel_turnlog_stop_reason",
                meta.stop_reason == "cancelled",
                f"expected=cancelled actual={meta.stop_reason}",
            )
        else:
            rec.soft("t6.cancel_turnlog_stop_reason", "TurnLog missing for cancelled turn")
        verify_common_turnlog(rec, turn, [b1, e1, t1], "t6a")
        cancel_trace = verify_turn_trace_for(rec, turn, "t6a", expect_answer=False)
        rec.check(
            "t6a.trace_stop_reason_cancelled",
            cancel_trace.stop_reason == "cancelled",
            f"traceStopReason={cancel_trace.stop_reason}",
        )
    finally:
        close_session(ctx, client, sid)

    if not rec.turns or not rec.turns[0].outcome.cancel_sent:
        rec.check("t6.recovery", False, "skipped recovery because cancel was not sent/returned")
        return

    sid2 = create_session(ctx, client, "T6-recovery")
    try:
        prompt2 = f"Reply ONLY with: {b2} RECOVERED {e2}"
        turn2 = run_prompt_turn(
            rec, ctx, client, sid2, prompt2, [b2, e2, t2], "turn6b_recovery"
        )
        out2 = turn2.outcome
        rec.recovery_stop_reason = out2.stop_reason
        rec.check(
            "t6.recovery_stop_reason_end_turn",
            out2.stop_reason == "end_turn",
            f"expected=end_turn actual={out2.stop_reason}",
        )
        rec.check("t6.recovery_contains_begin", b2 in out2.answer, f"answerLen={len(out2.answer)}")
        rec.check(
            "t6.recovery_contains_recovered",
            "RECOVERED" in out2.answer,
            f"answerLen={len(out2.answer)}",
        )
        rec.check("t6.recovery_contains_end", e2 in out2.answer, f"answerLen={len(out2.answer)}")
        verify_common_turnlog(rec, turn2, [b2, e2, t2], "t6b")
        verify_turn_trace_for(rec, turn2, "t6b")
    finally:
        close_session(ctx, client, sid2)


CASE_FUNCS = {
    "T1": case_t1,
    "T2": case_t2,
    "T3": case_t3,
    "T4": case_t4,
    "T5": case_t5,
    "T6": case_t6,
}


def execute_case(case_id: str, ctx: RunContext, client: AcpClient) -> CaseRecorder:
    rec = CaseRecorder(case_id, CASE_NAMES[case_id], ctx)
    ctx.progress(f"CASE {case_id} {CASE_NAMES[case_id]} START")
    try:
        CASE_FUNCS[case_id](rec, ctx, client)
    except Exception as exc:
        rec.error = f"{type(exc).__name__}: {exc}"
        rec.check("case_completed", False, rec.error)
    rec.finish()
    ctx.progress(
        f"CASE {case_id} {CASE_NAMES[case_id]} {rec.status.upper()} "
        f"durationSec={rec.duration_sec} assertions={len(rec.assertions)}"
    )
    return rec


def initialize(ctx: RunContext, client: AcpClient) -> None:
    client_name = os.environ.get("GEMINI_TASK_ACP_E2E_CLIENT_NAME", "T3 Code")
    client_title = os.environ.get("GEMINI_TASK_ACP_E2E_CLIENT_TITLE", client_name)
    params = {
        "protocolVersion": 1,
        "clientCapabilities": {},
        "clientInfo": {
            "name": client_name,
            "title": client_title,
            "version": "1.0",
        },
    }
    resp = client.request("initialize", params, timeout=min(30.0, max(5.0, ctx.timeout)))
    if "error" in resp:
        raise AcpProtocolError(f"initialize failed: {resp['error']}")
    version = (resp.get("result") or {}).get("protocolVersion")
    ctx.log(f"INITIALIZE protocolVersion={version}")
    if version != 1:
        raise AcpProtocolError(f"unexpected protocolVersion: {version}")


def run_suite(
    ctx: RunContext,
    command: list[str],
    env: dict[str, str],
    case_ids: list[str],
) -> list[CaseRecorder]:
    client = AcpClient(command, env, ctx, ctx.timeout)
    try:
        initialize(ctx, client)
    except Exception:
        client.close()
        raise
    results: list[CaseRecorder] = []
    remaining = list(case_ids)
    while remaining:
        case_id = remaining.pop(0)
        rec = execute_case(case_id, ctx, client)
        results.append(rec)
        unhealthy = bool(rec.error) and any(
            token in rec.error for token in ("Timeout", "ProtocolError", "exited", "EOF")
        )
        if unhealthy and remaining:
            ctx.progress(f"Restarting ACP server after unhealthy case {case_id}")
            client.close()
            client = AcpClient(command, env, ctx, ctx.timeout)
            try:
                initialize(ctx, client)
            except Exception as exc:
                ctx.log(f"Restart initialize failed: {exc}")
                for rest_id in remaining:
                    rest = CaseRecorder(rest_id, CASE_NAMES[rest_id], ctx)
                    rest.error = f"not run: ACP restart failed: {exc}"
                    rest.check("case_completed", False, rest.error)
                    rest.finish()
                    results.append(rest)
                remaining = []
                break
    client.close()
    return results
