"""ACP JSON-RPC stdio client, turn tracking, and case assertion recorder."""

from __future__ import annotations

import json
import queue
import subprocess
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Optional

from .context import RunContext, TurnLogMeta, elapsed_ms
from .trace import TraceVerification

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
