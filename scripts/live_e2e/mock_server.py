"""Internal hermetic mock ACP server (self-test only; zero Gemini/Keychain/DB)."""

from __future__ import annotations

import datetime as dt
import json
import os
import re
import secrets
import sys
import threading
import time
from pathlib import Path
from typing import Any, Optional

from .context import atomic_write_text, now_iso
from .markdown import thought_lines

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
