"""Run context, constants, atomic I/O helpers, and TurnLog metadata parser."""

from __future__ import annotations

import datetime as dt
import json
import os
import re
import secrets
import sys
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Optional

from .markdown import detect_trace_base64_leaks

ROOT = Path(__file__).resolve().parent.parent.parent
ENTRYPOINT = ROOT / "scripts" / "test_acp_live.py"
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
