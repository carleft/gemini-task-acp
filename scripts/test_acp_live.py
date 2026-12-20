#!/usr/bin/env python3
"""Live ACP v1 end-to-end harness for gemini-task-acp.

Stdlib only. Runs six serial golden cases (T1..T6) against a live
`gemini-task-acp` binary, or against the built-in hermetic mock ACP server
when invoked with `--self-test`.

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

import argparse
import datetime as dt
import json
import os
import queue
import re
import secrets
import shutil
import subprocess
import sys
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Optional

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_BINARY = ROOT / ".build" / "gemini-task-acp"
DEFAULT_LOG_ROOT = Path("/tmp/gemini-acp-e2e")
CASE_ORDER = ("T1", "T2", "T3", "T4", "T5", "T6")
CASE_NAMES = {
    "T1": "short_fast_settle",
    "T2": "rich_markdown_streaming",
    "T3": "multi_turn_followup",
    "T4": "thought_stream",
    "T5": "permission_approval",
    "T6": "cancel_and_recover",
}


def now_iso() -> str:
    return dt.datetime.now().astimezone().isoformat(timespec="milliseconds")


def elapsed_ms(start_mono: float) -> int:
    return int(round((time.monotonic() - start_mono) * 1000))


def decode_bytes(value: Any) -> str:
    if value is None:
        return ""
    if isinstance(value, bytes):
        return value.decode("utf-8", errors="replace")
    return str(value)


def atomic_write_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{threading.get_ident()}.tmp")
    tmp.write_text(text, encoding="utf-8")
    os.replace(tmp, path)


class RunContext:
    def __init__(
        self,
        log_root: Path,
        run_id: str,
        binary_label: str,
        model: Optional[str],
        timeout: float,
        keep_sandbox: bool,
        strict_permission: bool,
        strict_cancel_mid_answer: bool,
        cwd_override: Optional[str],
    ) -> None:
        self.run_id = run_id
        self.binary_label = binary_label
        self.model = model
        self.timeout = timeout
        self.keep_sandbox = keep_sandbox
        self.strict_permission = strict_permission
        self.strict_cancel_mid_answer = strict_cancel_mid_answer
        self.started_wall = now_iso()
        self.started_mono = time.monotonic()
        stamp = time.strftime("%Y%m%d-%H%M%S")
        self.run_dir = (log_root / f"{stamp}-{run_id}").resolve()
        self.run_dir.mkdir(parents=True, exist_ok=True)
        self.turn_log_dir = self.run_dir / "turn-logs"
        self.turn_log_dir.mkdir(parents=True, exist_ok=True)
        self.trace_dir = self.run_dir / "traces"
        self.trace_dir.mkdir(parents=True, exist_ok=True)
        self.run_log_path = self.run_dir / "run.log"
        self.rpc_trace_path = self.run_dir / "rpc-trace.jsonl"
        self.stderr_path = self.run_dir / "stderr.log"
        self.summary_path = self.run_dir / "summary.json"
        self.replay_path = self.run_dir / "replay-trace.json"
        self._run_fh = self.run_log_path.open("a", encoding="utf-8", buffering=1)
        self._rpc_fh = self.rpc_trace_path.open("a", encoding="utf-8", buffering=1)
        self._stderr_fh = self.stderr_path.open("a", encoding="utf-8", buffering=1)
        self._lock = threading.Lock()
        self.sandbox_dir = Path(f"/tmp/gemini-acp-e2e-sandbox-{run_id}")
        self.sandbox_dir.mkdir(parents=True, exist_ok=True)
        self.state_dir = self.sandbox_dir / "state"
        self.state_dir.mkdir(parents=True, exist_ok=True)
        self.session_cwd = Path(cwd_override).expanduser().resolve() if cwd_override else self.sandbox_dir
        self._tokens: set[str] = set()

    def new_token(self) -> str:
        while True:
            token = "S" + secrets.token_hex(3)
            if token not in self._tokens:
                self._tokens.add(token)
                return token

    def _line(self, message: str) -> str:
        return f"[{now_iso()} +{elapsed_ms(self.started_mono)}ms] {message}"

    def log(self, message: str) -> None:
        line = self._line(message)
        with self._lock:
            self._run_fh.write(line + "\n")
            self._run_fh.flush()

    def progress(self, message: str) -> None:
        line = self._line(message)
        with self._lock:
            self._run_fh.write(line + "\n")
            self._run_fh.flush()
        print(f"[{self.run_id}] {message}", file=sys.stderr, flush=True)

    def rpc_trace(self, direction: str, msg: dict[str, Any]) -> None:
        record = {
            "ts": now_iso(),
            "elapsedMs": elapsed_ms(self.started_mono),
            "dir": direction,
            "msg": msg,
        }
        line = json.dumps(record, ensure_ascii=False, separators=(",", ":"))
        with self._lock:
            self._rpc_fh.write(line + "\n")
            self._rpc_fh.flush()

    def stderr_line(self, line: str) -> None:
        with self._lock:
            self._stderr_fh.write(f"[{now_iso()} +{elapsed_ms(self.started_mono)}ms] {line}\n")
            self._stderr_fh.flush()

    def close(self) -> None:
        with self._lock:
            for fh in (self._run_fh, self._rpc_fh, self._stderr_fh):
                try:
                    fh.close()
                except Exception:
                    pass


@dataclass
class TurnLogMeta:
    present: bool = False
    path: str = ""
    raw: str = ""
    src: Optional[str] = None
    because: Optional[str] = None
    emitted_len: Optional[int] = None
    answer_len: Optional[int] = None
    auth_len: Optional[int] = None
    reflows: Optional[int] = None
    status_chunks: Optional[int] = None
    presenter_drops: int = 0
    suppressed_status_drops: int = 0
    duplicate_image_drops: int = 0
    unexpected_drops: int = 0
    tools: Optional[int] = None
    images: Optional[int] = None
    tool_call_chunks: int = 0
    image_chunks: int = 0
    image_leaks: list[str] = field(default_factory=list)
    remy_lines: Optional[int] = None
    client_adapter: Optional[str] = None
    has_layers: bool = False
    thought_len: Optional[int] = None
    stop_reason: Optional[str] = None
    prompt_len: Optional[int] = None
    line_count: int = 0

    def one_line(self) -> str:
        if not self.present:
            return "present=false"
        return (
            f"present=true path={self.path} src={self.src} because={self.because} "
            f"emittedLen={self.emitted_len} answerLen={self.answer_len} authLen={self.auth_len} "
            f"reflows={self.reflows} thoughtLen={self.thought_len} "
            f"statusChunks={self.status_chunks} presenterDrops={self.presenter_drops} "
            f"suppressedStatusDrops={self.suppressed_status_drops} "
            f"duplicateImageDrops={self.duplicate_image_drops} "
            f"unexpectedDrops={self.unexpected_drops} tools={self.tools} images={self.images} "
            f"toolCallChunks={self.tool_call_chunks} imageChunks={self.image_chunks} "
            f"remyLines={self.remy_lines} clientAdapter={self.client_adapter} "
            f"layers={self.has_layers} stopReason={self.stop_reason} promptLen={self.prompt_len}"
        )

    def to_dict(self) -> dict[str, Any]:
        return {
            "present": self.present,
            "path": self.path,
            "src": self.src,
            "because": self.because,
            "emittedLen": self.emitted_len,
            "answerLen": self.answer_len,
            "authLen": self.auth_len,
            "reflows": self.reflows,
            "statusChunks": self.status_chunks,
            "presenterDrops": self.presenter_drops,
            "suppressedStatusDrops": self.suppressed_status_drops,
            "duplicateImageDrops": self.duplicate_image_drops,
            "unexpectedDrops": self.unexpected_drops,
            "tools": self.tools,
            "images": self.images,
            "toolCallChunks": self.tool_call_chunks,
            "imageChunks": self.image_chunks,
            "imageLeaks": list(self.image_leaks),
            "remyLines": self.remy_lines,
            "clientAdapter": self.client_adapter,
            "hasLayers": self.has_layers,
            "thoughtLen": self.thought_len,
            "stopReason": self.stop_reason,
            "promptLen": self.prompt_len,
        }


def _last_match(pattern: str, text: str, cast: Any = str) -> Any:
    matches = re.findall(pattern, text)
    if not matches:
        return None
    try:
        return cast(matches[-1])
    except Exception:
        return None


def parse_turn_log(text: str, path: Path, run_dir: Path) -> TurnLogMeta:
    try:
        rel = str(path.resolve().relative_to(run_dir.resolve()))
    except Exception:
        rel = str(path)
    meta = TurnLogMeta(present=True, path=rel, raw=text)
    lines = [line for line in text.splitlines() if line.strip()]
    meta.line_count = len(lines)

    layered_prefix_re = re.compile(
        r"^\d{4}-\d{2}-\d{2}T\S+\s+\+\d+ms\s+"
        r"\[[A-Za-z_][A-Za-z0-9_-]*\]\s+turnId=\S+\s+obsSeq=\d+\s+"
    )
    meta.has_layers = bool(lines) and all(
        layered_prefix_re.match(line) for line in lines
    )

    meta.because = _last_match(r"because=([A-Za-z0-9_-]+)", text)
    meta.stop_reason = _last_match(r"stopReason=([A-Za-z0-9_-]+)", text)
    meta.prompt_len = _last_match(r"promptLen=(\d+)", text, int)
    meta.answer_len = _last_match(r"answerLen=(\d+)", text, int)
    meta.reflows = _last_match(r"reflows=(\d+)", text, int)
    meta.src = _last_match(r"src=(db|db-pending)\b", text)
    meta.thought_len = _last_match(r"thoughtLen=(\d+)", text, int)
    meta.emitted_len = _last_match(r"emittedLen=(\d+)", text, int)
    meta.auth_len = _last_match(r"authLen=(\d+)", text, int)
    meta.status_chunks = _last_match(r"statusChunks=(\d+)", text, int)
    meta.tools = _last_match(r"\btoolCalls=(\d+)", text, int)
    if meta.tools is None:
        meta.tools = _last_match(r"\btools=(\d+)", text, int)
    meta.images = _last_match(r"\bimages=(\d+)", text, int)
    meta.remy_lines = _last_match(r"\bremyLines=(\d+)", text, int)
    drop_reasons: list[str] = []
    for line in lines:
        if re.search(r"(?:^|\s)presenter_drop(?:\s|$)", line):
            reason_match = re.search(r"\breason=([A-Za-z0-9_-]+)", line)
            drop_reasons.append(reason_match.group(1) if reason_match else "")
    meta.presenter_drops = len(drop_reasons)
    meta.suppressed_status_drops = sum(
        1 for reason in drop_reasons if reason == "suppressed_f31_status"
    )
    meta.duplicate_image_drops = sum(
        1 for reason in drop_reasons if reason == "duplicate_image_content"
    )
    meta.unexpected_drops = (
        meta.presenter_drops
        - meta.suppressed_status_drops
        - meta.duplicate_image_drops
    )
    meta.tool_call_chunks = sum(
        1
        for line in lines
        if re.search(r"\bacp_send\b[^\n]*\bkind=(?:tool_call|tool_call_update)\b", line)
    )
    meta.image_chunks = sum(
        1
        for line in lines
        if re.search(
            r"\bacp_send\b[^\n]*\bkind=agent_message_chunk\b[^\n]*\bsource=image\b",
            line,
        )
    )
    meta.image_leaks = detect_trace_base64_leaks(text)
    meta.client_adapter = _last_match(
        r"\bpresenter_emit\b[^\n]*?\bclient=([A-Za-z0-9_-]+)", text
    )
    return meta


_DATA_IMAGE_RE = re.compile(r"data:image/[A-Za-z0-9.+-]+;base64,", re.IGNORECASE)
_BASE64_RUN_RE = re.compile(r"[A-Za-z0-9+/]{200,}={0,2}")
_BASE64_KEYS = ("data", "imageData", "imageDataBase64", "base64", "image_data")


def detect_trace_base64_leaks(value: Any) -> list[str]:
    """Detect raw image payloads that must never appear in trace/log output."""
    leaks: list[str] = []
    if isinstance(value, str):
        if _DATA_IMAGE_RE.search(value):
            leaks.append("data:image/ 前缀")
        match = _BASE64_RUN_RE.search(value)
        if match:
            leaks.append(f"超长 base64 串（{len(match.group(0))} 字符）")
        return leaks

    def walk(item: Any, path: str = "") -> None:
        if isinstance(item, dict):
            for key, child in item.items():
                child_path = f"{path}.{key}" if path else str(key)
                if isinstance(child, str):
                    if str(key) in _BASE64_KEYS and len(child) >= 32:
                        leaks.append(f"{child_path}（{len(child)} 字符）")
                    if _DATA_IMAGE_RE.search(child):
                        leaks.append(f"{child_path} 含 data:image/")
                    match = _BASE64_RUN_RE.search(child)
                    if match:
                        leaks.append(
                            f"{child_path} 含超长 base64 串（{len(match.group(0))} 字符）"
                        )
                else:
                    walk(child, child_path)
        elif isinstance(item, list):
            for index, child in enumerate(item):
                walk(child, f"{path}[{index}]")

    walk(value)
    return leaks


def find_sentinel_leaks(text: str, sentinels: list[str]) -> list[str]:
    return [s for s in sentinels if s and s in text]


def thought_lines(text: str) -> list[str]:
    return [line.strip() for line in (text or "").splitlines() if line.strip()]


def first_emitted_thought(text: str) -> str:
    lines = thought_lines(text)
    return lines[0] if lines else ""


def last_emitted_thought(text: str) -> str:
    lines = thought_lines(text)
    return lines[-1] if lines else ""


def followup_thoughts_leak_prior_turn(prior_thoughts: str, followup_thoughts: str) -> bool:
    """True when a follow-up starts by replaying the previous turn's last thought."""
    prior_last = last_emitted_thought(prior_thoughts)
    followup_first = first_emitted_thought(followup_thoughts)
    return bool(prior_last and followup_first and followup_first == prior_last)


_TABLE_ROW_RE = re.compile(r"^[ \t]*\|.*\|[ \t]*$")
_PIPELESS_TABLE_ROW_RE = re.compile(r"^[ \t]*\S[^|\n]*\|")
_TABLE_DELIM_RE = re.compile(
    r"^(?=[^\n]*\|)[ \t]*\|?[ \t]*:?-{3,}:?[ \t]*(?:\|[ \t]*:?-{3,}:?[ \t]*)*\|?[ \t]*$"
)
_LIST_ITEM_RE = re.compile(r"^[ \t]*(?:[-*+]|\d+[.)])[ \t]+\S")
_LIST_CONT_RE = re.compile(r"^[ \t]{2,3}\S")
_HEADING_RE = re.compile(r"^[ \t]*#{1,6}[ \t]+\S")
_FENCE_LINE_RE = re.compile(r"^[ \t]*(?:`{3,}|~{3,})")
_HR_RE = re.compile(r"^[ \t]*(?:[-*_][ \t]*){3,}$")
_BLOCKQUOTE_RE = re.compile(r"^[ \t]*>")
_HTML_BLOCK_RE = re.compile(r"^[ \t]*</?[A-Za-z][^>]*>")
_SENTENCE_END_RE = re.compile(r"[.!?。！？][\"'”’」』）)]*[ \t]*$")
_HARD_BREAK_END_RE = re.compile(r"(?:  +|\\)$")


def _is_prose_line(line: str) -> bool:
    if not line.strip():
        return False
    if line.startswith("    ") or line.startswith("\t"):
        return False
    if _TABLE_ROW_RE.match(line) or _PIPELESS_TABLE_ROW_RE.match(line) or _TABLE_DELIM_RE.match(line):
        return False
    if _LIST_CONT_RE.match(line):
        return False
    if (
        _LIST_ITEM_RE.match(line)
        or _HEADING_RE.match(line)
        or _FENCE_LINE_RE.match(line)
        or _HR_RE.match(line)
        or _BLOCKQUOTE_RE.match(line)
        or _HTML_BLOCK_RE.match(line)
    ):
        return False
    return True


def _leading_indent(line: str) -> tuple[int, str]:
    indent = 0
    index = 0
    while index < len(line):
        character = line[index]
        if character == " ":
            indent += 1
        elif character == "\t":
            indent += 4
        else:
            break
        index += 1
    return indent, line[index:]


def _opening_fence(line: str, in_list: bool) -> Optional[tuple[str, int, int, bool]]:
    indent, rest = _leading_indent(line)
    if indent > 3 and not in_list:
        return None
    match = re.match(r"^(`{3,}|~{3,})(.*)$", rest)
    if not match:
        return None
    marker = match.group(1)
    if marker[0] == "`" and "`" in match.group(2):
        return None
    return marker[0], len(marker), indent, in_list


def _closing_fence(
    line: str, fence_char: str, fence_len: int, open_indent: int, opened_in_list: bool
) -> bool:
    indent, rest = _leading_indent(line)
    if opened_in_list:
        if indent > open_indent + 3:
            return False
    elif indent > 3:
        return False
    length = 0
    while length < len(rest) and rest[length] == fence_char:
        length += 1
    if length < fence_len:
        return False
    tail = rest[length:]
    return not tail.strip()


def _is_table_row_line(line: str) -> bool:
    return bool(_TABLE_ROW_RE.match(line) or _PIPELESS_TABLE_ROW_RE.match(line) or _TABLE_DELIM_RE.match(line))


def has_markdown_table(text: str) -> bool:
    if re.search(r"(?m)^\s*\|.*\|\s*$", text or ""):
        return True
    return bool(re.search(r"(?m)^[ \t]*\S[^|\n]*\|[^\n]+\n[ \t]*\|?[ \t]*:?-{3,}", text or ""))


def table_header_delimiter_contiguous(text: str) -> bool:
    if re.search(
        r"(?m)^[ \t]*\|.*\|[ \t]*\n[ \t]*\|?[ \t]*:?-{3,}:?[ \t]*\|",
        text or "",
    ):
        return True
    return bool(
        re.search(
            r"(?m)^[ \t]*\S[^|\n]*\|[^\n]+\n[ \t]*\|?[ \t]*:?-{3,}:?",
            text or "",
        )
    )


def _scan_markdown(text: str) -> tuple[list[tuple[int, str]], list[str], bool]:
    """Split Markdown into outside-fence lines and fenced code block bodies."""
    outside: list[tuple[int, str]] = []
    blocks: list[str] = []
    current: Optional[list[str]] = None
    fence_char = ""
    fence_len = 0
    fence_indent = 0
    fence_in_list = False
    in_dollar_math = False
    in_bracket_math = False
    in_list = False
    for index, line in enumerate((text or "").splitlines()):
        stripped = line.strip()
        if current is not None:
            if _closing_fence(line, fence_char, fence_len, fence_indent, fence_in_list):
                blocks.append("\n".join(current))
                current = None
            else:
                current.append(line)
            continue
        if in_dollar_math:
            if stripped == "$$":
                in_dollar_math = False
            continue
        if in_bracket_math:
            if stripped == "\\]":
                in_bracket_math = False
            continue
        if not stripped:
            in_list = False
            outside.append((index, line))
            continue
        opened = _opening_fence(line, in_list)
        if opened:
            fence_char, fence_len, fence_indent, fence_in_list = opened
            current = []
            in_list = False
            continue
        if stripped == "$$":
            in_dollar_math = True
            in_list = False
            continue
        if stripped == "\\[":
            in_bracket_math = True
            in_list = False
            continue
        indent, rest = _leading_indent(line)
        if indent >= 4 or line.startswith("\t"):
            outside.append((index, line))
            continue
        if _LIST_ITEM_RE.match(line):
            in_list = True
        elif not _LIST_CONT_RE.match(line):
            in_list = False
        outside.append((index, line))
    balanced = current is None
    if current is not None:
        blocks.append("\n".join(current))
    return outside, blocks, balanced


def markdown_format_issues(text: str) -> list[str]:
    """Detect actual Markdown corruption without re-implementing normalization."""
    issues: list[str] = []
    outside, _blocks, balanced = _scan_markdown(text)
    if not balanced:
        issues.append("unclosed fenced code block")

    for pos, (line_no, line) in enumerate(outside):
        if not _is_table_row_line(line):
            continue
        if (
            pos + 2 < len(outside)
            and not outside[pos + 1][1].strip()
            and _TABLE_DELIM_RE.match(outside[pos + 2][1])
        ):
            issues.append(
                f"table header line {line_no + 1} separated from delimiter by blank line"
            )
            continue
        if (
            pos + 2 < len(outside)
            and not outside[pos + 1][1].strip()
            and _is_table_row_line(outside[pos + 2][1])
            and not _TABLE_DELIM_RE.match(outside[pos + 2][1])
            and not (
                pos + 3 < len(outside)
                and _TABLE_DELIM_RE.match(outside[pos + 3][1])
            )
        ):
            issues.append(f"table rows split by blank line after line {line_no + 1}")

    for pos in range(1, len(outside)):
        prev_no, prev_line = outside[pos - 1]
        line_no, line = outside[pos]
        if line_no != prev_no + 1:
            continue
        if _HARD_BREAK_END_RE.search(prev_line):
            continue
        if (
            _is_prose_line(prev_line)
            and _is_prose_line(line)
            and _SENTENCE_END_RE.search(prev_line)
        ):
            issues.append(
                f"prose paragraph collapsed with single newline between lines "
                f"{prev_no + 1} and {line_no + 1}"
            )
    return issues


def markdown_prose_paragraphs(text: str) -> list[str]:
    outside, _blocks, _balanced = _scan_markdown(text)
    paragraphs: list[str] = []
    current: list[str] = []
    previous_line_no: Optional[int] = None
    for line_no, line in outside:
        if previous_line_no is not None and line_no != previous_line_no + 1:
            if current:
                paragraphs.append(" ".join(current))
                current = []
        previous_line_no = line_no
        if _is_prose_line(line):
            current.append(line.strip())
        elif current:
            paragraphs.append(" ".join(current))
            current = []
    if current:
        paragraphs.append(" ".join(current))
    return paragraphs


def markdown_code_blocks(text: str) -> list[str]:
    _outside, blocks, _balanced = _scan_markdown(text)
    return blocks


def code_block_has_adjacent_lines(blocks: list[str], first: str, second: str) -> bool:
    for block in blocks:
        lines = block.splitlines()
        for index in range(len(lines) - 1):
            if lines[index].strip() == first and lines[index + 1].strip() == second:
                return True
    return False


def _first_diff_snippet(left: str, right: str, limit: int = 40) -> str:
    common = min(len(left), len(right))
    index = 0
    while index < common and left[index] == right[index]:
        index += 1
    start = max(0, index - limit // 2)
    left_snip = left[start : start + limit].replace("\n", "↵")
    right_snip = right[start : start + limit].replace("\n", "↵")
    return (
        f"firstDiffAt={index} dbSnippet={left_snip!r} "
        f"clientSnippet={right_snip!r}"
    )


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
        suffix = "" if len(offending) <= 160 else f"…（共 {len(offending)} 字）"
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


@dataclass
class PermissionEvent:
    elapsed_ms: int
    emitted_before: int
    thought_before: int
    tool_kind: str
    title: str
    option_id: str
    response_ms: int
    answered: bool
    allow: bool

    def summary(self) -> dict[str, Any]:
        return {
            "elapsedMs": self.elapsed_ms,
            "emittedCharsBeforePermission": self.emitted_before,
            "thoughtCharsBeforePermission": self.thought_before,
            "toolTitle": self.title,
            "toolKind": self.tool_kind,
            "selectedOptionId": self.option_id,
            "emittedBefore": self.emitted_before,
            "thoughtBefore": self.thought_before,
            "title": self.title,
            "optionId": self.option_id,
            "responseMs": self.response_ms,
            "answered": self.answered,
            "allow": self.allow,
        }


@dataclass
class CancelPolicy:
    threshold_chars: int = 60
    threshold_sec: float = 35.0
    response_timeout: float = 20.0


@dataclass
class PromptOutcome:
    response: dict[str, Any]
    updates: list[dict[str, Any]]
    answer: str
    thought: str
    stop_reason: Optional[str]
    error: Optional[dict[str, Any]]
    chunk_count: int
    thought_chunk_count: int
    emitted_chars: int
    thought_chars: int
    timeline: list[dict[str, Any]]
    permission_events: list[PermissionEvent]
    duration_ms: int
    cancel_sent: bool
    cancel_trigger: Optional[dict[str, Any]]
    cancel_to_response_ms: Optional[int]
    cancel_elapsed_ms: Optional[int]
    cancel_phase: Optional[str]
    cancel_answer_chars: Optional[int]


class TurnTracker:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.start_mono = time.monotonic()
        self.chunk_count = 0
        self.thought_chunk_count = 0
        self.emitted_chars = 0
        self.thought_chars = 0
        self.timeline: list[dict[str, Any]] = []

    def begin(self) -> None:
        with self.lock:
            self.start_mono = time.monotonic()
            self.chunk_count = 0
            self.thought_chunk_count = 0
            self.emitted_chars = 0
            self.thought_chars = 0
            self.timeline = []

    def record_chunk(self, recv_mono: float, kind: str, text_len: int) -> tuple[int, int]:
        with self.lock:
            elapsed = int(round((recv_mono - self.start_mono) * 1000))
            if kind == "agent_message_chunk":
                self.chunk_count += 1
                self.emitted_chars += text_len
                total = self.emitted_chars
            elif kind == "agent_thought_chunk":
                self.thought_chunk_count += 1
                self.thought_chars += text_len
                total = self.thought_chars
            else:
                total = 0
            self.timeline.append(
                {
                    "elapsedMs": elapsed,
                    "totalChars": total,
                    "chunkLen": text_len,
                    "kind": kind,
                }
            )
            return elapsed, total

    def snapshot(self) -> dict[str, Any]:
        with self.lock:
            return {
                "chunk_count": self.chunk_count,
                "thought_chunk_count": self.thought_chunk_count,
                "emitted_chars": self.emitted_chars,
                "thought_chars": self.thought_chars,
                "timeline": [dict(e) for e in self.timeline],
            }

    def current_counts(self) -> tuple[int, int, int]:
        with self.lock:
            elapsed = int(round((time.monotonic() - self.start_mono) * 1000))
            return self.emitted_chars, self.thought_chars, elapsed


class AcpProtocolError(RuntimeError):
    pass


class AcpTimeoutError(AcpProtocolError):
    pass


class AcpClient:
    def __init__(
        self,
        command: list[str],
        env: dict[str, str],
        ctx: RunContext,
        default_timeout: float,
    ) -> None:
        self.command = command
        self.ctx = ctx
        self.default_timeout = default_timeout
        self.proc = subprocess.Popen(
            command,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            text=True,
            encoding="utf-8",
            errors="replace",
            bufsize=1,
        )
        self.inbox: queue.Queue = queue.Queue()
        self.write_lock = threading.Lock()
        self.id_lock = threading.Lock()
        self.next_id = 0
        self.stderr_tail: list[str] = []
        self.stderr_lock = threading.Lock()
        self.tracker = TurnTracker()
        self.permission_events: list[PermissionEvent] = []
        self.ctx.log(f"ACP spawn pid={self.proc.pid} command={command}")
        self._stdout_thread = threading.Thread(target=self._stdout_loop, name="acp-stdout", daemon=True)
        self._stderr_thread = threading.Thread(target=self._stderr_loop, name="acp-stderr", daemon=True)
        self._stdout_thread.start()
        self._stderr_thread.start()

    def _stderr_tail_text(self, limit: int = 25) -> str:
        with self.stderr_lock:
            return "\n".join(self.stderr_tail[-limit:])

    def _stdout_loop(self) -> None:
        assert self.proc.stdout is not None
        for raw_line in self.proc.stdout:
            recv_mono = time.monotonic()
            line = raw_line.rstrip("\n")
            if not line.strip():
                continue
            try:
                msg = json.loads(line)
            except Exception as exc:
                self.ctx.log(f"STDOUT invalid-json len={len(line)} error={exc}")
                continue
            self.ctx.rpc_trace("in", msg)
            method = msg.get("method")
            rid = msg.get("id")
            if method == "session/update":
                params = msg.get("params") or {}
                update = params.get("update") or {}
                kind = update.get("sessionUpdate")
                content = update.get("content") or {}
                text = content.get("text") or ""
                if kind in ("agent_message_chunk", "agent_thought_chunk"):
                    elapsed, total = self.tracker.record_chunk(recv_mono, kind, len(text))
                    self.ctx.log(
                        f"RECV session/update {kind} +{elapsed}ms chunkLen={len(text)} totalLen={total} "
                        f"session={params.get('sessionId')} messageId={update.get('messageId')}"
                    )
                else:
                    self.ctx.log(f"RECV session/update {kind} session={params.get('sessionId')}")
            elif method and rid is not None:
                self.ctx.log(f"RECV request method={method} id={rid} bytes={len(line)}")
            elif method:
                self.ctx.log(f"RECV notification method={method} bytes={len(line)}")
            elif rid is not None:
                self.ctx.log(f"RECV response id={rid} bytes={len(line)}")
            else:
                self.ctx.log(f"RECV message bytes={len(line)}")
            self.inbox.put(("msg", recv_mono, msg))
        self.inbox.put(("eof", time.monotonic(), None))

    def _stderr_loop(self) -> None:
        assert self.proc.stderr is not None
        for raw_line in self.proc.stderr:
            line = raw_line.rstrip("\n")
            self.ctx.stderr_line(line)
            with self.stderr_lock:
                self.stderr_tail.append(line)
                if len(self.stderr_tail) > 100:
                    del self.stderr_tail[: len(self.stderr_tail) - 100]

    def _send(self, message: dict[str, Any]) -> dict[str, Any]:
        payload: dict[str, Any] = {"jsonrpc": "2.0"}
        payload.update(message)
        line = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
        with self.write_lock:
            if self.proc.stdin is None:
                raise AcpProtocolError("stdin closed")
            self.proc.stdin.write(line + "\n")
            self.proc.stdin.flush()
        self.ctx.rpc_trace("out", payload)
        method = payload.get("method")
        rid = payload.get("id")
        if method and rid is not None:
            self.ctx.log(f"SEND request method={method} id={rid} bytes={len(line)}")
        elif method:
            self.ctx.log(f"SEND notification method={method} bytes={len(line)}")
        elif rid is not None:
            self.ctx.log(f"SEND response id={rid} bytes={len(line)}")
        else:
            self.ctx.log(f"SEND message bytes={len(line)}")
        return payload

    def _alloc_id(self) -> int:
        with self.id_lock:
            self.next_id += 1
            return self.next_id

    def _next(self, timeout: float) -> tuple[float, dict[str, Any]]:
        try:
            kind, recv_mono, msg = self.inbox.get(timeout=max(0.01, timeout))
        except queue.Empty:
            raise AcpTimeoutError("timed out waiting for ACP message")
        if kind == "eof":
            raise AcpProtocolError(
                f"ACP process exited (code={self.proc.poll()})\nstderr tail:\n{self._stderr_tail_text()}"
            )
        return recv_mono, msg

    @staticmethod
    def _choose_permission_option(params: dict[str, Any]) -> dict[str, Any]:
        options = params.get("options") or []
        for option in options:
            if option.get("kind") == "allow_once":
                return option
        for option in options:
            kind = str(option.get("kind", "")).lower()
            oid = str(option.get("optionId", "")).lower()
            if "allow" in kind or "allow" in oid:
                return option
        if options:
            return options[0]
        return {"optionId": "allow-once", "kind": "allow_once", "name": "Allow once"}

    def _handle_reverse_request(self, recv_mono: float, msg: dict[str, Any]) -> None:
        del recv_mono
        method = msg.get("method")
        rid = msg.get("id")
        params = msg.get("params") or {}
        if method != "session/request_permission":
            self.ctx.log(f"REVERSE unsupported method={method} id={rid}")
            self._send({"id": rid, "error": {"code": -32601, "message": f"Method not found: {method}"}})
            return
        emitted_before, thought_before, elapsed = self.tracker.current_counts()
        options = params.get("options") or []
        option = self._choose_permission_option(params)
        option_id = str(option.get("optionId") or "allow-once")
        tool_call = params.get("toolCall") or {}
        tool_kind = str(tool_call.get("kind") or "")
        title = str(tool_call.get("title") or "")
        raw_input = tool_call.get("rawInput")
        self.ctx.log(
            f"PERMISSION recv id={rid} elapsedMs={elapsed} "
            f"emittedCharsBeforePermission={emitted_before} "
            f"thoughtCharsBeforePermission={thought_before} "
            f"toolTitle={title!r} toolKind={tool_kind} "
            f"options={json.dumps(options, ensure_ascii=False)} "
            f"rawInput={json.dumps(raw_input, ensure_ascii=False)}"
        )
        t0 = time.monotonic()
        self._send(
            {
                "id": rid,
                "result": {"outcome": {"outcome": "selected", "optionId": option_id}},
            }
        )
        response_ms = elapsed_ms(t0)
        allow = ("allow" in option_id.lower()) or str(option.get("kind", "")).lower().startswith("allow")
        event = PermissionEvent(
            elapsed_ms=elapsed,
            emitted_before=emitted_before,
            thought_before=thought_before,
            tool_kind=tool_kind,
            title=title,
            option_id=option_id,
            response_ms=response_ms,
            answered=True,
            allow=allow,
        )
        self.permission_events.append(event)
        self.ctx.log(
            f"PERMISSION resp id={rid} selectedOptionId={option_id} allow={allow} "
            f"responseMs={response_ms}"
        )

    def _wait_for_response(
        self,
        req_id: int,
        deadline: float,
        cancel_policy: Optional[CancelPolicy] = None,
        cancel_session_id: Optional[str] = None,
    ) -> dict[str, Any]:
        updates: list[dict[str, Any]] = []
        state: dict[str, Any] = {
            "cancel_sent": False,
            "cancel_trigger": None,
            "cancel_sent_mono": None,
            "cancel_elapsed_ms": None,
            "cancel_phase": None,
            "cancel_answer_chars": None,
            "deadline": deadline,
        }

        def maybe_cancel() -> None:
            if cancel_policy is None or state["cancel_sent"]:
                return
            emitted, thought, elapsed = self.tracker.current_counts()
            if (
                emitted >= cancel_policy.threshold_chars
                or elapsed >= int(cancel_policy.threshold_sec * 1000)
            ):
                phase = "mid_answer" if emitted > 0 else "thinking_or_pre_answer"
                state["cancel_sent"] = True
                state["cancel_sent_mono"] = time.monotonic()
                state["cancel_elapsed_ms"] = elapsed
                state["cancel_phase"] = phase
                state["cancel_answer_chars"] = emitted
                state["cancel_trigger"] = {
                    "emittedChars": emitted,
                    "answerChars": emitted,
                    "thoughtChars": thought,
                    "elapsedMs": elapsed,
                    "phase": phase,
                    "sentAfterAnswer": emitted > 0,
                    "reason": "emittedChars"
                    if emitted >= cancel_policy.threshold_chars
                    else "elapsedMs",
                }
                self.ctx.log(
                    f"CANCEL send session={cancel_session_id} elapsedMs={elapsed} "
                    f"emittedChars={emitted} answerChars={emitted} thoughtChars={thought} "
                    f"phase={phase} sentAfterAnswer={emitted > 0} "
                    f"trigger={state['cancel_trigger']['reason']}"
                )
                self._send({"method": "session/cancel", "params": {"sessionId": cancel_session_id}})
                state["deadline"] = min(
                    state["deadline"], time.monotonic() + cancel_policy.response_timeout
                )

        while True:
            now = time.monotonic()
            if now >= state["deadline"]:
                raise AcpTimeoutError(f"timed out waiting for response id={req_id}")
            wait = state["deadline"] - now
            if cancel_policy is not None and not state["cancel_sent"]:
                wait = min(wait, 0.2)
            try:
                recv_mono, msg = self._next(wait)
            except AcpTimeoutError:
                maybe_cancel()
                continue

            if msg.get("method") is None and "id" in msg:
                if msg.get("id") == req_id:
                    cancel_to_response_ms = None
                    if state["cancel_sent"] and state["cancel_sent_mono"] is not None:
                        cancel_to_response_ms = elapsed_ms(state["cancel_sent_mono"])
                        stop_reason = (msg.get("result") or {}).get("stopReason")
                        self.ctx.log(
                            f"CANCEL response session={cancel_session_id} "
                            f"tookMs={cancel_to_response_ms} stopReason={stop_reason}"
                        )
                    return {
                        "response": msg,
                        "updates": updates,
                        "cancel_sent": state["cancel_sent"],
                        "cancel_trigger": state["cancel_trigger"],
                        "cancel_to_response_ms": cancel_to_response_ms,
                        "cancel_elapsed_ms": state["cancel_elapsed_ms"],
                        "cancel_phase": state["cancel_phase"],
                        "cancel_answer_chars": state["cancel_answer_chars"],
                    }
                self.ctx.log(f"RECV unexpected response id={msg.get('id')} while waiting for id={req_id}")
                continue

            if msg.get("method") is not None and msg.get("id") is not None:
                self._handle_reverse_request(recv_mono, msg)
            elif msg.get("method") == "session/update":
                updates.append(msg)
            else:
                self.ctx.log(f"RECV notification method={msg.get('method')} ignored")
            maybe_cancel()

    def request(self, method: str, params: dict[str, Any], timeout: Optional[float] = None) -> dict[str, Any]:
        rid = self._alloc_id()
        self._send({"id": rid, "method": method, "params": params})
        deadline = time.monotonic() + (timeout if timeout is not None else self.default_timeout)
        return self._wait_for_response(rid, deadline)["response"]

    def prompt(
        self,
        session_id: str,
        text: str,
        timeout: float,
        cancel_policy: Optional[CancelPolicy] = None,
    ) -> PromptOutcome:
        self.tracker.begin()
        self.permission_events = []
        rid = self._alloc_id()
        t0 = time.monotonic()
        self.ctx.log(
            f"TURN start session={session_id} requestId={rid} promptChars={len(text)} "
            f"timeoutSec={timeout} cancelPolicy={cancel_policy is not None}"
        )
        self._send(
            {
                "id": rid,
                "method": "session/prompt",
                "params": {"sessionId": session_id, "prompt": [{"type": "text", "text": text}]},
            }
        )
        result = self._wait_for_response(
            rid,
            t0 + timeout,
            cancel_policy=cancel_policy,
            cancel_session_id=session_id,
        )
        response = result["response"]
        updates: list[dict[str, Any]] = []
        answer_parts: list[str] = []
        thought_parts: list[str] = []
        for raw in result["updates"]:
            update = (raw.get("params") or {}).get("update") or {}
            updates.append(update)
            chunk_text = (update.get("content") or {}).get("text") or ""
            if update.get("sessionUpdate") == "agent_message_chunk":
                answer_parts.append(chunk_text)
            elif update.get("sessionUpdate") == "agent_thought_chunk":
                thought_parts.append(chunk_text)
        snap = self.tracker.snapshot()
        stop_reason: Optional[str] = None
        error: Optional[dict[str, Any]] = None
        if "error" in response:
            error = response["error"]
        else:
            stop_reason = (response.get("result") or {}).get("stopReason")
        outcome = PromptOutcome(
            response=response,
            updates=updates,
            answer="".join(answer_parts),
            thought="".join(thought_parts),
            stop_reason=stop_reason,
            error=error,
            chunk_count=snap["chunk_count"],
            thought_chunk_count=snap["thought_chunk_count"],
            emitted_chars=snap["emitted_chars"],
            thought_chars=snap["thought_chars"],
            timeline=snap["timeline"],
            permission_events=list(self.permission_events),
            duration_ms=elapsed_ms(t0),
            cancel_sent=result["cancel_sent"],
            cancel_trigger=result["cancel_trigger"],
            cancel_to_response_ms=result["cancel_to_response_ms"],
            cancel_elapsed_ms=result["cancel_elapsed_ms"],
            cancel_phase=result["cancel_phase"],
            cancel_answer_chars=result["cancel_answer_chars"],
        )
        self.ctx.log(
            f"TURN done session={session_id} requestId={rid} stopReason={outcome.stop_reason} "
            f"error={outcome.error} chunks={outcome.chunk_count} "
            f"thoughtChunks={outcome.thought_chunk_count} emittedChars={outcome.emitted_chars} "
            f"thoughtChars={outcome.thought_chars} permissions={len(outcome.permission_events)} "
            f"cancelPhase={outcome.cancel_phase} "
            f"cancelAnswerChars={outcome.cancel_answer_chars} durationMs={outcome.duration_ms}"
        )
        return outcome

    def close(self) -> None:
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except Exception:
            pass
        try:
            self.proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                try:
                    self.proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    pass
        self.ctx.log(f"ACP closed pid={self.proc.pid} returncode={self.proc.returncode}")


@dataclass
class TurnRecord:
    label: str
    session_id: str
    outcome: PromptOutcome
    turn_log: TurnLogMeta
    trace_path: Optional[Path] = None
    trace: Optional[TraceVerification] = None


class CaseRecorder:
    def __init__(self, case_id: str, name: str, ctx: RunContext) -> None:
        self.case_id = case_id
        self.name = name
        self.ctx = ctx
        self.assertions: list[dict[str, Any]] = []
        self.turns: list[TurnRecord] = []
        self.stop_reason: Optional[str] = None
        self.recovery_stop_reason: Optional[str] = None
        self.error: Optional[str] = None
        self.metadata: dict[str, Any] = {}
        self.duration_sec = 0.0
        self._started = time.monotonic()

    def check(self, name: str, condition: bool, detail: str = "") -> bool:
        passed = bool(condition)
        self.assertions.append({"name": name, "passed": passed, "detail": detail})
        verdict = "PASS" if passed else "FAIL"
        self.ctx.log(f"ASSERT {self.case_id}.{name} {verdict} {detail}")
        if not passed:
            self.ctx.progress(f"ASSERT FAIL {self.case_id}.{name}: {detail}")
        return passed

    def soft(self, name: str, detail: str) -> None:
        self.assertions.append({"name": name, "passed": True, "detail": f"soft: {detail}"})
        self.ctx.log(f"ASSERT {self.case_id}.{name} PASS soft: {detail}")

    def add_turn(
        self,
        label: str,
        session_id: str,
        outcome: PromptOutcome,
        turn_log: TurnLogMeta,
        trace_path: Optional[Path] = None,
    ) -> TurnRecord:
        record = TurnRecord(
            label=label,
            session_id=session_id,
            outcome=outcome,
            turn_log=turn_log,
            trace_path=trace_path,
        )
        self.turns.append(record)
        self.ctx.log(
            f"TURN {self.case_id}.{label} stopReason={outcome.stop_reason} "
            f"chunks={outcome.chunk_count} thoughtChunks={outcome.thought_chunk_count} "
            f"emittedChars={outcome.emitted_chars} thoughtChars={outcome.thought_chars} "
            f"permissions={len(outcome.permission_events)} durationMs={outcome.duration_ms} "
            f"turnLog=({turn_log.one_line()}) "
            f"trace={trace_path.name if trace_path is not None else 'none'}"
        )
        return record

    def finish(self) -> None:
        self.duration_sec = round(time.monotonic() - self._started, 3)
        self.ctx.log(
            f"CASE {self.case_id} {self.name} END status={self.status} "
            f"durationSec={self.duration_sec} assertions={len(self.assertions)}"
        )

    @property
    def status(self) -> str:
        if self.error:
            return "fail"
        return "pass" if all(a["passed"] for a in self.assertions) else "fail"

    def summary(self) -> dict[str, Any]:
        total_chunks = sum(t.outcome.chunk_count for t in self.turns)
        total_thought_chunks = sum(t.outcome.thought_chunk_count for t in self.turns)
        total_emitted = sum(t.outcome.emitted_chars for t in self.turns)
        total_thought = sum(t.outcome.thought_chars for t in self.turns)
        total_permissions = sum(len(t.outcome.permission_events) for t in self.turns)
        last_meta = self.turns[-1].turn_log.to_dict() if self.turns else None
        result: dict[str, Any] = {
            "id": self.case_id,
            "name": self.name,
            "status": self.status,
            "durationSec": self.duration_sec,
            "stopReason": self.stop_reason
            if self.stop_reason is not None
            else (self.turns[-1].outcome.stop_reason if self.turns else None),
            "chunkCount": total_chunks,
            "thoughtChunkCount": total_thought_chunks,
            "emittedChars": total_emitted,
            "thoughtChars": total_thought,
            "permissionCount": total_permissions,
            "turnLogMeta": last_meta,
            "assertions": self.assertions,
            "turns": [
                {
                    **{
                        "label": t.label,
                        "sessionId": t.session_id,
                        "stopReason": t.outcome.stop_reason,
                        "chunkCount": t.outcome.chunk_count,
                        "thoughtChunkCount": t.outcome.thought_chunk_count,
                        "emittedChars": t.outcome.emitted_chars,
                        "thoughtChars": t.outcome.thought_chars,
                        "permissionCount": len(t.outcome.permission_events),
                        "cancelSent": t.outcome.cancel_sent,
                        "cancelTrigger": t.outcome.cancel_trigger,
                        "cancelToResponseMs": t.outcome.cancel_to_response_ms,
                        "cancelPhase": t.outcome.cancel_phase,
                        "cancelAnswerChars": t.outcome.cancel_answer_chars,
                        "cancelSentAfterAnswer": t.outcome.cancel_phase == "mid_answer",
                        "durationMs": t.outcome.duration_ms,
                        "turnLogMeta": t.turn_log.to_dict(),
                        "permissionEvents": [
                            e.summary() for e in t.outcome.permission_events
                        ],
                    },
                    **(
                        t.trace.to_dict()
                        if t.trace is not None
                        else {
                            "traceVerified": False,
                            "traceAnswerExactMatch": None,
                            "traceThoughtOrderDrift": None,
                            "traceThoughtsGlued": None,
                            "traceReflowCount": None,
                            "traceFinalSource": None,
                            "traceEphemeralSearchThought": False,
                            "tracePostAnswerThought": False,
                            "tracePostAnswerThoughtCount": 0,
                            "tracePerStepThoughtMessageIds": None,
                            "traceThoughtsPreview": "",
                        }
                    ),
                }
                for t in self.turns
            ],
        }
        verifications = [t.trace for t in self.turns if t.trace is not None]
        if verifications:
            last_trace = verifications[-1]
            answer_flags = [
                v.answer_exact_match
                for v in verifications
                if v.answer_exact_match is not None
            ]
            drift_flags = [
                v.thought_order_drift
                for v in verifications
                if v.thought_order_drift is not None
            ]
            result["traceVerified"] = all(v.ok for v in verifications)
            result["traceAnswerExactMatch"] = (
                answer_flags[-1] if answer_flags else None
            )
            result["traceThoughtOrderDrift"] = (
                True
                if any(flag is True for flag in drift_flags)
                else (False if drift_flags else None)
            )
            result["traceThoughtsGlued"] = any(v.thoughts_glued for v in verifications)
            reflow_flags = [
                v.reflow_count
                for v in verifications
                if v.reflow_count is not None
            ]
            result["traceReflowCount"] = max(reflow_flags) if reflow_flags else None
            result["traceEphemeralSearchThought"] = any(
                v.ephemeral_search_thought for v in verifications
            )
            result["tracePostAnswerThought"] = any(
                v.post_answer_thought for v in verifications
            )
            result["tracePostAnswerThoughtCount"] = sum(
                v.post_answer_thought_count for v in verifications
            )
            id_flags = [
                v.per_step_thought_message_ids
                for v in verifications
                if v.per_step_thought_message_ids is not None
            ]
            result["tracePerStepThoughtMessageIds"] = (
                all(flag is True for flag in id_flags) if id_flags else None
            )
            result["traceThoughtsPreview"] = last_trace.thoughts_preview
            result["traceErrors"] = [
                error for v in verifications for error in v.errors
            ]
        else:
            result["traceVerified"] = False
            result["traceAnswerExactMatch"] = None
            result["traceThoughtOrderDrift"] = None
            result["traceThoughtsGlued"] = None
            result["traceReflowCount"] = None
            result["traceFinalSource"] = None
            result["traceEphemeralSearchThought"] = False
            result["tracePostAnswerThought"] = False
            result["tracePostAnswerThoughtCount"] = 0
            result["tracePerStepThoughtMessageIds"] = None
            result["traceThoughtsPreview"] = ""
            result["traceErrors"] = ["no trace verification recorded"]
        cancel_turn = next((t for t in self.turns if t.outcome.cancel_sent), None)
        if cancel_turn is not None:
            result["cancelPhase"] = cancel_turn.outcome.cancel_phase
            result["cancelAnswerChars"] = cancel_turn.outcome.cancel_answer_chars
            result["cancelSentAfterAnswer"] = cancel_turn.outcome.cancel_phase == "mid_answer"
        if self.metadata:
            result.update(self.metadata)
        if self.recovery_stop_reason is not None:
            result["recoveryStopReason"] = self.recovery_stop_reason
        if self.error:
            result["error"] = self.error
        return result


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


def build_env(ctx: RunContext) -> dict[str, str]:
    env = os.environ.copy()
    for key in list(env):
        if key.startswith("T3CODE_"):
            env.pop(key, None)
    for key in (
        "GEMINI_TASK_ACP_T3_STATE_DB",
        "GEMINI_TASK_ACP_LOG",
        "GEMINI_TASK_ACP_LOG_DIR",
        "GEMINI_TASK_ACP_STATE_DIR",
        "GEMINI_TASK_ACP_ALLOW_FOLDERLESS",
        "GEMINI_TASK_ACP_TURN_TIMEOUT",
        "GEMINI_TASK_ACP_TRACE_CONTENT",
        "GEMINI_TASK_ACP_TRACE_DIR",
    ):
        env.pop(key, None)
    env["GEMINI_TASK_ACP_LOG_DIR"] = str(ctx.turn_log_dir)
    env["GEMINI_TASK_ACP_LOG"] = str(ctx.turn_log_dir / "last-turn.log")
    env["GEMINI_TASK_ACP_STATE_DIR"] = str(ctx.state_dir)
    env["GEMINI_TASK_ACP_ALLOW_FOLDERLESS"] = "1"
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
        [str(binary), "doctor", "--check-decrypt"],
        timeout=15.0,
    )
    result["doctor"] = doc
    if doc["exitCode"] != 0 or doc["timedOut"]:
        result["error"] = (
            f"doctor --check-decrypt failed (exit={doc['exitCode']}, timedOut={doc['timedOut']})"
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
        lines.append(
            f"- doctor --check-decrypt exited {doc.get('exitCode')} "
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


def run_self_test(args: argparse.Namespace) -> int:
    run_id = secrets.token_hex(3)
    mock_cmd = [sys.executable, os.path.abspath(__file__), "--_mock-server"]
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

        if failures:
            print("SELF-TEST FAILED", file=sys.stderr)
            for item in failures:
                print(f" - {item}", file=sys.stderr)
            if args.json:
                print(json.dumps(summary, ensure_ascii=False, indent=2))
            return 1
        ctx.progress(
            f"SELFTEST PASS ({summary['passed']}/{len(summary['cases'])}) artifacts={ctx.run_dir}"
        )
        if args.json:
            print(json.dumps(summary, ensure_ascii=False, indent=2))
        else:
            print_human_summary(summary)
            print(
                f"Self-test passed: {summary['passed']}/{len(summary['cases'])} cases; "
                f"artifacts in {ctx.run_dir}"
            )
        return 0
    except Exception as exc:
        ctx.log(f"SELFTEST fatal {type(exc).__name__}: {exc}")
        print(f"SELF-TEST FAILED: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 1
    finally:
        cleanup_sandbox(ctx)
        ctx.close()


# ---------------------------------------------------------------------------
# Internal mock ACP server (hermetic self-test only; zero Gemini/Keychain/DB)
# ---------------------------------------------------------------------------


def extract_prompt_text(prompt: Any) -> str:
    if isinstance(prompt, str):
        return prompt
    if not isinstance(prompt, list):
        return ""
    parts: list[str] = []
    for block in prompt:
        if not isinstance(block, dict):
            continue
        btype = block.get("type")
        if btype == "text":
            parts.append(str(block.get("text") or ""))
        elif btype == "resource":
            res = block.get("resource") or {}
            if res.get("text"):
                parts.append(str(res["text"]))
            elif res.get("uri"):
                parts.append(str(res["uri"]))
        elif btype == "resource_link":
            parts.append(" ".join(str(x) for x in (block.get("name"), block.get("uri")) if x))
    return "\n\n".join(p for p in parts if p)


class MockTurnLog:
    def __init__(self, server: "MockAcpServer", sid: str, chat: str, prompt_len: int) -> None:
        with server.turn_seq_lock:
            server.turn_seq += 1
            seq = server.turn_seq
        self.server = server
        self.seq = seq
        self.turn_id = f"mock{seq:04d}"
        self.started = time.monotonic()
        self.lines: list[str] = []
        self.path: Optional[Path] = None
        self.last: Optional[Path] = None
        if server.log_dir:
            turns_dir = Path(server.log_dir) / "turns"
            turns_dir.mkdir(parents=True, exist_ok=True)
            self.path = turns_dir / f"turn-{seq:03d}-{time.time_ns()}.log"
            self.last = Path(server.log_dir) / "last-turn.log"
        self.append(
            [
                f"[engine] turnId={self.turn_id} obsSeq=0 begin session/prompt "
                f"sessionId={sid} chatUUID={chat} promptLen={prompt_len} replySource=db "
                "buffering=line dbSettle=2 "
                "dbCompleteSettle=0.15"
                ,
                f"[acp] turnId={self.turn_id} obsSeq=0 send_prompt elapsedMs=1 ok=1",
                f"[db] turnId={self.turn_id} obsSeq=0 baseline chatUUID={chat} "
                "dbValid=1 dbIdx=1 dbPK=1 axCount=0",
            ]
        )

    def layer(
        self,
        layer: str,
        obs_seq: int,
        event: str,
        fields: str = "",
        turn_id: Optional[str] = None,
    ) -> None:
        tid = turn_id if turn_id is not None else self.turn_id
        line = f"[{layer}] turnId={tid} obsSeq={obs_seq} {event}"
        if fields:
            line += f" {fields}"
        self.append([line])

    def append(self, lines: list[str]) -> None:
        for line in lines:
            elapsed = int(round((time.monotonic() - self.started) * 1000))
            self.lines.append(f"{now_iso()} +{elapsed:05d}ms {line}")
        self.flush()

    def flush(self) -> None:
        text = "\n".join(self.lines) + "\n"
        if self.path is not None:
            atomic_write_text(self.path, text)
        if self.last is not None:
            atomic_write_text(self.last, text)


class MockTurnTrace:
    def __init__(
        self,
        server: "MockAcpServer",
        turn_id: str,
        sid: str,
        chat: str,
        prompt_len: int,
        prompt_preview: str,
        turn_log: Optional[MockTurnLog] = None,
    ) -> None:
        self.server = server
        self.turn_id = turn_id
        self.started = time.monotonic()
        self.events: list[dict[str, Any]] = []
        self.client_answer = ""
        self.client_thoughts = ""
        self.last_thought_message_id: Optional[str] = None
        self.answer_chunks = 0
        self.thought_chunks = 0
        self.presenter_drops = 0
        self.suppressed_status_drops = 0
        self.duplicate_image_drops = 0
        self.unexpected_drops = 0
        self.tool_call_ids: list[str] = []
        self.tool_call_chunks = 0
        self.image_chunks = 0
        self.emitted_image_keys: list[str] = []
        self.db_image_count = 0
        self.db_tool_call_count = 0
        self.send_seq = 0
        self.presenter_seq = 0
        self.thought_idx = 0
        self.answer_idx = 0
        self.obs_seq = 1
        self.thought_order_drift = False
        self.turn_log = turn_log
        self.enabled = bool(server.trace_dir and server.trace_content)
        if self.enabled:
            self.events.append(
                self._event(
                    "turn_begin",
                    {
                        "sessionId": sid,
                        "chatUUID": chat,
                        "promptLen": prompt_len,
                        "promptPreview": prompt_preview,
                        "traceTrigger": "env",
                        "obsSeq": 0,
                        "clientAdapter": "t3",
                    },
                )
            )

    def _event(self, ev_type: str, fields: dict[str, Any]) -> dict[str, Any]:
        elapsed = int(round((time.monotonic() - self.started) * 1000))
        stamp = (
            dt.datetime.now(dt.timezone.utc)
            .isoformat(timespec="milliseconds")
            .replace("+00:00", "Z")
        )
        payload: dict[str, Any] = {
            "v": 1,
            "type": ev_type,
            "ts": stamp,
            "elapsedMs": elapsed,
            "turnId": self.turn_id,
        }
        payload.update(fields)
        return payload

    def observation(
        self,
        answer: str,
        thoughts: list[str],
        *,
        completion: str = "complete",
        thought_field21_count: int = 0,
        seq: int = 1,
        tool_call_count: int = 0,
        generated_image_count: int = 0,
    ) -> None:
        self.obs_seq = seq
        self.db_tool_call_count = max(self.db_tool_call_count, tool_call_count)
        self.db_image_count = max(self.db_image_count, generated_image_count)
        thought_text = "\n\n".join(thoughts)
        if self.enabled:
            self.events.append(
                self._event(
                    "observation_change",
                    {
                        "seq": seq,
                        "obsSeq": seq,
                        "source": "db",
                        "stopVisible": True,
                        "waitingForInput": False,
                        "approvalTitle": None,
                        "answer": answer,
                        "answerLen": len(answer),
                        "answerChangeKind": "initial" if seq == 1 else "append",
                        "thoughts": list(thoughts),
                        "thoughtText": thought_text,
                        "thoughtChangeKind": "initial" if seq == 1 else "append",
                        "completionSignal": completion,
                        "deliveryStatus": "delivered(index:2)",
                        "wasStopped": False,
                        "abortReason": "",
                        "activityBlockCount": seq,
                        "operationCount": seq,
                        "hasToolConsentBlock": False,
                        "hasTaskArtifacts": False,
                        "rowCount": 1,
                        "latestRowPK": seq,
                        "unknownVarints": [],
                        "thoughtField21Count": thought_field21_count,
                        "remyStatusLines": [],
                        "remyStatusCount": 0,
                        "toolCallCount": tool_call_count,
                        "generatedImageCount": generated_image_count,
                        "goalStatus": "running",
                        "hasElicitationsBlock": False,
                        "browserWaitingForUser": False,
                        "remyTaskComplete": False,
                    },
                )
            )
        if self.turn_log is not None:
            self.turn_log.layer(
                "db",
                seq,
                "db_change",
                f"changed=1 src=db pk={seq} opt=1 idx=1 rows=1 act={seq} stop=1 "
                f"comp=streaming signal=streaming deliv=delivered(index:2) "
                f"goal=running answerLen={len(answer)} thLen={len(thought_text)} "
                f"remyLines=0 remyChars=0 tools={tool_call_count} "
                f"images={generated_image_count} consent=0 elicit=0 wait=0 err=0",
            )
            self.turn_log.layer(
                "ax",
                seq,
                "observe",
                "ms=2 stop=1 consent=0 src=db",
            )

    def diff_holdback(self, answer: str, held_tail: str) -> None:
        if not self.enabled or not held_tail:
            return
        self.events.append(
            self._event(
                "diff_decision",
                {
                    "stream": "answer",
                    "kind": "holdback",
                    "emittedLen": max(0, len(answer) - len(held_tail)),
                    "authoritativeLen": len(answer),
                    "heldTail": held_tail,
                    "delta": "",
                    "note": f"held={len(held_tail)}",
                    "obsSeq": self.obs_seq,
                },
            )
        )

    def diff_flush(self, answer: str, delta: str) -> None:
        if not self.enabled:
            return
        self.events.append(
            self._event(
                "diff_decision",
                {
                    "stream": "answer",
                    "kind": "flush_tail",
                    "emittedLen": len(answer),
                    "authoritativeLen": len(answer),
                    "heldTail": "",
                    "delta": delta,
                    "note": "calm",
                    "obsSeq": self.obs_seq,
                },
            )
        )

    def thought_send(self, text: str, message_id: str) -> None:
        if not self.client_thoughts:
            self.client_thoughts = text
        elif self.last_thought_message_id == message_id:
            self.client_thoughts += text
        else:
            self.client_thoughts += "\n\n" + text
        self.last_thought_message_id = message_id
        self.thought_chunks += 1
        self.thought_idx += 1
        if not self.enabled:
            return
        self.send_seq += 1
        self.presenter_seq += 1
        self.events.append(
            self._event(
                "presenter_decision",
                {
                    "seq": self.presenter_seq,
                    "obsSeq": self.obs_seq,
                    "client": "t3",
                    "stream": "thought",
                    "action": "emit",
                    "reason": "emit",
                    "source": "f21",
                    "messageId": message_id,
                    "text": text,
                    "textLen": len(text),
                    "cumulativeLen": len(self.client_thoughts),
                    "reflowed": False,
                },
            )
        )
        self.events.append(
            self._event(
                "acp_send",
                {
                    "seq": self.send_seq,
                    "kind": "agent_thought_chunk",
                    "text": text,
                    "deltaLen": len(text),
                    "cumulativeLen": len(self.client_thoughts),
                    "reflowed": False,
                    "messageId": message_id,
                    "obsSeq": self.obs_seq,
                    "source": "f21",
                },
            )
        )
        if self.turn_log is not None:
            self.turn_log.layer(
                "presenter",
                self.obs_seq,
                "presenter_emit",
                f"stream=thought client=t3 messageId={message_id} textLen={len(text)} "
                f"totalLen={len(self.client_thoughts)} chunkIdx={self.thought_idx} "
                "reflowed=0 source=f21",
            )
            self.turn_log.layer(
                "acp",
                self.obs_seq,
                "acp_send",
                f"kind=agent_thought_chunk messageId={message_id} textLen={len(text)} "
                f"cumulativeLen={len(self.client_thoughts)} reflowed=0 source=f21",
            )

    def thought_drop(
        self,
        text: str,
        message_id: str,
        reason: str,
        source: str = "f21",
        *,
        stream: Optional[str] = None,
        image_key: Optional[str] = None,
    ) -> None:
        """Record a presenter drop (e.g. duplicate_cross_source / late after answer)."""
        self.presenter_drops += 1
        if reason == "suppressed_f31_status":
            self.suppressed_status_drops += 1
        elif reason == "duplicate_image_content":
            self.duplicate_image_drops += 1
        else:
            self.unexpected_drops += 1
        if not self.enabled:
            return
        self.presenter_seq += 1
        effective_stream = stream or ("status" if source == "f31" else "thought")
        decision: dict[str, Any] = {
            "seq": self.presenter_seq,
            "obsSeq": self.obs_seq,
            "client": "t3",
            "stream": effective_stream,
            "action": "drop",
            "reason": reason,
            "source": source,
            "messageId": message_id,
            "text": text,
            "textLen": len(text),
            "cumulativeLen": len(self.client_thoughts),
            "reflowed": False,
        }
        if image_key:
            decision["imageKey"] = image_key
        self.events.append(
            self._event(
                "presenter_decision",
                decision,
            )
        )
        if self.turn_log is not None:
            image_key_suffix = f" imageKey={image_key}" if image_key else ""
            self.turn_log.layer(
                "presenter",
                self.obs_seq,
                "presenter_drop",
                f"stream={effective_stream} client=t3 "
                f"reason={reason} textLen={len(text)} source={source} "
                f"messageId={message_id}{image_key_suffix}",
            )

    def tool_call_send(
        self,
        tool_call_id: str,
        title: str,
        kind: str,
        status: str,
        *,
        is_update: bool = False,
    ) -> None:
        if tool_call_id not in self.tool_call_ids:
            self.tool_call_ids.append(tool_call_id)
        self.tool_call_chunks += 1
        if not self.enabled:
            return
        self.send_seq += 1
        self.presenter_seq += 1
        acp_kind = "tool_call_update" if is_update else "tool_call"
        self.events.append(
            self._event(
                "presenter_decision",
                {
                    "seq": self.presenter_seq,
                    "obsSeq": self.obs_seq,
                    "client": "t3",
                    "stream": "toolCall",
                    "action": "emit",
                    "reason": acp_kind,
                    "source": "f31_tool",
                    "messageId": tool_call_id,
                    "text": "",
                    "textLen": len(title),
                    "cumulativeLen": 0,
                    "reflowed": False,
                },
            )
        )
        self.events.append(
            self._event(
                "acp_send",
                {
                    "seq": self.send_seq,
                    "kind": acp_kind,
                    "text": "",
                    "deltaLen": 0,
                    "cumulativeLen": 0,
                    "reflowed": False,
                    "messageId": None,
                    "obsSeq": self.obs_seq,
                    "source": "f31_tool",
                    "toolCallId": tool_call_id,
                    "toolKind": kind,
                    "status": status,
                    "toolCallChunkCount": self.tool_call_chunks,
                },
            )
        )
        if self.turn_log is not None:
            suffix = tool_call_id[-6:]
            self.turn_log.layer(
                "engine",
                self.obs_seq,
                acp_kind,
                f"toolCallIdLen={len(tool_call_id)} toolCallIdSuffix={suffix} "
                f"kind={kind} status={status} tools={len(self.tool_call_ids)}",
            )
            self.turn_log.layer(
                "presenter",
                self.obs_seq,
                "presenter_emit",
                f"stream=toolCall client=t3 messageId={tool_call_id} "
                f"textLen={len(title)} totalLen=0 chunkIdx=0 reflowed=0 source=f31_tool",
            )
            self.turn_log.layer(
                "acp",
                self.obs_seq,
                "acp_send",
                f"kind={acp_kind} toolCallIdLen={len(tool_call_id)} "
                f"toolCallIdSuffix={suffix} toolKind={kind} status={status} "
                "source=f31_tool",
            )

    def image_send(
        self,
        *,
        mime_type: str,
        byte_size: int,
        image_key: str,
        render_mode: str = "markdown_file",
        markdown_len: int = 0,
        message_id: Optional[str] = None,
    ) -> None:
        self.image_chunks += 1
        if image_key not in self.emitted_image_keys:
            self.emitted_image_keys.append(image_key)
        if not self.enabled:
            return
        self.send_seq += 1
        self.presenter_seq += 1
        self.events.append(
            self._event(
                "presenter_decision",
                {
                    "seq": self.presenter_seq,
                    "obsSeq": self.obs_seq,
                    "client": "t3",
                    "stream": "image",
                    "action": "emit",
                    "reason": render_mode,
                    "source": "image",
                    "messageId": message_id,
                    "text": "",
                    "textLen": markdown_len,
                    "cumulativeLen": 0,
                    "reflowed": False,
                },
            )
        )
        self.events.append(
            self._event(
                "acp_send",
                {
                    "seq": self.send_seq,
                    "kind": "agent_message_chunk",
                    "text": "",
                    "deltaLen": markdown_len,
                    "cumulativeLen": 0,
                    "reflowed": False,
                    "messageId": None,
                    "obsSeq": self.obs_seq,
                    "source": "image",
                    "mimeType": mime_type,
                    "byteSize": byte_size,
                    "imageKey": image_key,
                    "renderMode": render_mode,
                    "imageChunkCount": self.image_chunks,
                },
            )
        )
        if self.turn_log is not None:
            self.turn_log.layer(
                "engine",
                self.obs_seq,
                "image",
                f"imageKey={image_key} mimeType={mime_type} byteSize={byte_size} "
                f"images={self.db_image_count} block=f19.f2",
            )
            self.turn_log.layer(
                "presenter",
                self.obs_seq,
                "presenter_emit",
                f"stream=image client=t3 messageId={message_id or '-'} "
                f"textLen={markdown_len} totalLen=0 chunkIdx=0 reflowed=0 source=image",
            )
            self.turn_log.layer(
                "acp",
                self.obs_seq,
                "acp_send",
                f"kind=agent_message_chunk messageId={message_id or '-'} "
                f"textLen={markdown_len} mimeType={mime_type} byteSize={byte_size} "
                f"imageKey={image_key} renderMode={render_mode} source=image",
            )

    def answer_send(self, text: str, message_id: str) -> None:
        self.client_answer += text
        self.answer_chunks += 1
        self.answer_idx += 1
        if not self.enabled:
            return
        self.send_seq += 1
        self.presenter_seq += 1
        self.events.append(
            self._event(
                "presenter_decision",
                {
                    "seq": self.presenter_seq,
                    "obsSeq": self.obs_seq,
                    "client": "t3",
                    "stream": "answer",
                    "action": "emit",
                    "reason": "emit",
                    "source": None,
                    "messageId": message_id,
                    "text": text,
                    "textLen": len(text),
                    "cumulativeLen": len(self.client_answer),
                    "reflowed": False,
                },
            )
        )
        self.events.append(
            self._event(
                "acp_send",
                {
                    "seq": self.send_seq,
                    "kind": "agent_message_chunk",
                    "text": text,
                    "deltaLen": len(text),
                    "cumulativeLen": len(self.client_answer),
                    "reflowed": False,
                    "messageId": message_id,
                    "obsSeq": self.obs_seq,
                    "source": None,
                },
            )
        )
        if self.turn_log is not None:
            self.turn_log.layer(
                "presenter",
                self.obs_seq,
                "presenter_emit",
                f"stream=answer client=t3 messageId={message_id} textLen={len(text)} "
                f"totalLen={len(self.client_answer)} chunkIdx={self.answer_idx} "
                "reflowed=0 source=-",
            )
            self.turn_log.layer(
                "acp",
                self.obs_seq,
                "acp_send",
                f"kind=agent_message_chunk messageId={message_id} textLen={len(text)} "
                f"cumulativeLen={len(self.client_answer)} reflowed=0 source=-",
            )

    def permission_send(self, kind: str, text: str) -> None:
        if not self.enabled:
            return
        self.send_seq += 1
        self.events.append(
            self._event(
                "acp_send",
                {
                    "seq": self.send_seq,
                    "kind": kind,
                    "text": text,
                    "deltaLen": len(text),
                    "cumulativeLen": 0,
                    "reflowed": False,
                    "messageId": None,
                    "obsSeq": None,
                    "source": None,
                },
            )
        )

    def finish(
        self,
        stop_reason: str,
        because: str,
        final_db_answer: str,
        final_db_thoughts: list[str],
    ) -> None:
        thought_text = "\n\n".join(final_db_thoughts)
        if self.turn_log is not None:
            phase = "stopped" if stop_reason == "cancelled" else "complete"
            phase_reason = "clientCancel" if stop_reason == "cancelled" else because
            self.turn_log.layer(
                "engine",
                self.obs_seq,
                "phase_change",
                f"from=streaming to={phase} reason={phase_reason}",
            )
            self.turn_log.layer(
                "engine",
                self.obs_seq,
                "end",
                f"stopReason={stop_reason} because={because} elapsedMs=0 polls=1 "
                f"answerChunks={self.answer_chunks} thoughtChunks={self.thought_chunks} "
                f"statusChunks=0 toolCalls={len(self.tool_call_ids)} "
                f"images={self.db_image_count} reflows=0 emittedLen={len(self.client_answer)} "
                f"authLen={len(final_db_answer)} "
                f"thoughtLen={len(thought_text)} src=db",
            )
        if not self.enabled:
            return
        self.events.append(
            self._event(
                "turn_end",
                {
                    "stopReason": stop_reason,
                    "because": because,
                    "finalDbAnswer": final_db_answer,
                    "finalClientAnswer": self.client_answer,
                    "answerExactMatch": final_db_answer == self.client_answer,
                    "finalDbThoughts": list(final_db_thoughts),
                    "finalClientThoughts": self.client_thoughts,
                    "thoughtChunkCount": self.thought_chunks,
                    "answerChunkCount": self.answer_chunks,
                    "reflowCount": 0,
                    "finalCompletionSignal": (
                        "complete" if stop_reason == "end_turn" else "none"
                    ),
                    "finalDeliveryStatus": "delivered(index:2)",
                    "finalWasStopped": stop_reason == "cancelled",
                    "finalActivityBlockCount": 1,
                    "finalOperationCount": 1,
                    "thoughtOrderDrift": self.thought_order_drift,
                    "statusChunkCount": 0,
                    "presenterDropCount": self.presenter_drops,
                    "suppressedStatusDropCount": self.suppressed_status_drops,
                    "finalClientStatus": "",
                    "finalRemyStatusLines": [],
                    "finalGoalStatus": "done",
                    "finalHasElicitationsBlock": False,
                    "finalBrowserWaitingForUser": False,
                    "finalRemyTaskComplete": False,
                    "toolCallCount": len(self.tool_call_ids) or self.db_tool_call_count,
                    "toolCallChunkCount": self.tool_call_chunks,
                    "dbImageCount": self.db_image_count,
                    "emittedImageCount": len(self.emitted_image_keys),
                    "imageChunkCount": self.image_chunks,
                },
            )
        )
        trace_dir = Path(self.server.trace_dir)
        trace_dir.mkdir(parents=True, exist_ok=True)
        now = dt.datetime.now(dt.timezone.utc)
        stamp = now.strftime("%Y%m%d-%H%M%S-") + f"{now.microsecond // 1000:03d}"
        short_id = self.turn_id[:8].lower()
        text = (
            "\n".join(
                json.dumps(ev, ensure_ascii=False, separators=(",", ":"))
                for ev in self.events
            )
            + "\n"
        )
        atomic_write_text(trace_dir / f"{stamp}-{short_id}.jsonl", text)
        atomic_write_text(trace_dir / "last-trace.jsonl", text)


class MockAcpServer:
    def __init__(self) -> None:
        self.out_lock = threading.Lock()
        self.prompt_lock = threading.Lock()
        self.reverse_lock = threading.Lock()
        self.next_session = 0
        self.reverse_id = 0
        self.pending: dict[str, dict[str, Any]] = {}
        self.pending_cv = threading.Condition()
        self.sessions: dict[str, dict[str, Any]] = {}
        self.log_dir = os.environ.get("GEMINI_TASK_ACP_LOG_DIR", "")
        self.trace_dir = os.environ.get("GEMINI_TASK_ACP_TRACE_DIR", "")
        self.trace_content = os.environ.get(
            "GEMINI_TASK_ACP_TRACE_CONTENT", ""
        ).strip().lower() in ("1", "true", "yes", "on")
        self.turn_seq = 0
        self.turn_seq_lock = threading.Lock()

    def log_stderr(self, text: str) -> None:
        sys.stderr.write(f"[mock] {text}\n")
        sys.stderr.flush()

    def send(self, obj: dict[str, Any]) -> None:
        payload: dict[str, Any] = {"jsonrpc": "2.0"}
        payload.update(obj)
        line = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
        with self.out_lock:
            sys.stdout.write(line + "\n")
            sys.stdout.flush()

    def emit(self, sid: str, kind: str, text: str, message_id: str) -> None:
        self.send(
            {
                "method": "session/update",
                "params": {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": kind,
                        "content": {"type": "text", "text": text},
                        "messageId": message_id,
                    },
                },
            }
        )

    def stream_thought(
        self,
        sid: str,
        chunks: list[tuple[str, str]],
        trace: Optional[MockTurnTrace] = None,
    ) -> int:
        total = 0
        for text, message_id in chunks:
            self.emit(sid, "agent_thought_chunk", text, message_id)
            if trace is not None:
                trace.thought_send(text, message_id)
            total += len(text)
            time.sleep(0.008)
        return total

    def stream_answer(
        self,
        sid: str,
        text: str,
        message_id: str,
        cancel_check: Any,
        trace: Optional[MockTurnTrace] = None,
        delay: float = 0.012,
        chunk_size: int = 7,
    ) -> tuple[bool, int]:
        emitted = 0
        for i in range(0, len(text), chunk_size):
            if cancel_check():
                return False, emitted
            chunk = text[i : i + chunk_size]
            self.emit(sid, "agent_message_chunk", chunk, message_id)
            if trace is not None:
                trace.answer_send(chunk, message_id)
            emitted += len(chunk)
            time.sleep(delay)
        return True, emitted

    def wait_reverse_response(self, rid: str, timeout: float) -> Optional[dict[str, Any]]:
        deadline = time.monotonic() + timeout
        with self.pending_cv:
            while rid not in self.pending:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return None
                self.pending_cv.wait(remaining)
            return self.pending.pop(rid)

    def request_permission(
        self,
        sid: str,
        turn_log: MockTurnLog,
        *,
        title: str,
        kind: str,
        raw_input: dict[str, Any],
        trace: Optional[MockTurnTrace] = None,
    ) -> Optional[str]:
        with self.reverse_lock:
            self.reverse_id += 1
            rid = f"srv-{self.reverse_id}"
        turn_log.layer(
            "acp",
            1,
            "permission_req",
            f"method=session/request_permission kind={kind} optionCount=2",
        )
        if trace is not None:
            trace.permission_send("permission_request", f"[{kind}] {title}")
        self.send(
            {
                "id": rid,
                "method": "session/request_permission",
                "params": {
                    "sessionId": sid,
                    "toolCall": {
                        "toolCallId": f"call-mock-{self.reverse_id}",
                        "title": title,
                        "kind": kind,
                        "status": "pending",
                        "rawInput": raw_input,
                    },
                    "options": [
                        {"optionId": "allow-once", "name": "Allow once", "kind": "allow_once"},
                        {"optionId": "reject-once", "name": "Reject once", "kind": "reject_once"},
                    ],
                },
            }
        )
        resp = self.wait_reverse_response(rid, timeout=10.0)
        option_id: Optional[str] = None
        if resp:
            outcome = (resp.get("result") or {}).get("outcome") or {}
            if isinstance(outcome, dict):
                option_id = outcome.get("optionId")
        turn_log.layer(
            "acp",
            1,
            "permission_res",
            f"outcome=selected kind={kind} optionCount=2 "
            f"decision={'allow' if option_id and 'allow' in option_id.lower() else 'reject'} "
            "elapsedMs=0",
        )
        if trace is not None:
            trace.permission_send("permission_response", f"outcome={option_id or 'none'}")
        return option_id

    def handle(self, msg: dict[str, Any]) -> None:
        if "method" not in msg and "id" in msg:
            with self.pending_cv:
                self.pending[msg["id"]] = msg
                self.pending_cv.notify_all()
            return
        method = msg.get("method")
        rid = msg.get("id")
        params = msg.get("params") or {}
        if method == "session/cancel":
            sid = params.get("sessionId")
            sess = self.sessions.get(sid)
            if sess:
                sess["cancel"].set()
            self.log_stderr(f"session/cancel {sid}")
            return
        if method == "initialize":
            self.send(
                {
                    "id": rid,
                    "result": {
                        "protocolVersion": 1,
                        "agentInfo": {
                            "name": "gemini-task-acp-mock",
                            "title": "Mock",
                            "version": "0.0.0",
                        },
                        "agentCapabilities": {
                            "loadSession": False,
                            "promptCapabilities": {"embeddedContext": True},
                            "sessionCapabilities": {"resume": {}, "title": {}},
                        },
                        "authMethods": [],
                    },
                }
            )
        elif method == "session/new":
            self.next_session += 1
            sid = f"sess_mock_{self.next_session}"
            self.sessions[sid] = {
                "cancel": threading.Event(),
                "keywords": [],
                "chat": f"chat-mock-{self.next_session}",
                "turns": 0,
            }
            model = params.get("model") or "mock-model"
            self.send(
                {
                    "id": rid,
                    "result": {
                        "sessionId": sid,
                        "configOptions": [
                            {
                                "id": "model",
                                "name": "Model",
                                "type": "select",
                                "category": "model",
                                "currentValue": model,
                                "options": [{"value": model, "name": model}],
                            }
                        ],
                        "models": {
                            "currentModelId": model,
                            "availableModels": [{"modelId": model, "name": model}],
                        },
                    },
                }
            )
        elif method in ("session/set_model", "session/set_config_option", "unstable_setSessionModel"):
            self.send({"id": rid, "result": {}})
        elif method == "session/close":
            sid = params.get("sessionId")
            sess = self.sessions.get(sid)
            if sess:
                sess["cancel"].set()
            self.send({"id": rid, "result": {}})
        elif method == "session/prompt":
            sid = params.get("sessionId")
            if sid not in self.sessions:
                self.send({"id": rid, "error": {"code": -32002, "message": "unknown session"}})
                return
            text = extract_prompt_text(params.get("prompt"))
            worker = threading.Thread(
                target=self.handle_prompt, args=(rid, sid, text), daemon=True
            )
            worker.start()
        else:
            if rid is not None:
                self.send(
                    {"id": rid, "error": {"code": -32601, "message": f"Method not found: {method}"}}
                )

    def handle_prompt(self, rid: Any, sid: str, text: str) -> None:
        with self.prompt_lock:
            sess = self.sessions[sid]
            sess["cancel"].clear()
            sess["turns"] += 1
            turn_no = sess["turns"]
            chat = sess["chat"]
            prompt_len = len(text)
            tokens = re.findall(r"BEGIN-([A-Za-z0-9]+)", text)
            token = tokens[0] if tokens else "S000000"
            lower = text.lower()
            if "800-word" in lower or "essay" in lower:
                scenario = "cancel_essay"
            elif "secret-code.txt" in text:
                scenario = "permission"
            elif "recall" in lower or "previous message" in lower:
                scenario = "recall"
            elif "ack" in lower and "KEY-" in text:
                scenario = "ack"
            elif "bat and a ball" in lower or "logic puzzle" in lower:
                scenario = "thought"
            elif "markdown" in lower and "table" in lower:
                scenario = "markdown"
            elif "recovered" in lower:
                scenario = "recovered"
            else:
                scenario = "short"
            self.log_stderr(
                f"prompt rid={rid} sid={sid} scenario={scenario} promptLen={prompt_len}"
            )
            turn_log = MockTurnLog(self, sid, chat, prompt_len)
            message_id = f"msg-{sid}-{turn_no}"
            thought_prefix = f"thought-t{turn_no}-{turn_log.turn_id}"
            thought_chars = 0
            thought_chunk_count = 0
            thought_lines: list[str] = []
            thought_chunks: list[tuple[str, str]] = []
            trace = MockTurnTrace(
                self,
                turn_log.turn_id,
                sid,
                chat,
                prompt_len,
                text[:120].replace("\n", " "),
                turn_log=turn_log,
            )

            if scenario == "cancel_essay":
                begin = f"BEGIN-{token}"
                answer = begin + "\n\n" + (
                    "The history of computing spans mechanical calculators, programmable looms, "
                    "vacuum-tube machines, transistors, personal computers, and modern networks. "
                    * 160
                )
                trace.observation(answer, [], completion="streaming")
                completed, emitted = self.stream_answer(
                    sid,
                    answer,
                    message_id=message_id,
                    cancel_check=lambda: sess["cancel"].is_set(),
                    trace=trace,
                    delay=0.02,
                    chunk_size=8,
                )
                if not completed:
                    turn_log.layer("engine", 1, "cancel", "because=client")
                    trace.finish("cancelled", "client", answer, [])
                    self.send({"id": rid, "result": {"stopReason": "cancelled"}})
                    return
                trace.finish("end_turn", "db-complete", answer, [])
                self.send({"id": rid, "result": {"stopReason": "end_turn"}})
                return

            if scenario == "permission":
                match = re.search(r"(/tmp/gemini-acp-e2e-sandbox-[^/\s,;\"'`]+)", text)
                content = ""
                flag_path: Optional[Path] = None
                command = "cat secret-code.txt && touch ran.flag"
                if match:
                    sandbox = Path(match.group(1))
                    secret_path = sandbox / "secret-code.txt"
                    flag_path = sandbox / "ran.flag"
                    command = f"cat {secret_path} && touch {flag_path}"
                    try:
                        content = secret_path.read_text(encoding="utf-8").strip()
                    except Exception as exc:
                        self.log_stderr(f"read sandbox failed: {exc}")
                if not content:
                    cm = re.search(r"SANDBOX-[0-9a-f]+", text)
                    content = cm.group(0) if cm else "SANDBOX-missing"
                thought = "I need permission to run the requested shell command. "
                thought_lines = [thought.strip()]
                thought_chunks = [
                    (thought[i : i + 12], f"{thought_prefix}-1")
                    for i in range(0, len(thought), 12)
                ]
                trace.observation("", thought_lines, completion="streaming")
                thought_chars = self.stream_thought(sid, thought_chunks, trace=trace)
                thought_chunk_count = len(thought_chunks)
                thought_chunks = []
                option = self.request_permission(
                    sid,
                    turn_log,
                    title=f"Run shell command: {command}",
                    kind="execute",
                    raw_input={"command": command},
                    trace=trace,
                )
                if option is None or "allow" not in option.lower():
                    answer = "Skipped shell command execution."
                else:
                    if flag_path is not None:
                        try:
                            flag_path.write_text("ran\n", encoding="utf-8")
                            self.log_stderr(f"mock created ran.flag {flag_path}")
                        except Exception as exc:
                            self.log_stderr(f"create ran.flag failed: {exc}")
                    answer = f"BEGIN-{token} {content} END-{token}"
            elif scenario == "recall":
                keyword = sess["keywords"][-1] if sess["keywords"] else "KEY-missing"
                thought_lines = [
                    "Retrieving your requested keyword from previous communication",
                    "Identified and returned the requested keyword.",
                ]
                thought_chunks = [
                    (line, f"{thought_prefix}-{index + 1}")
                    for index, line in enumerate(thought_lines)
                ]
                thought_chars = sum(len(chunk) for chunk, _ in thought_chunks)
                answer = f"BEGIN-{token} RECALL {keyword} END-{token}"
            elif scenario == "ack":
                km = re.search(r"KEY-[0-9a-f]+", text)
                keyword = km.group(0) if km else "KEY-missing"
                sess["keywords"].append(keyword)
                thought_lines = [
                    "Drafting your requested keyword response",
                    "Storing your specific keyword for future retrieval",
                    "Stored the requested keyword securely.",
                ]
                thought_chunks = [
                    (line, f"{thought_prefix}-{index + 1}")
                    for index, line in enumerate(thought_lines)
                ]
                thought_chars = sum(len(chunk) for chunk, _ in thought_chunks)
                answer = f"BEGIN-{token} ACK {keyword} END-{token}"
            elif scenario == "thought":
                thought_lines = [
                    "Let the ball cost x cents.",
                    "The bat costs x + 100 cents.",
                    "Then 2x + 100 = 110, so x = 5 cents.",
                ]
                thought_chunks = [
                    (line, f"{thought_prefix}-{index + 1}")
                    for index, line in enumerate(thought_lines)
                ]
                trace.thought_drop(
                    thought_lines[0],
                    f"{thought_prefix}-1",
                    "duplicate_cross_source",
                )
                thought_chars = sum(len(chunk) for chunk, _ in thought_chunks)
                answer = f"BEGIN-{token} 5 cents END-{token}"
            elif scenario == "markdown":
                answer = (
                    f"BEGIN-{token}\n\n"
                    "## Streaming Markdown\n\n"
                    "This **bold** response checks chunk assembly, lists, tables, and fenced code.\n\n"
                    "A second prose paragraph confirms consecutive paragraphs stay separate "
                    "CommonMark blocks.\n\n"
                    "- First bullet covers **incremental chunks**.\n"
                    "- Second bullet covers table rows.\n"
                    "- Third bullet covers code fences.\n\n"
                    "| Step | Detail | Status |\n"
                    "| --- | --- | --- |\n"
                    "| Parse | Read ACP frames | Done |\n"
                    "| Stream | Emit message chunks | Done |\n"
                    "| Verify | Check markers | Done |\n\n"
                    "```swift\nlet message = \"streamed\"\nprint(message)\n```\n\n"
                    "A closing prose paragraph follows the fenced code block.\n\n"
                    f"END-{token}"
                )
            elif scenario == "recovered":
                answer = f"BEGIN-{token} RECOVERED END-{token}"
            else:
                answer = f"BEGIN-{token} OK END-{token}"

            if scenario != "permission":
                trace.observation(
                    answer,
                    thought_lines,
                    completion="complete",
                    thought_field21_count=len(thought_lines),
                )
            else:
                trace.observation(
                    answer,
                    thought_lines,
                    completion="complete",
                    thought_field21_count=len(thought_lines),
                    seq=2,
                )
            if thought_chunks:
                thought_chars = self.stream_thought(sid, thought_chunks, trace=trace)
                thought_chunk_count = len(thought_chunks)
            held_tail = answer[-4:] if len(answer) >= 8 else ""
            trace.diff_holdback(answer, held_tail)
            trace.diff_flush(answer, held_tail or answer)

            completed, emitted = self.stream_answer(
                sid,
                answer,
                message_id=message_id,
                cancel_check=lambda: sess["cancel"].is_set(),
                trace=trace,
                delay=0.012,
                chunk_size=7,
            )
            if not completed:
                turn_log.layer("engine", 1, "cancel", "because=client")
                trace.finish("cancelled", "client", answer, thought_lines)
                self.send({"id": rid, "result": {"stopReason": "cancelled"}})
                return
            trace.finish("end_turn", "db-complete", answer, thought_lines)
            self.send({"id": rid, "result": {"stopReason": "end_turn"}})

    def run(self) -> None:
        self.log_stderr("mock ACP server ready")
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except Exception:
                self.log_stderr("invalid JSON-RPC line")
                continue
            self.handle(msg)


def run_mock_server() -> None:
    MockAcpServer().run()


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
        help="optional session cwd (default: sandbox dir; folderless sessions enabled)",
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
        command = [str(binary_path), "acp"]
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


if __name__ == "__main__":
    sys.exit(main())
