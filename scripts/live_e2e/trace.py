"""TurnTrace and TurnLog snapshotting, loading, and invariant verification."""

from __future__ import annotations

import json
import re
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Optional

from .context import RunContext, TurnLogMeta, parse_turn_log
from .markdown import _first_diff_snippet, detect_trace_base64_leaks

@dataclass
class TraceVerification:
    trace_present: bool = False
    path: str = ""
    turn_id: Optional[str] = None
    stop_reason: Optional[str] = None
    turn_begin_present: bool = False
    turn_end_present: bool = False
    answer_exact_match: Optional[bool] = None
    answer_diff: Optional[str] = None
    thoughts_glued: bool = False
    thought_order_drift: Optional[bool] = None
    reflow_count: Optional[int] = None
    final_source: Optional[str] = None
    ephemeral_search_thought: bool = False
    ephemeral_search_count: int = 0
    thought_chunk_count: int = 0
    status_chunk_count: int = 0
    presenter_drop_count: int = 0
    suppressed_status_drop_count: int = 0
    duplicate_image_drop_count: int = 0
    unexpected_drop_count: int = 0
    tool_call_count: int = 0
    tool_call_chunk_count: int = 0
    db_image_count: int = 0
    emitted_image_count: int = 0
    image_chunk_count: int = 0
    image_leaks: list[str] = field(default_factory=list)
    status_prefix_in_thoughts: bool = False
    engine_event_count: int = 0
    presenter_decision_count: int = 0
    final_client_status: str = ""
    final_remy_status_lines: int = 0
    post_answer_thought: bool = False
    post_answer_thought_count: int = 0
    per_step_thought_message_ids: Optional[bool] = None
    thought_message_ids: list[str] = field(default_factory=list)
    status_message_ids: list[str] = field(default_factory=list)
    final_client_answer: str = ""
    final_db_answer: str = ""
    final_client_thoughts: str = ""
    final_db_thoughts: list[str] = field(default_factory=list)
    thoughts_preview: str = ""
    held_tail_at_end: str = ""
    client_adapter: Optional[str] = None
    t3_dropped_thoughts: list[str] = field(default_factory=list)
    errors: list[str] = field(default_factory=list)

    @property
    def ok(self) -> bool:
        return self.trace_present and not self.errors

    def to_dict(self) -> dict[str, Any]:
        return {
            "traceVerified": self.ok,
            "tracePresent": self.trace_present,
            "traceFile": Path(self.path).name if self.path else "",
            "traceTurnId": self.turn_id,
            "traceStopReason": self.stop_reason,
            "traceAnswerExactMatch": self.answer_exact_match,
            "traceThoughtOrderDrift": self.thought_order_drift,
            "traceThoughtsGlued": self.thoughts_glued,
            "traceReflowCount": self.reflow_count,
            "traceFinalSource": self.final_source,
            "traceEphemeralSearchThought": self.ephemeral_search_thought,
            "traceStatusChunkCount": self.status_chunk_count,
            "tracePresenterDropCount": self.presenter_drop_count,
            "traceSuppressedStatusDropCount": self.suppressed_status_drop_count,
            "traceDuplicateImageDropCount": self.duplicate_image_drop_count,
            "traceUnexpectedDropCount": self.unexpected_drop_count,
            "traceToolCallCount": self.tool_call_count,
            "traceToolCallChunkCount": self.tool_call_chunk_count,
            "traceDbImageCount": self.db_image_count,
            "traceEmittedImageCount": self.emitted_image_count,
            "traceImageChunkCount": self.image_chunk_count,
            "traceImageLeaks": list(self.image_leaks),
            "traceStatusPrefixInThoughts": self.status_prefix_in_thoughts,
            "traceEngineEventCount": self.engine_event_count,
            "tracePresenterDecisionCount": self.presenter_decision_count,
            "traceFinalClientStatus": self.final_client_status,
            "traceFinalRemyStatusLines": self.final_remy_status_lines,
            "tracePostAnswerThought": self.post_answer_thought,
            "tracePostAnswerThoughtCount": self.post_answer_thought_count,
            "tracePerStepThoughtMessageIds": self.per_step_thought_message_ids,
            "traceThoughtMessageIds": list(self.thought_message_ids),
            "traceStatusMessageIds": list(self.status_message_ids),
            "traceT3DroppedThoughts": list(self.t3_dropped_thoughts),
            "traceThoughtsPreview": self.thoughts_preview,
            "traceErrors": list(self.errors),
        }


PER_STEP_THOUGHT_ID_RE = re.compile(r"^thought-t\d+-[A-Za-z0-9]+-\d+$")


def t3_dropped_f21_thoughts(events: list[dict[str, Any]]) -> set[str]:
    """f21 thoughts T3 drops by design: late after answer or cross-source duplicate."""
    dropped: set[str] = set()
    for ev in events:
        if ev.get("type") != "presenter_decision":
            continue
        if ev.get("action") != "drop":
            continue
        if ev.get("stream") != "thought":
            continue
        if ev.get("reason") not in (
            "late_thought_after_answer",
            "duplicate_cross_source",
        ):
            continue
        source = str(ev.get("source") or "f21")
        if source not in ("f21", "-", ""):
            continue
        text = str(ev.get("text") or "").strip()
        if text:
            dropped.add(text)
    return dropped


def verify_turn_trace(
    trace_path: Optional[Path], expect_answer: bool = True
) -> TraceVerification:
    """Verify one TurnTrace JSONL against automated content-consistency gates."""
    result = TraceVerification()
    if trace_path is None:
        result.errors.append("trace file missing: no fresh JSONL trace discovered")
        return result
    path = Path(trace_path)
    result.path = str(path)
    if not path.is_file():
        result.errors.append(f"trace file missing: {path.name}")
        return result
    result.trace_present = True

    events: list[dict[str, Any]] = []
    malformed = 0
    try:
        for raw_line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            raw_line = raw_line.strip()
            if not raw_line:
                continue
            try:
                obj = json.loads(raw_line)
            except Exception:
                malformed += 1
                continue
            if isinstance(obj, dict):
                events.append(obj)
            else:
                malformed += 1
    except OSError as exc:
        result.trace_present = False
        result.errors.append(f"trace read failed: {exc}")
        return result
    if malformed:
        result.errors.append(f"trace integrity: {malformed} malformed JSONL line(s)")
    if not events:
        result.errors.append("trace integrity: JSONL is empty")
        return result

    begin = next((ev for ev in events if ev.get("type") == "turn_begin"), None)
    end = next((ev for ev in reversed(events) if ev.get("type") == "turn_end"), None)
    result.turn_begin_present = begin is not None
    result.turn_end_present = end is not None
    if begin is not None:
        result.turn_id = str(begin.get("turnId") or "") or None
        adapter = str(begin.get("clientAdapter") or "").strip()
        result.client_adapter = adapter or None
    is_t3_adapter = result.client_adapter == "t3"
    dropped_thoughts = t3_dropped_f21_thoughts(events)
    result.t3_dropped_thoughts = sorted(dropped_thoughts)
    if not result.turn_begin_present:
        result.errors.append("trace integrity: missing turn_begin")
    if expect_answer and not result.turn_end_present:
        result.errors.append("trace integrity: missing turn_end for completed turn")
    engine_events = [ev for ev in events if ev.get("type") == "engine_event"]
    presenter_decisions = [
        ev for ev in events if ev.get("type") == "presenter_decision"
    ]
    result.engine_event_count = len(engine_events)
    result.presenter_decision_count = len(presenter_decisions)
    drop_decisions = [
        ev for ev in presenter_decisions if ev.get("action") == "drop"
    ]
    result.presenter_drop_count = len(drop_decisions)
    result.suppressed_status_drop_count = sum(
        1
        for ev in drop_decisions
        if str(ev.get("reason") or "") == "suppressed_f31_status"
    )
    result.duplicate_image_drop_count = sum(
        1
        for ev in drop_decisions
        if str(ev.get("reason") or "") == "duplicate_image_content"
    )
    result.unexpected_drop_count = (
        result.presenter_drop_count
        - result.suppressed_status_drop_count
        - result.duplicate_image_drop_count
    )
    result.image_leaks = detect_trace_base64_leaks(events)
    if result.image_leaks:
        result.errors.append(
            "image_base64_leak: raw image data found in trace: "
            + "; ".join(result.image_leaks[:3])
        )

    unreleased_answer_tail = ""
    for ev in events:
        if ev.get("type") != "diff_decision":
            continue
        if str(ev.get("stream") or "answer") != "answer":
            continue
        held = str(ev.get("heldTail") or "")
        kind = str(ev.get("kind") or "")
        if held:
            unreleased_answer_tail = held
        elif kind in ("flush_tail", "reflow", "resync"):
            unreleased_answer_tail = ""
    result.held_tail_at_end = unreleased_answer_tail

    acp_sends = [ev for ev in events if ev.get("type") == "acp_send"]
    if acp_sends and all(isinstance(ev.get("seq"), int) for ev in acp_sends):
        acp_sends.sort(key=lambda ev: ev["seq"])
    seen_answer_chunk = False
    post_answer_thought_texts: list[str] = []
    thought_message_ids: list[str] = []
    status_message_ids: list[str] = []
    thought_sends: list[tuple[str, str, str]] = []
    status_chunks = 0
    tool_call_chunks = 0
    tool_call_ids: list[str] = []
    image_chunk_count = 0
    emitted_image_keys: list[str] = []
    has_thought_source_meta = False
    status_prefix_thoughts: list[str] = []
    tool_send_errors: list[str] = []
    image_send_errors: list[str] = []
    valid_tool_kinds = {
        "search",
        "fetch",
        "read",
        "edit",
        "delete",
        "move",
        "execute",
        "other",
    }
    valid_tool_statuses = {
        "pending",
        "in_progress",
        "completed",
        "cancelled",
        "failed",
    }
    valid_render_modes = {
        "markdown_url",
        "markdown_file",
        "acp_image_block",
        "layout_separator",
    }
    for send in acp_sends:
        kind = str(send.get("kind") or "")
        source = send.get("source")
        if kind in ("tool_call", "tool_call_update"):
            tool_call_chunks += 1
            tool_call_id = send.get("toolCallId")
            if not isinstance(tool_call_id, str) or not tool_call_id.strip():
                tool_send_errors.append(
                    f"{kind} seq={send.get('seq')} missing toolCallId"
                )
            else:
                if tool_call_id not in tool_call_ids:
                    tool_call_ids.append(tool_call_id)
            if send.get("source") != "f31_tool":
                tool_send_errors.append(
                    f"{kind} seq={send.get('seq')} source={send.get('source')!r} "
                    "(expected 'f31_tool')"
                )
            if send.get("toolKind") not in valid_tool_kinds:
                tool_send_errors.append(
                    f"{kind} seq={send.get('seq')} invalid toolKind="
                    f"{send.get('toolKind')!r}"
                )
            if send.get("status") not in valid_tool_statuses:
                tool_send_errors.append(
                    f"{kind} seq={send.get('seq')} invalid status={send.get('status')!r}"
                )
            if send.get("toolCallChunkCount") != tool_call_chunks:
                tool_send_errors.append(
                    f"{kind} seq={send.get('seq')} toolCallChunkCount="
                    f"{send.get('toolCallChunkCount')!r} (expected {tool_call_chunks})"
                )
            if send.get("text"):
                tool_send_errors.append(
                    f"{kind} seq={send.get('seq')} must not carry text"
                )
            continue
        if kind == "agent_message_chunk" and source == "image":
            seen_answer_chunk = True
            image_chunk_count += 1
            image_key = send.get("imageKey")
            render_mode = str(send.get("renderMode") or "")
            if isinstance(image_key, str) and image_key.strip():
                if image_key not in emitted_image_keys:
                    emitted_image_keys.append(image_key)
            elif render_mode != "layout_separator":
                image_send_errors.append(
                    f"image send seq={send.get('seq')} missing imageKey"
                )
            mime_raw = send.get("mimeType")
            mime_text = None if mime_raw is None else str(mime_raw)
            byte_size = send.get("byteSize")
            if render_mode == "markdown_url":
                if mime_text not in (None, "", "-") and not mime_text.startswith(
                    "image/"
                ):
                    image_send_errors.append(
                        f"image send seq={send.get('seq')} invalid mimeType="
                        f"{mime_raw!r}"
                    )
                if not isinstance(byte_size, int) or byte_size < 0:
                    image_send_errors.append(
                        f"image send seq={send.get('seq')} invalid byteSize="
                        f"{byte_size!r}"
                    )
            elif render_mode == "layout_separator":
                if not isinstance(byte_size, int) or byte_size < 0:
                    image_send_errors.append(
                        f"image send seq={send.get('seq')} invalid byteSize="
                        f"{byte_size!r}"
                    )
            else:
                if not isinstance(mime_text, str) or not mime_text.startswith("image/"):
                    image_send_errors.append(
                        f"image send seq={send.get('seq')} invalid mimeType="
                        f"{mime_raw!r}"
                    )
                if not isinstance(byte_size, int) or byte_size <= 0:
                    image_send_errors.append(
                        f"image send seq={send.get('seq')} invalid byteSize="
                        f"{byte_size!r}"
                    )
            if send.get("renderMode") not in valid_render_modes:
                image_send_errors.append(
                    f"image send seq={send.get('seq')} invalid renderMode="
                    f"{send.get('renderMode')!r}"
                )
            if send.get("imageChunkCount") != image_chunk_count:
                image_send_errors.append(
                    f"image send seq={send.get('seq')} imageChunkCount="
                    f"{send.get('imageChunkCount')!r} (expected {image_chunk_count})"
                )
            if send.get("text"):
                image_send_errors.append(
                    f"image send seq={send.get('seq')} must not carry text"
                )
            continue
        if kind == "agent_message_chunk":
            seen_answer_chunk = True
            continue
        if kind != "agent_thought_chunk":
            continue
        text = str(send.get("text") or "")
        if text.lstrip().startswith("Status:"):
            status_prefix_thoughts.append(text)
        if isinstance(source, str) and source:
            has_thought_source_meta = True
        if source == "f31":
            status_chunks += 1
            message_id = send.get("messageId")
            if isinstance(message_id, str) and message_id.strip():
                status_message_ids.append(message_id.strip())
                thought_sends.append(("f31", message_id.strip(), text))
            continue
        message_id = send.get("messageId")
        if isinstance(message_id, str) and message_id.strip():
            thought_message_ids.append(message_id.strip())
            thought_sends.append(("f21", message_id.strip(), text))
        if seen_answer_chunk:
            post_answer_thought_texts.append(text)
    result.status_chunk_count = status_chunks
    result.tool_call_chunk_count = tool_call_chunks
    result.tool_call_count = len(tool_call_ids) or tool_call_chunks
    result.image_chunk_count = image_chunk_count
    result.emitted_image_count = len(emitted_image_keys) or image_chunk_count
    result.status_prefix_in_thoughts = bool(status_prefix_thoughts)
    if status_prefix_thoughts:
        preview = status_prefix_thoughts[0].replace("\n", "↵")[:120]
        result.errors.append(
            "no_status_prefix_in_thoughts: agent_thought_chunk must be f21-only, "
            f"found Status: prefix ({len(status_prefix_thoughts)} chunk(s)): {preview!r}"
        )
    if tool_send_errors:
        result.errors.append("tool_call_schema: " + "; ".join(tool_send_errors[:4]))
    if image_send_errors:
        result.errors.append("image_send_schema: " + "; ".join(image_send_errors[:4]))
    result.post_answer_thought_count = len(post_answer_thought_texts)
    result.post_answer_thought = bool(post_answer_thought_texts)
    if post_answer_thought_texts and is_t3_adapter:
        offending = post_answer_thought_texts[0]
        preview = offending.replace("\r", "").replace("\n", "↵")[:160]
        suffix = "" if len(offending) <= 160 else f"... ({len(offending)} chars total)"
        result.errors.append(
            "no_post_answer_thought (post_answer_thought): agent_thought_chunk "
            "emitted after agent_message_chunk "
            f"(count={len(post_answer_thought_texts)}): {preview!r}{suffix}"
        )
    result.thought_message_ids = thought_message_ids
    result.status_message_ids = status_message_ids
    if is_t3_adapter and thought_sends:
        per_step_errors: list[str] = []
        for source, message_id, text in thought_sends:
            if not PER_STEP_THOUGHT_ID_RE.match(message_id):
                per_step_errors.append(
                    f"{source} chunk messageId={message_id!r} does not match "
                    "per-step thought-t<turn>-<id>-<n>"
                )
            if "\n\n" in text:
                per_step_errors.append(
                    f"{source} chunk messageId={message_id!r} contains a blank-line "
                    "separator; multi-step text must use distinct messageIds"
                )
        f21_ids = [mid for source, mid, _ in thought_sends if source == "f21"]
        contiguous_f21: list[str] = []
        for mid in f21_ids:
            if not contiguous_f21 or contiguous_f21[-1] != mid:
                contiguous_f21.append(mid)
        if len(contiguous_f21) != len(set(contiguous_f21)):
            per_step_errors.append(
                "f21 reuses a step messageId after a different step intervened: "
                f"{f21_ids}"
            )
        if len(status_message_ids) != len(set(status_message_ids)):
            per_step_errors.append(
                "f31 status chunks must each use a distinct per-step messageId: "
                f"{status_message_ids}"
            )
        first_seen: list[str] = []
        for _, mid, _ in thought_sends:
            if mid not in first_seen:
                first_seen.append(mid)
        step_numbers: list[int] = []
        for mid in first_seen:
            match = PER_STEP_THOUGHT_ID_RE.match(mid)
            if match:
                step_numbers.append(int(mid.rsplit("-", 1)[-1]))
        if step_numbers and step_numbers != list(range(1, len(step_numbers) + 1)):
            per_step_errors.append(
                f"per-step messageIds must start at 1 and increment by 1: {first_seen}"
            )
        result.per_step_thought_message_ids = not per_step_errors
        if per_step_errors:
            result.errors.append(
                "per_step_thought_message_ids: " + "; ".join(per_step_errors[:4])
            )

    if end is None:
        return result

    result.stop_reason = str(end.get("stopReason") or "") or None
    non_cancelled = result.stop_reason != "cancelled"
    explicit_status = end.get("statusChunkCount")
    if (
        result.status_chunk_count == 0
        and isinstance(explicit_status, int)
        and not isinstance(explicit_status, bool)
    ):
        result.status_chunk_count = explicit_status
    explicit_drops = end.get("presenterDropCount")
    if (
        result.presenter_drop_count == 0
        and isinstance(explicit_drops, int)
        and not isinstance(explicit_drops, bool)
    ):
        result.presenter_drop_count = explicit_drops
    explicit_tool_count = end.get("toolCallCount")
    if isinstance(explicit_tool_count, int) and not isinstance(
        explicit_tool_count, bool
    ):
        result.tool_call_count = max(result.tool_call_count, explicit_tool_count)
    explicit_tool_chunks = end.get("toolCallChunkCount")
    if isinstance(explicit_tool_chunks, int) and not isinstance(
        explicit_tool_chunks, bool
    ):
        result.tool_call_chunk_count = max(
            result.tool_call_chunk_count, explicit_tool_chunks
        )
    explicit_db_images = end.get("dbImageCount")
    if isinstance(explicit_db_images, int) and not isinstance(
        explicit_db_images, bool
    ):
        result.db_image_count = explicit_db_images
    else:
        for ev in reversed(events):
            if ev.get("type") != "observation_change":
                continue
            obs_images = ev.get("generatedImageCount")
            if isinstance(obs_images, int) and not isinstance(obs_images, bool):
                result.db_image_count = obs_images
                break
    explicit_emitted_images = end.get("emittedImageCount")
    if isinstance(explicit_emitted_images, int) and not isinstance(
        explicit_emitted_images, bool
    ):
        result.emitted_image_count = max(
            result.emitted_image_count, explicit_emitted_images
        )
    explicit_image_chunks = end.get("imageChunkCount")
    if isinstance(explicit_image_chunks, int) and not isinstance(
        explicit_image_chunks, bool
    ):
        result.image_chunk_count = max(
            result.image_chunk_count, explicit_image_chunks
        )
    explained_image_drops = min(
        result.duplicate_image_drop_count,
        max(0, result.db_image_count - result.emitted_image_count),
    )
    unexplained_image_gap = max(
        0,
        result.db_image_count - result.emitted_image_count - explained_image_drops,
    )
    if result.db_image_count > 0 and result.emitted_image_count == 0:
        if not (
            result.duplicate_image_drop_count > 0 and unexplained_image_gap == 0
        ):
            result.errors.append(
                "image_not_emitted: dbImageCount="
                f"{result.db_image_count} but emittedImageCount=0"
            )
    elif unexplained_image_gap > 0:
        result.errors.append(
            "image_count_mismatch: dbImageCount="
            f"{result.db_image_count} emittedImageCount={result.emitted_image_count}"
        )
    if result.tool_call_count > 0 and result.tool_call_chunk_count == 0:
        result.errors.append(
            "tool_call_not_emitted: toolCallCount="
            f"{result.tool_call_count} but no tool_call/tool_call_update send"
        )
    result.final_client_status = str(end.get("finalClientStatus") or "")
    if non_cancelled:
        end_status_chunks = end.get("statusChunkCount")
        if isinstance(end_status_chunks, int) and not isinstance(end_status_chunks, bool):
            if end_status_chunks != result.status_chunk_count:
                result.status_chunk_count = end_status_chunks
        if result.status_chunk_count != 0:
            result.errors.append(
                f"f31_status_suppressed: statusChunkCount={result.status_chunk_count} "
                "(expected 0 on f21-only thought pipeline)"
            )
        if result.final_client_status.strip():
            preview = result.final_client_status.replace("\n", "↵")[:80]
            result.errors.append(
                "f31_status_suppressed: finalClientStatus must be empty "
                f"(got {preview!r})"
            )
    remy_raw = end.get("finalRemyStatusLines")
    if isinstance(remy_raw, list):
        result.final_remy_status_lines = len(
            [line for line in remy_raw if str(line).strip()]
        )
    else:
        last_obs = next(
            (ev for ev in reversed(events) if ev.get("type") == "observation_change"),
            None,
        )
        if last_obs is not None:
            obs_remy = last_obs.get("remyStatusLines")
            if isinstance(obs_remy, list):
                result.final_remy_status_lines = len(
                    [line for line in obs_remy if str(line).strip()]
                )
            else:
                obs_remy_count = last_obs.get("remyStatusCount")
                if isinstance(obs_remy_count, int) and not isinstance(
                    obs_remy_count, bool
                ):
                    result.final_remy_status_lines = obs_remy_count
    explicit_reflow = end.get("reflowCount")
    computed_reflows = sum(1 for send in acp_sends if bool(send.get("reflowed")))
    if computed_reflows == 0:
        computed_reflows = sum(
            1
            for ev in events
            if ev.get("type") == "diff_decision" and ev.get("kind") == "reflow"
        )
    if isinstance(explicit_reflow, int) and not isinstance(explicit_reflow, bool):
        result.reflow_count = explicit_reflow
    else:
        result.reflow_count = computed_reflows
    if non_cancelled:
        if not isinstance(explicit_reflow, int) or isinstance(explicit_reflow, bool):
            result.errors.append(
                "zero_answer_reflow: turn_end missing integer reflowCount"
            )
        elif result.reflow_count != 0:
            result.errors.append(
                f"zero_answer_reflow: reflowCount={result.reflow_count} "
                "(expected 0 on non-cancelled turn)"
            )
        elif computed_reflows > 0:
            result.errors.append(
                f"zero_answer_reflow: observed {computed_reflows} reflow event(s) "
                "despite turn_end reflowCount=0"
            )
    final_source: Optional[str] = None
    for key in ("finalSource", "source"):
        raw_source = end.get(key)
        if isinstance(raw_source, str) and raw_source.strip():
            final_source = raw_source.strip()
            break
    if final_source is None:
        for ev in reversed(events):
            if ev.get("type") == "observation_change":
                raw_source = ev.get("source")
                if isinstance(raw_source, str) and raw_source.strip():
                    final_source = raw_source.strip()
                    break
    result.final_source = final_source
    if non_cancelled:
        if final_source != "db":
            result.errors.append(
                f"pure_db_source: final turn source is {final_source!r} (expected 'db')"
            )
    elif final_source is not None and final_source != "db":
        result.errors.append(
            f"pure_db_source: final turn source is {final_source!r} (expected 'db')"
        )
    final_db_answer = str(end.get("finalDbAnswer") or "")
    final_client_answer = (
        str(end.get("finalClientAnswer") or "")
        if "finalClientAnswer" in end
        else ""
    )
    result.final_db_answer = final_db_answer
    result.final_client_answer = final_client_answer

    db_thoughts_raw = end.get("finalDbThoughts")
    final_db_thoughts = (
        [str(item) for item in db_thoughts_raw]
        if isinstance(db_thoughts_raw, list)
        else []
    )
    result.final_db_thoughts = final_db_thoughts
    client_thoughts_raw = end.get("finalClientThoughts")
    if isinstance(client_thoughts_raw, list):
        final_client_thoughts = "\n\n".join(str(item) for item in client_thoughts_raw)
    else:
        final_client_thoughts = str(client_thoughts_raw or "")
    result.final_client_thoughts = final_client_thoughts
    result.thoughts_preview = final_client_thoughts.replace("\n", "↵")[:200]
    if has_thought_source_meta:
        thought_chunk_count = sum(
            1
            for send in acp_sends
            if send.get("kind") == "agent_thought_chunk"
            and str(send.get("source") or "") != "f31"
        )
    else:
        thought_chunk_count = int(end.get("thoughtChunkCount") or 0)
    result.thought_chunk_count = thought_chunk_count

    explicit_drift = end.get("thoughtOrderDrift")
    explicit_drift_bool = explicit_drift if isinstance(explicit_drift, bool) else None

    db_thoughts = [t.strip() for t in final_db_thoughts if t.strip()]
    db_thoughts_text = "\n".join(db_thoughts)
    ephemeral_re = re.compile(
        r"\*{0,2}\s*searching the web\s*\.{0,3}\s*\*{0,2}", re.IGNORECASE
    )
    exact_banner_re = re.compile(
        r"\*\*\s*searching the web\s*\*\*", re.IGNORECASE
    )
    bold_search_re = re.compile(r"\*\*\s*searching\s*\*\*", re.IGNORECASE)
    client_banner_hits = len(ephemeral_re.findall(final_client_thoughts))
    db_banner_hits = len(ephemeral_re.findall(db_thoughts_text))
    client_exact_hits = len(exact_banner_re.findall(final_client_thoughts))
    db_exact_hits = len(exact_banner_re.findall(db_thoughts_text))
    client_bold_hits = len(bold_search_re.findall(final_client_thoughts))
    db_bold_hits = len(bold_search_re.findall(db_thoughts_text))
    result.ephemeral_search_count = max(client_banner_hits, client_bold_hits)
    if (
        client_banner_hits > db_banner_hits
        or client_exact_hits > db_exact_hits
        or client_bold_hits > db_bold_hits
    ):
        result.ephemeral_search_thought = True
        result.errors.append(
            "no_ephemeral_search_thought: finalClientThoughts contains ephemeral "
            f"live banner artifact(s) (client hits={client_banner_hits}, "
            f"db hits={db_banner_hits})"
        )
    unique_db_thoughts = list(dict.fromkeys(db_thoughts))
    client_lines = [
        line.strip() for line in final_client_thoughts.splitlines() if line.strip()
    ]
    glued_pairs: list[tuple[str, str]] = []
    for a in unique_db_thoughts:
        for b in unique_db_thoughts:
            if a == b:
                continue
            if a + b in final_client_thoughts:
                glued_pairs.append((a, b))
    missing_newline = (
        len(db_thoughts) >= 2
        and thought_chunk_count >= 2
        and "\n" not in final_client_thoughts
    )
    glued = bool(glued_pairs) or missing_newline
    result.thoughts_glued = glued

    if len(db_thoughts) >= 2 and thought_chunk_count >= 2:
        if "\n" not in final_client_thoughts:
            result.errors.append(
                "thoughts glued without newline: finalClientThoughts has no newline "
                f"separator (dbThoughts={len(db_thoughts)} "
                f"thoughtChunks={thought_chunk_count})"
            )
        if glued_pairs:
            pairs_text = "; ".join(f"{a!r} + {b!r}" for a, b in glued_pairs[:3])
            result.errors.append(
                "thoughts glued without newline: directly concatenated pair(s): "
                + pairs_text
            )
        missing_lines = [
            line
            for line in unique_db_thoughts
            if line not in final_client_thoughts and line not in dropped_thoughts
        ]
        if missing_lines:
            result.errors.append(
                "thoughts dropped: unique DB thought line(s) missing from "
                "finalClientThoughts: "
                + "; ".join(repr(line[:60]) for line in missing_lines[:3])
            )

    clean_complete = (
        len(db_thoughts) >= 2
        and not glued
        and len(client_lines) == len(db_thoughts)
        and sorted(client_lines) == sorted(db_thoughts)
    )
    auto_drift = clean_complete and client_lines != db_thoughts
    result.thought_order_drift = bool(explicit_drift_bool) or auto_drift
    if non_cancelled and result.thought_order_drift is True:
        result.errors.append(
            "no_thought_order_drift: thoughtOrderDrift is true "
            "(expected false on non-cancelled turn)"
        )

    if expect_answer:
        exact = final_client_answer == final_db_answer
        result.answer_exact_match = exact
        flag = end.get("answerExactMatch")
        if not exact:
            result.answer_diff = _first_diff_snippet(
                final_db_answer, final_client_answer
            )
            result.errors.append(
                f"answer mismatch: dbChars={len(final_db_answer)} "
                f"clientChars={len(final_client_answer)} {result.answer_diff}"
            )
        elif isinstance(flag, bool) and flag is False:
            result.errors.append(
                "answer mismatch: answerExactMatch=false despite identical strings"
            )
        if final_db_answer and exact and unreleased_answer_tail:
            result.errors.append(
                "unreleased holdback tail at turn end: "
                f"heldChars={len(unreleased_answer_tail)} "
                f"heldTail={unreleased_answer_tail.replace(chr(10), '↵')!r}"
            )
    else:
        result.answer_exact_match = None

    return result


def snapshot_turnlogs(ctx: RunContext) -> dict[str, tuple[int, int]]:
    snap: dict[str, tuple[int, int]] = {}
    for base in (ctx.turn_log_dir, ctx.turn_log_dir / "turns"):
        if not base.is_dir():
            continue
        for p in base.iterdir():
            if p.is_file() and (p.suffix == ".log" or p.name == "last-turn.log"):
                try:
                    st = p.stat()
                    snap[str(p)] = (st.st_mtime_ns, st.st_size)
                except OSError:
                    pass
    return snap


def snapshot_traces(ctx: RunContext) -> dict[str, tuple[int, int]]:
    snap: dict[str, tuple[int, int]] = {}
    candidates: list[Path] = []
    if ctx.trace_dir.is_dir():
        candidates.extend(ctx.trace_dir.glob("*.jsonl"))
    candidates.append(ctx.turn_log_dir / "last-trace.jsonl")
    for path in candidates:
        try:
            st = path.stat()
        except OSError:
            continue
        snap[str(path)] = (st.st_mtime_ns, st.st_size)
    return snap


def read_latest_trace(
    ctx: RunContext,
    before: Optional[dict[str, tuple[int, int]]] = None,
    timeout: float = 1.5,
) -> Optional[Path]:
    deadline = time.monotonic() + timeout
    before = before or {}

    def is_fresh(path: Path) -> bool:
        try:
            st = path.stat()
        except OSError:
            return False
        if st.st_size <= 0:
            return False
        key = str(path)
        return key not in before or (st.st_mtime_ns, st.st_size) != before[key]

    def has_turn_end(path: Path) -> bool:
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            return False
        return '"type":"turn_end"' in text or '"type": "turn_end"' in text

    while True:
        archives: list[Path] = []
        if ctx.trace_dir.is_dir():
            archives = [
                p
                for p in ctx.trace_dir.glob("*.jsonl")
                if p.name != "last-trace.jsonl" and p.is_file()
            ]
        fresh_archives = [p for p in archives if is_fresh(p)]
        fallbacks = (
            ctx.turn_log_dir / "last-trace.jsonl",
            ctx.trace_dir / "last-trace.jsonl",
        )
        fresh_fallbacks = [p for p in fallbacks if p.is_file() and is_fresh(p)]
        chosen: Optional[Path] = None
        if fresh_archives:
            chosen = max(
                fresh_archives, key=lambda p: (p.stat().st_mtime_ns, p.name)
            )
        elif fresh_fallbacks:
            chosen = fresh_fallbacks[0]
        if chosen is not None:
            if has_turn_end(chosen) or time.monotonic() >= deadline:
                return chosen
        elif time.monotonic() >= deadline:
            return None
        time.sleep(0.05)


def read_latest_turnlog(
    ctx: RunContext,
    before: Optional[dict[str, tuple[int, int]]] = None,
    timeout: float = 1.5,
) -> TurnLogMeta:
    deadline = time.monotonic() + timeout
    before = before or {}

    def is_fresh(path: Path) -> bool:
        try:
            st = path.stat()
        except OSError:
            return False
        key = str(path)
        return key not in before or (st.st_mtime_ns, st.st_size) != before[key]

    while True:
        turns_dir = ctx.turn_log_dir / "turns"
        turn_files: list[Path] = []
        if turns_dir.is_dir():
            turn_files = [p for p in turns_dir.iterdir() if p.is_file() and p.suffix == ".log"]
        fallback = ctx.turn_log_dir / "last-turn.log"
        fresh_turns = [p for p in turn_files if is_fresh(p)]
        chosen: Optional[Path] = None
        if fresh_turns:
            chosen = max(fresh_turns, key=lambda p: (p.stat().st_mtime_ns, p.name))
        elif fallback.is_file() and is_fresh(fallback):
            chosen = fallback
        if chosen is not None:
            try:
                text = chosen.read_text(encoding="utf-8", errors="replace")
            except OSError:
                text = ""
            meta = parse_turn_log(text, chosen, ctx.run_dir)
            if meta.stop_reason or time.monotonic() >= deadline:
                if (
                    not meta.stop_reason
                    and fallback.is_file()
                    and fallback != chosen
                    and is_fresh(fallback)
                ):
                    try:
                        fallback_text = fallback.read_text(encoding="utf-8", errors="replace")
                    except OSError:
                        fallback_text = ""
                    fallback_meta = parse_turn_log(fallback_text, fallback, ctx.run_dir)
                    if fallback_meta.stop_reason:
                        return fallback_meta
                return meta
        elif time.monotonic() >= deadline:
            return TurnLogMeta(present=False)
        time.sleep(0.05)
