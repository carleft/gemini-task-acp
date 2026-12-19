#!/usr/bin/env python3
"""零依赖、只读的 ACP TurnLog 中文观测面板。"""

from __future__ import annotations

import argparse
import html
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
import webbrowser
from dataclasses import dataclass
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, unquote, urlparse


APP_TITLE = "ACP 调试观测面板"
REDACTED_TITLE = "[标题已脱敏]"
DEFAULT_LOG_DIR = Path.home() / ".config" / "gemini-task-acp"
DEFAULT_PROVIDER_LOG_DIR = Path.home() / ".t3" / "userdata" / "logs" / "provider"

STAMP_RE = re.compile(
    r"^(?P<iso>\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)"
    r"\s+\+(?P<elapsed>\d+)ms\s+(?P<kind>\S+)(?:\s+(?P<rest>.*))?$"
)
KV_RE = re.compile(r"(?<![A-Za-z0-9_.-])([A-Za-z_][A-Za-z0-9_.-]*)=")


@dataclass
class InspectorConfig:
    log_dir: Path
    show_titles: bool = False
    t3_logs: bool = True
    provider_log_dir: Path = DEFAULT_PROVIDER_LOG_DIR


def now_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def parse_iso_epoch(value: str) -> float | None:
    if not value:
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except Exception:
        return None


def fmt_duration(ms: int | float | None) -> str:
    if ms is None:
        return "-"
    ms = max(0, int(round(float(ms))))
    if ms < 1000:
        return f"{ms}ms"
    return f"{ms / 1000:.1f} 秒"


def fmt_elapsed(ms: int | float | None) -> str:
    if ms is None:
        return "?"
    ms = max(0, int(round(float(ms))))
    return f"+{ms / 1000:.1f}s"


def as_int(value: Any, default: int | None = None) -> int | None:
    try:
        return int(str(value).strip())
    except Exception:
        return default


def parse_kv(text: str) -> dict[str, str]:
    matches = list(KV_RE.finditer(text or ""))
    result: dict[str, str] = {}
    for index, match in enumerate(matches):
        key = match.group(1)
        start = match.end()
        end = matches[index + 1].start() if index + 1 < len(matches) else len(text)
        value = text[start:end].strip()
        if value != "":
            result[key] = value
    return result


def parse_obs_rest(rest: str) -> dict[str, Any]:
    outer_part = rest or ""
    db_part = ""
    error_part = ""
    if " db=" in outer_part:
        outer_part, tail = outer_part.split(" db=", 1)
        if " error=" in tail:
            db_part, error_part = tail.split(" error=", 1)
        else:
            db_part = tail
    elif " error=" in outer_part:
        outer_part, error_part = outer_part.split(" error=", 1)

    outer = parse_kv(outer_part)
    db = parse_kv(db_part)
    merged = dict(outer)
    for key, value in db.items():
        merged.setdefault(key, value)
    if error_part:
        merged["error"] = error_part.strip()
    merged["_outer"] = outer
    merged["_db"] = db
    return merged


def parse_rename_rest(rest: str) -> dict[str, str]:
    fields: dict[str, str] = {}
    action_match = re.match(r"^(applied|skipped)\b(.*)$", rest or "")
    if not action_match:
        return fields
    fields["action"] = action_match.group(1)
    tail = action_match.group(2).strip()
    chat_match = re.search(r"(?:^|\s)chat=(\S+)", tail)
    if chat_match:
        fields["chat"] = chat_match.group(1)
    source_match = re.search(r"(?:^|\s)source=(\S+)\s*$", tail)
    if source_match:
        fields["source"] = source_match.group(1)
    reason_match = re.search(r"(?:^|\s)reason=(\S+)", tail)
    if reason_match:
        fields["reason"] = reason_match.group(1)
    if " title=" in tail:
        start = tail.find(" title=") + len(" title=")
        source_pos = tail.rfind(" source=")
        end = source_pos if source_pos >= start else len(tail)
        fields["title"] = tail[start:end]
    return fields


def parse_line(line: str, line_no: int = 0) -> dict[str, Any] | None:
    raw = line.rstrip("\r\n")
    if not raw.strip():
        return None
    stamped = STAMP_RE.match(raw)
    if stamped:
        iso = stamped.group("iso") or ""
        elapsed = int(stamped.group("elapsed") or 0)
        kind = stamped.group("kind") or ""
        rest = stamped.group("rest") or ""
    else:
        iso = ""
        elapsed = 0
        parts = raw.strip().split(None, 1)
        kind = parts[0] if parts else ""
        rest = parts[1] if len(parts) > 1 else ""
    event: dict[str, Any] = {
        "line_no": line_no,
        "raw": raw,
        "iso": iso,
        "elapsed_ms": elapsed,
        "kind": kind,
        "rest": rest,
        "fields": {},
        "obs": None,
    }
    if kind == "obs":
        event["obs"] = parse_obs_rest(rest)
    elif kind.startswith("stopReason="):
        if " obs " in rest:
            prefix, obs_rest = rest.split(" obs ", 1)
            event["fields"] = parse_kv(prefix)
            event["obs"] = parse_obs_rest(obs_rest)
        else:
            event["fields"] = parse_kv(rest)
    elif kind == "rename":
        event["fields"] = parse_rename_rest(rest)
    else:
        event["fields"] = parse_kv(rest)
    return event


def redact_title_in_text(text: str) -> str:
    if " title=" not in text:
        return text
    start = text.find(" title=") + len(" title=")
    end = text.rfind(" source=")
    if end < start:
        end = len(text)
    return text[:start] + REDACTED_TITLE + text[end:]


def redact_title_line(line: str) -> str:
    if "rename" not in line or " title=" not in line:
        return line
    return redact_title_in_text(line)


def follow_should_reset_offset(
    previous_id: tuple[int, int] | None,
    current_id: tuple[int, int],
    offset: int,
    size: int,
) -> bool:
    if previous_id is not None and previous_id != current_id:
        return True
    return size < offset


def event_raw(event: dict[str, Any], show_titles: bool) -> str:
    raw = event.get("raw", "")
    if not show_titles and event.get("kind") == "rename" and " title=" in raw:
        return redact_title_line(raw)
    return raw


SRC_CN = {
    "db": "DB（解密读取）",
    "ax": "AX（界面读取）",
    "-": "未知",
    "": "未知",
}

COMP_CN = {
    "streaming": "流式中",
    "complete": "已完成",
    "stopped": "已停止",
    "unknown": "未知",
    "partial": "部分（流式中）",
    "unspecified": "未指定",
    "-": "未知",
}

GOAL_CN = {
    "running": "运行中",
    "done": "已完成",
    "blocked": "受阻",
    "failed": "失败",
    "unspecified": "未指定",
    "-": "无",
}

STOP_REASON_CN = {
    "end_turn": "正常结束",
    "cancelled": "已取消",
    "failure": "失败",
    "max_tokens": "达到长度上限",
    "max_turn_requests": "达到请求上限",
    "refusal": "模型拒绝",
    "timeout": "超时",
    "": "未知",
}

BECAUSE_CN = {
    "db-complete": "DB 已完成",
    "copy-settled": "复制按钮稳定",
    "reflow": "正文重排",
    "timeout": "等待超时",
    "cancelled": "已取消",
    "client": "客户端取消",
    "permission": "权限流程",
    "error": "错误",
    "send_prompt": "发送提示词失败",
    "stop_gone": "停止按钮消失",
    "calm": "输出平稳",
    "unchanged": "标题未变化",
    "stale": "标题已过期",
    "": "未知",
}

DIFF_KIND_CN = {
    "hold": "暂缓发送",
    "glitch": "忽略异常回退",
    "reflow": "正文重排",
    "holdback_flush": "刷新尾部保留",
}

RENAME_SOURCE_CN = {
    "t3": "T3",
    "protocol": "协议",
    "prompt": "提示词",
    "manual": "手动",
    "": "未知",
}

ROLE_CN = {
    "0": "未指定",
    "1": "用户",
    "2": "助手",
    "3": "系统",
    "6": "上下文",
    "7": "配置",
    "9": "错误",
}

SEGMENT_CN = {
    "0": "未指定",
    "1": "部分",
    "2": "最终",
}

ABORT_CN = {
    "0": "未指定",
    "1": "用户中止",
    "2": "远程工具会话失败",
    "3": "响应失败",
    "4": "拆除时取消",
    "5": "服务端响应中止",
}


def src_cn(value: Any) -> str:
    return SRC_CN.get(str(value or ""), str(value))


def comp_cn(value: Any) -> str:
    return COMP_CN.get(str(value or ""), str(value))


def goal_cn(value: Any) -> str:
    return GOAL_CN.get(str(value or ""), str(value))


def stop_reason_cn(value: Any) -> str:
    return STOP_REASON_CN.get(str(value or ""), str(value))


def because_cn(value: Any) -> str:
    return BECAUSE_CN.get(str(value or ""), str(value))


def deliv_cn(value: Any) -> str:
    text = str(value or "").strip()
    if text in ("", "-"):
        return "未知"
    match = re.match(r"delivered\(index:(\d+)\)$", text)
    if match:
        return f"已投递（索引 {match.group(1)}）"
    match = re.match(r"pending\(retry:(\d+)\)$", text)
    if match:
        return f"待投递（重试 {match.group(1)}）"
    if text.startswith("failed("):
        return f"投递失败（{text}）"
    if text == "unspecified":
        return "未指定"
    return text


def parse_proto_varints(value: str) -> list[tuple[str, str]]:
    result: list[tuple[str, str]] = []
    for part in str(value or "").split(","):
        part = part.strip()
        if not part or ":" not in part:
            continue
        field, raw_value = part.split(":", 1)
        result.append((field.strip(), raw_value.strip()))
    return result


def proto_summary(value: str) -> tuple[str, list[str], list[str]]:
    parts: list[str] = []
    decoded: list[str] = []
    undecoded: list[str] = []
    for field, raw_value in parse_proto_varints(value):
        if field == "2":
            meaning = "助手" if raw_value == "2" else raw_value
            text = f"发送者={raw_value}（{meaning}）"
            parts.append(text)
            decoded.append(text)
        elif field == "10":
            text = f"角色={ROLE_CN.get(raw_value, raw_value)}"
            parts.append(text)
            decoded.append(text)
        elif field == "16":
            text = f"片段类型={SEGMENT_CN.get(raw_value, raw_value)}"
            parts.append(text)
            decoded.append(text)
        elif field == "29":
            text = f"手动中止标记={'是' if raw_value not in ('0', '') else '否'}"
            parts.append(text)
            decoded.append(text)
        elif field == "32":
            completeness = {"0": "未指定", "1": "流式中", "2": "已完成"}.get(
                raw_value, raw_value
            )
            text = f"完整度={completeness}"
            parts.append(text)
            decoded.append(text)
        elif field == "41":
            text = f"中止原因={ABORT_CN.get(raw_value, raw_value)}"
            parts.append(text)
            decoded.append(text)
        else:
            text = f"未解码字段 f{field}={raw_value}"
            parts.append(text)
            undecoded.append(f"f{field}")
    return "、".join(parts), decoded, undecoded


def obs_summary(obs: dict[str, Any]) -> str:
    parts = [
        f"来源 {src_cn(obs.get('src'))}",
        f"停止按钮={'可见' if str(obs.get('stop')) == '1' else '不可见'}",
        f"完整度 {comp_cn(obs.get('comp'))}",
        f"信号 {comp_cn(obs.get('signal'))}",
        f"投递 {deliv_cn(obs.get('deliv'))}",
        f"目标 {goal_cn(obs.get('goal'))}",
    ]
    if obs.get("rows") not in (None, ""):
        parts.append(f"行数 {obs.get('rows')}")
    if obs.get("act") not in (None, ""):
        parts.append(f"活动块 act={obs.get('act')}")
    if obs.get("answerLen") is not None:
        parts.append(
            f"正文 {obs.get('answerLen')} 字，已发 {obs.get('emittedLen', '-')}/"
            f"权威 {obs.get('authLen', '-')}（暂留 {obs.get('held', '-')}）"
        )
    if obs.get("thLen") is not None:
        parts.append(f"思考 {obs.get('thLen')} 字")
    if str(obs.get("wait")) == "1":
        parts.append("等待用户输入")
    if obs.get("card") not in (None, "", "-"):
        parts.append(f"审批卡 {obs.get('card')}")
    if obs.get("consent") not in (None, "", "0"):
        parts.append(f"授权块 {obs.get('consent')}")
    if obs.get("elicit") not in (None, "", "0"):
        parts.append(f"追问块 {obs.get('elicit')}")
    if obs.get("lw") is not None:
        parts.append(f"轻量AX={'是' if str(obs.get('lw')) == '1' else '否'}")
    if obs.get("opt") not in (None, "", "-"):
        parts.append(f"opt={obs.get('opt')}")
    if obs.get("pk") not in (None, "", "-"):
        parts.append(f"pk={obs.get('pk')}")
    if obs.get("v"):
        proto_text, _, _ = proto_summary(str(obs.get("v")))
        if proto_text:
            parts.append(f"protobuf：{proto_text}")
    if obs.get("error"):
        parts.append(f"错误：{obs.get('error')}")
    return "；".join(parts)


def translate_event(event: dict[str, Any], show_titles: bool = False) -> str:
    kind = event.get("kind", "")
    fields = event.get("fields", {})
    obs = event.get("obs")
    if kind == "begin":
        return (
            f"开始回合：sessionId={fields.get('sessionId', '-')}，"
            f"chatUUID={fields.get('chatUUID', '-') or '（待定）'}，"
            f"提示词 {fields.get('promptLen', '-')} 字，"
            f"回复源 {fields.get('replySource', '-')}，"
            f"尾部保留 {fields.get('tailHoldback', '-')} 字，"
            f"DB 静默 {fields.get('dbSettle', '-')}s / "
            f"完成静默 {fields.get('dbCompleteSettle', '-')}s，"
            f"DB 思考={'开' if fields.get('dbThoughts') == '1' else '关'}"
        )
    if kind == "send_prompt":
        elapsed = as_int(fields.get("elapsedMs"), event.get("elapsed_ms", 0))
        if fields.get("ok") == "1":
            return f"已发送提示词到 Gemini，耗时 {fmt_duration(elapsed)}"
        return f"发送提示词失败，耗时 {fmt_duration(elapsed)}：{fields.get('err', '未知错误')}"
    if kind == "baseline":
        valid = {"1": "有效", "0": "无效", "-": "未就绪"}.get(
            str(fields.get("dbValid", "-")), str(fields.get("dbValid", "-"))
        )
        return (
            f"建立基线：会话 {fields.get('chatUUID', '-')}，"
            f"DB {valid}，DB 索引 {fields.get('dbIdx', '-')}，"
            f"主键 {fields.get('dbPK', '-')}，AX 行数 {fields.get('axCount', '-')}"
        )
    if kind == "obs":
        return f"读取状态：{obs_summary(obs or {})}"
    if kind == "emit_thought":
        return (
            f"向 T3 发送思考块 #{fields.get('chunkIdx', '-')}："
            f"{fields.get('chunkLen', '-')} 字（累计 {fields.get('totalThought', '-')} 字）"
        )
    if kind == "emit_answer":
        reflow = "是" if fields.get("reflow") == "1" else "否"
        return (
            f"向 T3 发送正文块 #{fields.get('chunkIdx', '-')}："
            f"{fields.get('chunkLen', '-')} 字（累计已发 {fields.get('totalEmitted', '-')} / "
            f"权威 {fields.get('authLen', '-')} 字，暂留 {fields.get('held', '-')} 字，"
            f"重排={reflow}）"
        )
    if kind == "diff_event":
        diff_kind = fields.get("kind", "")
        label = DIFF_KIND_CN.get(diff_kind, diff_kind or "未知")
        if diff_kind == "holdback_flush":
            return (
                f"{label}：释放 {fields.get('flushedChars', '-')} 字"
                f"（原因：{because_cn(fields.get('reason'))}）"
            )
        if diff_kind == "reflow":
            return (
                f"{label}：共享前缀 {fields.get('shared', '-')} 字，"
                f"当前长度 {fields.get('curLen', '-')}"
            )
        if diff_kind == "hold":
            return (
                f"{label}：共享前缀 {fields.get('shared', '-')} 字，"
                f"已发 {fields.get('prevEmitted', '-')} 字，当前 {fields.get('curLen', '-')} 字"
            )
        if diff_kind == "glitch":
            return (
                f"{label}：当前 {fields.get('curLen', '-')} 字，"
                f"已发 {fields.get('emittedLen', '-')} / 权威 {fields.get('authLen', '-')}"
            )
        return f"{label}：{event.get('rest', '')}"
    if kind == "permission_req":
        return (
            f"请求用户授权：{fields.get('kind', fields.get('session/request_permission', '-'))}，"
            f"选项数 {fields.get('optionCount', '-')}"
        )
    if kind == "permission_res":
        decision = {
            "allow": "允许",
            "reject": "拒绝",
            "cancelled": "取消",
        }.get(str(fields.get("decision", "")), str(fields.get("decision", "-")))
        return (
            f"授权结果：类型 {fields.get('kind', '-')}，选项数 {fields.get('optionCount', '-')}，"
            f"决策 {decision}，耗时 {fmt_duration(as_int(fields.get('elapsedMs'), 0))}"
        )
    if kind == "approval":
        return f"发现待处理审批：类型 {fields.get('kind', '-')}"
    if kind == "click":
        decision = "允许" if fields.get("decision") == "allow" else "拒绝"
        result = "成功" if str(fields.get("result", "")).lower() in ("1", "true", "yes") else "未成功"
        return f"点击审批按钮：{decision}，结果 {result}"
    if kind == "cancel":
        return f"取消回合：原因 {because_cn(fields.get('because'))}"
    if kind == "confirm_read":
        return (
            f"确认读取：来源 {'DB' if fields.get('fromDB') == '1' else 'AX'}，"
            f"完整度 {comp_cn(fields.get('comp'))}，正文 {fields.get('answerLen', '-')} 字，"
            f"已发 {fields.get('emittedLen', '-')} / 权威 {fields.get('authLen', '-')}，"
            f"重排={'是' if fields.get('reflowed') == '1' else '否'}"
        )
    if kind.startswith("stopReason="):
        stop_reason = kind.split("=", 1)[1]
        text = (
            f"结束信号：{stop_reason_cn(stop_reason)}（{stop_reason}），"
            f"原因 {because_cn(fields.get('because'))}"
        )
        if obs:
            text += f"；{obs_summary(obs)}"
        return text
    if kind == "end":
        return (
            f"回合结束：{stop_reason_cn(fields.get('stopReason'))}"
            f"（{fields.get('stopReason', '-')}），原因 {because_cn(fields.get('because'))}，"
            f"总耗时 {fmt_duration(as_int(fields.get('elapsedMs'), event.get('elapsed_ms', 0)))}，"
            f"轮询 {fields.get('polls', '-')} 次，正文块 {fields.get('answerChunks', '-')} / "
            f"思考块 {fields.get('thoughtChunks', '-')}，重排 {fields.get('reflows', '-')}，"
            f"已发 {fields.get('emittedLen', '-')} / 权威 {fields.get('authLen', '-')} 字，"
            f"来源 {src_cn(fields.get('src'))}"
        )
    if kind == "rename":
        action = fields.get("action", "")
        if action == "applied":
            title = fields.get("title", "") if show_titles else REDACTED_TITLE
            return (
                f"应用标题：{title}（来源：{RENAME_SOURCE_CN.get(fields.get('source', ''), fields.get('source', '-'))}）"
            )
        if action == "skipped":
            reason = fields.get("reason", "-")
            reason_cn = {"unchanged": "标题未变化", "stale": "标题已过期"}.get(reason, reason)
            return f"跳过标题同步：{reason_cn}"
        rest = str(event.get("rest", ""))
        if not show_titles and " title=" in rest:
            rest = redact_title_in_text(rest)
        return f"标题事件：{rest}"
    if kind == "reconcile_pending":
        return (
            f"等待尾部对账：已发 {fields.get('emittedLen', '-')} / "
            f"权威 {fields.get('authLen', '-')} 字"
        )
    return f"未知事件 {kind}：{event.get('rest', '')}"


def fold_key(obs: dict[str, Any]) -> tuple[Any, ...]:
    keys = (
        "src",
        "lw",
        "stop",
        "comp",
        "signal",
        "goal",
        "rows",
        "act",
        "answerLen",
        "emittedLen",
        "held",
        "thLen",
        "wait",
        "card",
        "consent",
        "elicit",
        "v",
        "opt",
    )
    return tuple(str(obs.get(key, "")) for key in keys)


def build_timeline(
    events: list[dict[str, Any]], show_titles: bool
) -> list[dict[str, Any]]:
    timeline: list[dict[str, Any]] = []
    index = 0
    while index < len(events):
        event = events[index]
        if event.get("kind") != "obs":
            timeline.append(
                {
                    "type": "event",
                    "kind": event.get("kind", ""),
                    "elapsed_ms": event.get("elapsed_ms", 0),
                    "iso": event.get("iso", ""),
                    "summary": translate_event(event, show_titles),
                    "raw": event_raw(event, show_titles),
                }
            )
            index += 1
            continue
        key = fold_key(event.get("obs") or {})
        end = index + 1
        while (
            end < len(events)
            and events[end].get("kind") == "obs"
            and fold_key(events[end].get("obs") or {}) == key
        ):
            end += 1
        group = events[index:end]
        if len(group) >= 2:
            start_ms = group[0].get("elapsed_ms", 0)
            end_ms = group[-1].get("elapsed_ms", start_ms)
            duration_ms = max(0, int(end_ms) - int(start_ms))
            timeline.append(
                {
                    "type": "heartbeat",
                    "count": len(group),
                    "elapsed_ms": start_ms,
                    "end_elapsed_ms": end_ms,
                    "duration_ms": duration_ms,
                    "summary": (
                        f"持续轮询等待 {fmt_duration(duration_ms)}"
                        f"（共 {len(group)} 次心跳，状态无变化）"
                    ),
                    "raw_lines": [event_raw(item, show_titles) for item in group],
                }
            )
        else:
            timeline.append(
                {
                    "type": "event",
                    "kind": "obs",
                    "elapsed_ms": event.get("elapsed_ms", 0),
                    "iso": event.get("iso", ""),
                    "summary": translate_event(event, show_titles),
                    "raw": event_raw(event, show_titles),
                }
            )
        index = end
    return timeline


def build_phases(
    end_ms: int,
    send_ms: int | None,
    send_end_ms: int | None,
    first_response_ms: int | None,
    first_answer_ms: int | None,
    last_answer_ms: int | None,
) -> list[dict[str, Any]]:
    send_dur = send_ms if send_ms is not None else (send_end_ms or 0)
    wait_end = first_response_ms if first_response_ms is not None else end_ms
    think_end = first_answer_ms if first_answer_ms is not None else end_ms
    stream_end = last_answer_ms if last_answer_ms is not None else think_end
    boundaries = [
        max(0, min(int(send_dur), end_ms)),
        max(0, min(int(wait_end), end_ms)),
        max(0, min(int(think_end), end_ms)),
        max(0, min(int(stream_end), end_ms)),
        max(0, int(end_ms)),
    ]
    labels = [
        ("send", "发送提示词到 Gemini", "#6366f1"),
        ("wait", "等待首个响应", "#06b6d4"),
        ("think", "思考与内部工具执行", "#a855f7"),
        ("stream", "流式正文输出", "#22c55e"),
        ("finish", "收尾与完成确认", "#f59e0b"),
    ]
    phases: list[dict[str, Any]] = []
    cursor = 0
    for index, (key, label, color) in enumerate(labels):
        boundary = max(cursor, boundaries[index])
        phases.append(
            {
                "key": key,
                "label": label,
                "start_ms": cursor,
                "end_ms": boundary,
                "duration_ms": boundary - cursor,
                "color": color,
            }
        )
        cursor = boundary
    return phases


def find_max_silent_gap(
    obs_events: list[dict[str, Any]],
    emit_events: list[dict[str, Any]],
    send_ms: int | None,
    end_ms: int,
) -> dict[str, Any]:
    emit_times = sorted({int(item.get("elapsed_ms", 0)) for item in emit_events})
    boundaries = sorted({0 if send_ms is None else max(0, int(send_ms)), *emit_times, end_ms})
    best = {
        "maxSilentGapMs": 0,
        "maxSilentGapStartMs": None,
        "maxSilentGapEndMs": None,
        "maxSilentGapActIncreased": False,
        "maxSilentGapActFrom": None,
        "maxSilentGapActTo": None,
    }
    for left, right in zip(boundaries, boundaries[1:]):
        if right <= left:
            continue
        window = [
            item.get("obs") or {}
            for item in obs_events
            if left <= int(item.get("elapsed_ms", 0)) <= right
            and str((item.get("obs") or {}).get("stop")) == "1"
        ]
        if not window:
            continue
        acts = [
            as_int(item.get("act"))
            for item in window
            if as_int(item.get("act")) is not None
        ]
        act_from = acts[0] if acts else None
        act_to = max(acts) if acts else None
        increased = act_from is not None and act_to is not None and act_to > act_from
        gap = right - left
        if gap > best["maxSilentGapMs"]:
            best = {
                "maxSilentGapMs": gap,
                "maxSilentGapStartMs": left,
                "maxSilentGapEndMs": right,
                "maxSilentGapActIncreased": increased,
                "maxSilentGapActFrom": act_from,
                "maxSilentGapActTo": act_to,
            }
    return best


def classify_test_traffic(
    chat_uuid: str,
    session_id: str,
    src: str,
    elapsed_ms: int,
    prompt_len: int | None,
) -> tuple[bool, list[str]]:
    reasons: list[str] = []
    chat = (chat_uuid or "").lower()
    session = (session_id or "").lower()
    if chat.startswith(("chat-", "test-", "mock-", "fixture-", "unit-")):
        reasons.append(f"chatUUID 为合成前缀（{chat_uuid}）")
    if (
        session.startswith("sess-")
        and src == "ax"
        and elapsed_ms < 5000
        and (prompt_len is None or prompt_len <= 500)
    ):
        reasons.append("sess- 会话配短时 AX 回合")
    return bool(reasons), reasons


def build_diagnostics(turn: dict[str, Any]) -> list[dict[str, str]]:
    diagnostics: list[dict[str, str]] = []
    send_ms = turn.get("send_ms")
    if send_ms is not None and send_ms >= 3000:
        diagnostics.append(
            {
                "severity": "warn",
                "title": "发送提示词偏慢",
                "detail": f"send_prompt 耗时 {fmt_duration(send_ms)}（阈值 3000ms）。",
            }
        )
    else:
        diagnostics.append(
            {
                "severity": "ok",
                "title": "提示词发送速度正常",
                "detail": f"send_prompt 耗时 {fmt_duration(send_ms)}。",
            }
        )

    max_gap = turn.get("maxSilentGapMs", 0)
    if max_gap >= 5000:
        if turn.get("maxSilentGapActIncreased"):
            detail = (
                f"最长静默 {fmt_duration(max_gap)}（+{turn.get('maxSilentGapStartMs', 0)}ms → "
                f"+{turn.get('maxSilentGapEndMs', 0)}ms），期间 act "
                f"{turn.get('maxSilentGapActFrom', '-')} → {turn.get('maxSilentGapActTo', '-')}，"
                "疑似内部工具活动未转发。"
            )
            title = "长时间静默且活动块增长"
        else:
            detail = (
                f"最长静默 {fmt_duration(max_gap)}（+{turn.get('maxSilentGapStartMs', 0)}ms → "
                f"+{turn.get('maxSilentGapEndMs', 0)}ms），期间没有新的思考/正文块。"
            )
            title = "长时间静默等待"
        diagnostics.append({"severity": "warn", "title": title, "detail": detail})
    else:
        diagnostics.append(
            {
                "severity": "ok",
                "title": "流式输出间隔正常",
                "detail": f"最长静默 {fmt_duration(max_gap)}（阈值 5000ms）。",
            }
        )

    undecoded = turn.get("read", {}).get("undecoded_fields", [])
    if undecoded:
        diagnostics.append(
            {
                "severity": "warn",
                "title": "存在未解码的 Protobuf 字段",
                "detail": "检测到 " + "、".join(undecoded) + "，目前只保留原始 varint，未转发给 T3。",
            }
        )
    else:
        diagnostics.append(
            {
                "severity": "ok",
                "title": "Protobuf 顶层字段均已识别",
                "detail": "未发现额外的未解码字段。",
            }
        )

    emitted = turn.get("final_emitted_len")
    auth = turn.get("final_auth_len")
    if emitted is not None and auth is not None and emitted != auth:
        diagnostics.append(
            {
                "severity": "warn",
                "title": "输出长度不一致（可能截断）",
                "detail": f"已发 {emitted} 字，权威 {auth} 字，差值 {auth - emitted} 字。",
            }
        )
    elif emitted is not None and auth is not None:
        diagnostics.append(
            {
                "severity": "ok",
                "title": "输出长度一致",
                "detail": f"已发 {emitted} 字，权威 {auth} 字。",
            }
        )

    reflows = turn.get("reflows", 0)
    if reflows > 0:
        diagnostics.append(
            {
                "severity": "info",
                "title": "发生过正文重排",
                "detail": f"共检测到 {reflows} 次重排，T3 侧可能看到片段回退或重组。",
            }
        )
    else:
        diagnostics.append(
            {
                "severity": "ok",
                "title": "未发生正文重排",
                "detail": "流式输出保持单调追加。",
            }
        )

    if turn.get("src") == "ax":
        diagnostics.append(
            {
                "severity": "warn",
                "title": "回退到 AX 读取",
                "detail": "本回合没有使用 DB 解密路径，正文与思考依赖界面提取，结构化信息更少。",
            }
        )
    else:
        diagnostics.append(
            {
                "severity": "ok",
                "title": "使用 DB 解密读取",
                "detail": "本回合主路径为 DB 解密读取。",
            }
        )

    if turn.get("lw_last") == 1:
        diagnostics.append(
            {
                "severity": "info",
                "title": "已启用轻量 AX 加速",
                "detail": "检测到 lw=1：后续 AX 轮询跳过正文解析，仅保留控制面状态。",
            }
        )
    else:
        diagnostics.append(
            {
                "severity": "ok",
                "title": "未启用轻量 AX 加速",
                "detail": "本回合未观察到 lw=1。",
            }
        )

    if turn.get("in_progress"):
        diagnostics.append(
            {
                "severity": "info",
                "title": "回合仍在进行中",
                "detail": "日志中尚无 end 事件，当前展示的是实时中间状态。",
            }
        )
    elif turn.get("stop_reason") == "failure":
        diagnostics.append(
            {
                "severity": "error",
                "title": "回合失败结束",
                "detail": f"stopReason=failure，原因 {because_cn(turn.get('because'))}。",
            }
        )
    elif turn.get("stop_reason") == "cancelled":
        diagnostics.append(
            {
                "severity": "info",
                "title": "回合被取消",
                "detail": f"stopReason=cancelled，原因 {because_cn(turn.get('because'))}。",
            }
        )
    else:
        diagnostics.append(
            {
                "severity": "ok",
                "title": "回合正常结束",
                "detail": f"stopReason={turn.get('stop_reason', '-')}，原因 {because_cn(turn.get('because'))}。",
            }
        )
    return diagnostics


def _read_provider_records(
    provider_dir: Path, center_epoch: float
) -> list[dict[str, Any]]:
    if not provider_dir.is_dir():
        return []
    candidates: list[tuple[float, Path]] = []
    try:
        for path in provider_dir.glob("events.*.log"):
            try:
                stat = path.stat()
            except OSError:
                continue
            delta = abs(stat.st_mtime - center_epoch)
            if delta <= 2 * 86400:
                candidates.append((delta, path))
    except OSError:
        return []
    candidates.sort(key=lambda item: item[0])
    records: list[dict[str, Any]] = []
    for _, path in candidates[:24]:
        try:
            if path.stat().st_size > 32 * 1024 * 1024:
                continue
            with path.open("r", encoding="utf-8", errors="replace") as handle:
                for line in handle:
                    if "acpRegistry" not in line or '"kind":"request"' not in line:
                        continue
                    brace = line.find("{")
                    if brace < 0:
                        continue
                    try:
                        payload = json.loads(line[brace:])
                    except Exception:
                        continue
                    event = payload.get("event") or {}
                    request = event.get("payload") or {}
                    if event.get("provider") != "acpRegistry" or event.get("kind") != "request":
                        continue
                    timestamp = event.get("createdAt") or payload.get("observedAt") or ""
                    epoch = parse_iso_epoch(str(timestamp))
                    if epoch is None:
                        continue
                    records.append(
                        {
                            "ts": epoch,
                            "iso": str(timestamp),
                            "method": str(request.get("method") or ""),
                            "status": str(request.get("status") or ""),
                            "thread_id": str(event.get("threadId") or ""),
                        }
                    )
        except (OSError, ValueError):
            continue
    records.sort(key=lambda item: item["ts"])
    return records


def correlate_t3(
    started_at: str,
    provider_dir: Path,
    enabled: bool,
) -> list[dict[str, Any]]:
    if not enabled:
        return []
    center = parse_iso_epoch(started_at)
    if center is None:
        return []
    try:
        records = _read_provider_records(provider_dir, center)
    except Exception:
        return []
    method_cn = {
        "initialize": "初始化连接",
        "session/new": "新建会话",
        "session/resume": "恢复会话",
        "session/prompt": "发送提示词",
        "session/cancel": "取消回合",
        "session/load": "加载会话",
        "authenticate": "认证",
    }
    status_cn = {"succeeded": "成功", "failed": "失败", "error": "失败", "started": "进行中"}
    results: list[dict[str, Any]] = []
    for start in records:
        if start["status"] != "started" or abs(start["ts"] - center) > 10:
            continue
        finish = None
        for candidate in records:
            if candidate["ts"] < start["ts"] - 0.001:
                continue
            if candidate["method"] != start["method"]:
                continue
            if start["thread_id"] and candidate["thread_id"] and candidate["thread_id"] != start["thread_id"]:
                continue
            if candidate["status"] != "started":
                finish = candidate
                break
        duration_ms = None
        if finish:
            duration_ms = max(0, int(round((finish["ts"] - start["ts"]) * 1000)))
        results.append(
            {
                "method": start["method"],
                "method_cn": method_cn.get(start["method"], start["method"]),
                "status": finish["status"] if finish else "pending",
                "status_cn": status_cn.get(finish["status"] if finish else "pending", "等待中"),
                "started_at": start["iso"],
                "finished_at": finish["iso"] if finish else None,
                "duration_ms": duration_ms,
                "duration_cn": fmt_duration(duration_ms) if duration_ms is not None else "进行中",
            }
        )
    return results


def analyze_turn(
    path: Path,
    turn_id: str | None = None,
    show_titles: bool = False,
    t3_logs: bool = False,
    provider_log_dir: Path = DEFAULT_PROVIDER_LOG_DIR,
) -> dict[str, Any]:
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        text = ""
    lines = text.splitlines()
    events: list[dict[str, Any]] = []
    for line_no, line in enumerate(lines, 1):
        event = parse_line(line, line_no)
        if event is not None:
            events.append(event)

    begin = next((event for event in events if event["kind"] == "begin"), None)
    end_event = next((event for event in reversed(events) if event["kind"] == "end"), None)
    stop_event = next(
        (event for event in reversed(events) if event["kind"].startswith("stopReason=")),
        None,
    )
    send_event = next((event for event in events if event["kind"] == "send_prompt"), None)
    obs_events = [event for event in events if event["kind"] == "obs"]
    emit_events = [
        event for event in events if event["kind"] in ("emit_thought", "emit_answer")
    ]
    thought_events = [event for event in events if event["kind"] == "emit_thought"]
    answer_events = [event for event in events if event["kind"] == "emit_answer"]
    diff_events = [event for event in events if event["kind"] == "diff_event"]
    permission_events = [event for event in events if event["kind"] == "permission_req"]

    begin_fields = begin.get("fields", {}) if begin else {}
    end_fields = end_event.get("fields", {}) if end_event else {}
    stop_fields = stop_event.get("fields", {}) if stop_event else {}
    send_fields = send_event.get("fields", {}) if send_event else {}

    session_id = str(begin_fields.get("sessionId", "") or "")
    chat_uuid = str(begin_fields.get("chatUUID", "") or "")
    for event in events:
        if event["kind"] == "baseline":
            candidate = event.get("fields", {}).get("chatUUID", "")
            if candidate:
                chat_uuid = str(candidate)
        if event["kind"] == "rename" and event.get("fields", {}).get("chat"):
            candidate = event["fields"]["chat"]
            if candidate:
                chat_uuid = str(candidate)
    prompt_len = as_int(begin_fields.get("promptLen"))
    tail_holdback = as_int(begin_fields.get("tailHoldback"), 24)

    started_at = (
        events[0].get("iso", "") if events and events[0].get("iso") else ""
    )
    if not started_at:
        try:
            started_at = datetime.fromtimestamp(
                path.stat().st_mtime, timezone.utc
            ).isoformat(timespec="milliseconds").replace("+00:00", "Z")
        except OSError:
            started_at = ""
    ended_at = (
        end_event.get("iso", "") if end_event and end_event.get("iso") else (
            events[-1].get("iso", "") if events else ""
        )
    )

    last_event_ms = int(events[-1].get("elapsed_ms", 0)) if events else 0
    end_ms = int(end_fields.get("elapsedMs", last_event_ms) or last_event_ms)
    elapsed_ms = int(end_fields.get("elapsedMs", end_ms) or end_ms)
    send_ms = (
        as_int(send_fields.get("elapsedMs"), send_event.get("elapsed_ms", 0))
        if send_event
        else None
    )
    send_end_ms = int(send_event.get("elapsed_ms", 0)) if send_event else None

    src = str(end_fields.get("src", "") or "")
    if not src and obs_events:
        src = str((obs_events[-1].get("obs") or {}).get("src", "") or "")
    stop_reason = str(end_fields.get("stopReason", "") or "")
    if not stop_reason and stop_event:
        stop_reason = stop_event["kind"].split("=", 1)[1]
    because = str(end_fields.get("because", "") or stop_fields.get("because", "") or "")
    if not because:
        for event in reversed(events):
            if event["kind"] == "cancel":
                because = str(event.get("fields", {}).get("because", "") or "")
                break

    is_test, test_reasons = classify_test_traffic(
        chat_uuid, session_id, src, elapsed_ms, prompt_len
    )
    in_progress = end_event is None

    act_values: list[str] = []
    lw_values: list[str] = []
    opt_values: list[int] = []
    last_obs: dict[str, Any] = {}
    for event in obs_events:
        obs = event.get("obs") or {}
        if obs:
            last_obs = obs
        act = obs.get("act")
        if act not in (None, "", "-"):
            act_text = str(act)
            if not act_values or act_values[-1] != act_text:
                act_values.append(act_text)
        lw = obs.get("lw")
        if lw not in (None, ""):
            lw_text = str(lw)
            if not lw_values or lw_values[-1] != lw_text:
                lw_values.append(lw_text)
        opt = as_int(obs.get("opt"))
        if opt is not None:
            opt_values.append(opt)

    baseline_fields = next(
        (event.get("fields", {}) for event in events if event["kind"] == "baseline"),
        {},
    )
    pk = str(last_obs.get("pk", "") or baseline_fields.get("dbPK", "") or "-")
    rows = str(last_obs.get("rows", "") or baseline_fields.get("axCount", "") or "-")
    opt_range = "-"
    if opt_values:
        low, high = min(opt_values), max(opt_values)
        opt_range = str(low) if low == high else f"{low} → {high}"
    lw_transition = "-"
    if lw_values:
        lw_transition = lw_values[0] if len(lw_values) == 1 else f"{lw_values[0]} → {lw_values[-1]}"

    v_value = str(last_obs.get("v", "") or "")
    proto_text, proto_decoded, undecoded_fields = proto_summary(v_value)
    undecoded_display = [
        f"f{field.lstrip('f')}"
        for field in undecoded_fields
    ]

    thought_chars = sum(as_int(event.get("fields", {}).get("chunkLen"), 0) or 0 for event in thought_events)
    answer_chars = sum(as_int(event.get("fields", {}).get("chunkLen"), 0) or 0 for event in answer_events)
    flush_events = [
        event for event in diff_events if event.get("fields", {}).get("kind") == "holdback_flush"
    ]
    flush_chars = sum(as_int(event.get("fields", {}).get("flushedChars"), 0) or 0 for event in flush_events)
    reflow_events = [
        event for event in diff_events if event.get("fields", {}).get("kind") == "reflow"
    ]
    reflows = as_int(end_fields.get("reflows"), len(reflow_events)) or 0

    final_emitted = as_int(end_fields.get("emittedLen"))
    final_auth = as_int(end_fields.get("authLen"))
    if final_emitted is None and last_obs:
        final_emitted = as_int(last_obs.get("emittedLen"))
    if final_auth is None and last_obs:
        final_auth = as_int(last_obs.get("authLen"))

    first_response_ms = None
    if emit_events:
        first_response_ms = min(int(event.get("elapsed_ms", 0)) for event in emit_events)
    else:
        for event in obs_events:
            obs = event.get("obs") or {}
            if (as_int(obs.get("answerLen"), 0) or 0) > 0 or (as_int(obs.get("thLen"), 0) or 0) > 0:
                first_response_ms = int(event.get("elapsed_ms", 0))
                break
    first_answer_ms = (
        min(int(event.get("elapsed_ms", 0)) for event in answer_events)
        if answer_events
        else None
    )
    last_answer_ms = (
        max(int(event.get("elapsed_ms", 0)) for event in answer_events)
        if answer_events
        else None
    )
    phases = build_phases(
        end_ms,
        send_ms,
        send_end_ms,
        first_response_ms,
        first_answer_ms,
        last_answer_ms,
    )
    silent = find_max_silent_gap(obs_events, emit_events, send_ms, end_ms)

    read_info = {
        "mode": src_cn(src),
        "session_id": session_id,
        "chat_uuid": chat_uuid,
        "pk": pk,
        "opt_range": opt_range,
        "rows": rows,
        "observations": len(obs_events),
        "act_progression": " → ".join(act_values) if act_values else "-",
        "comp": comp_cn(last_obs.get("comp", "-")),
        "goal": goal_cn(last_obs.get("goal", "-")),
        "deliv": deliv_cn(last_obs.get("deliv", "-")),
        "lw_transition": lw_transition,
        "wait": "是" if str(last_obs.get("wait")) == "1" else "否",
        "card": str(last_obs.get("card", "-") or "-"),
        "consent": str(last_obs.get("consent", "0") or "0"),
        "elicit": str(last_obs.get("elicit", "0") or "0"),
        "proto_decoded": proto_decoded,
        "proto_text": proto_text,
        "undecoded_fields": undecoded_display,
    }
    read_info["summary"] = (
        f"来源 {read_info['mode']}；pk={pk}；opt {opt_range}；rows={rows}；"
        f"act {read_info['act_progression']}；完整度 {read_info['comp']}；"
        f"目标 {read_info['goal']}；投递 {read_info['deliv']}；"
        f"轻量AX {lw_transition}；等待输入 {read_info['wait']}；"
        f"审批卡 {read_info['card']}；未解码字段 "
        f"{('、'.join(undecoded_display) if undecoded_display else '无')}"
    )

    sent_info = {
        "agent_thought_chunks": len(thought_events),
        "agent_thought_chars": thought_chars,
        "agent_message_chunks": len(answer_events),
        "agent_message_chars": answer_chars,
        "tail_holdback_flushed_count": len(flush_events),
        "tail_holdback_flushed_chars": flush_chars,
        "session_request_permission_count": len(permission_events),
        "stop_reason": stop_reason,
        "stop_reason_cn": stop_reason_cn(stop_reason),
    }
    sent_info["summary"] = (
        f"agent_thought_chunk {len(thought_events)} 块 / {thought_chars} 字；"
        f"agent_message_chunk {len(answer_events)} 块 / {answer_chars} 字；"
        f"tailHoldback 释放 {len(flush_events)} 次 / {flush_chars} 字；"
        f"session/request_permission {len(permission_events)} 次；"
        f"stopReason={stop_reason_cn(stop_reason)}（{stop_reason or '-'}）"
    )

    dropped: list[str] = [
        "tool_call / tool_call_update：当前 ACP 只转发思考块与正文块，不发送结构化工具调用。",
        "plan：未作为结构化 plan 更新转发。",
        "artifacts / attachments：当前链路未解码、未转发。",
    ]
    if undecoded_display:
        dropped.append(
            "未解码 Protobuf 字段："
            + "、".join(undecoded_display)
            + f"（原始值 {v_value or '-'}），未转发给 T3。"
        )
    if silent.get("maxSilentGapActIncreased"):
        dropped.append(
            f"静默工具活动窗口：{fmt_elapsed(silent.get('maxSilentGapStartMs'))} → "
            f"{fmt_elapsed(silent.get('maxSilentGapEndMs'))}，act "
            f"{silent.get('maxSilentGapActFrom')} → {silent.get('maxSilentGapActTo')}，"
            "期间没有新的思考/正文块。"
        )

    timeline = build_timeline(events, show_titles)
    raw_lines = [event_raw(event, show_titles) for event in events]

    result: dict[str, Any] = {
        "id": turn_id or path.stem,
        "file_name": path.name,
        "started_at": started_at,
        "ended_at": ended_at,
        "elapsed_ms": elapsed_ms,
        "duration_cn": fmt_duration(elapsed_ms),
        "turn_id": str(begin_fields.get("turnId", "") or (turn_id or path.stem)),
        "session_id": session_id,
        "chat_uuid": chat_uuid,
        "prompt_len": prompt_len,
        "reply_source": str(begin_fields.get("replySource", "") or ""),
        "tail_holdback": tail_holdback,
        "isTestTraffic": is_test,
        "testReasons": test_reasons,
        "in_progress": in_progress,
        "src": src,
        "src_cn": src_cn(src),
        "stop_reason": stop_reason,
        "stop_reason_cn": stop_reason_cn(stop_reason),
        "because": because,
        "because_cn": because_cn(because),
        "status": (
            "进行中"
            if in_progress
            else ("失败" if stop_reason == "failure" else ("已取消" if stop_reason == "cancelled" else "已完成"))
        ),
        "event_count": len(events),
        "obs_count": len(obs_events),
        "send_ms": send_ms,
        "send_end_ms": send_end_ms,
        "thought_chunks": len(thought_events),
        "thought_chars": thought_chars,
        "answer_chunks": len(answer_events),
        "answer_chars": answer_chars,
        "reflows": reflows,
        "final_emitted_len": final_emitted,
        "final_auth_len": final_auth,
        "lw_last": as_int(last_obs.get("lw")),
        "phases": phases,
        "read": read_info,
        "sent": sent_info,
        "dropped": dropped,
        "timeline": timeline,
        "raw_lines": raw_lines,
        "show_titles": show_titles,
        **silent,
    }
    result["diagnostics"] = build_diagnostics(result)
    result["t3_rpcs"] = correlate_t3(started_at, provider_log_dir, t3_logs)
    return result


def summarize_turn(turn: dict[str, Any]) -> dict[str, Any]:
    diag_counts = {"error": 0, "warn": 0, "info": 0, "ok": 0}
    for item in turn.get("diagnostics", []):
        severity = item.get("severity", "info")
        diag_counts[severity] = diag_counts.get(severity, 0) + 1
    return {
        "id": turn["id"],
        "file_name": turn["file_name"],
        "started_at": turn["started_at"],
        "ended_at": turn["ended_at"],
        "elapsed_ms": turn["elapsed_ms"],
        "duration_cn": turn["duration_cn"],
        "turn_id": turn["turn_id"],
        "session_id": turn["session_id"],
        "chat_uuid": turn["chat_uuid"],
        "prompt_len": turn["prompt_len"],
        "isTestTraffic": turn["isTestTraffic"],
        "testReasons": turn["testReasons"],
        "in_progress": turn["in_progress"],
        "src": turn["src"],
        "src_cn": turn["src_cn"],
        "stop_reason": turn["stop_reason"],
        "stop_reason_cn": turn["stop_reason_cn"],
        "status": turn["status"],
        "answer_chunks": turn["answer_chunks"],
        "thought_chunks": turn["thought_chunks"],
        "answer_chars": turn["answer_chars"],
        "thought_chars": turn["thought_chars"],
        "send_ms": turn["send_ms"],
        "maxSilentGapMs": turn["maxSilentGapMs"],
        "maxSilentGapActIncreased": turn["maxSilentGapActIncreased"],
        "diagnostic_counts": diag_counts,
        "summary_line": (
            f"{turn['status']} · {turn['duration_cn']} · {turn['src_cn']} · "
            f"正文 {turn['answer_chars']} 字 / 思考 {turn['thought_chars']} 字"
        ),
    }


def quick_turn_id(path: Path) -> str:
    try:
        with path.open("r", encoding="utf-8", errors="replace") as handle:
            first = handle.readline()
    except OSError:
        return ""
    match = re.search(r"\bturnId=(\S+)", first)
    return match.group(1) if match else ""


def discover_turn_paths(log_dir: Path) -> list[tuple[str, Path]]:
    entries: list[tuple[str, Path]] = []
    turns_dir = log_dir / "turns"
    if turns_dir.is_dir():
        try:
            archives = sorted(
                turns_dir.glob("*.log"),
                key=lambda item: item.stat().st_mtime,
                reverse=True,
            )
        except OSError:
            archives = []
        for path in archives:
            entries.append((path.stem, path))
    last_path = log_dir / "last-turn.log"
    if last_path.is_file():
        duplicate = False
        try:
            last_size = last_path.stat().st_size
            last_turn_id = quick_turn_id(last_path)
            if last_turn_id:
                for _, path in entries:
                    if quick_turn_id(path) == last_turn_id and path.stat().st_size == last_size:
                        duplicate = True
                        break
        except OSError:
            duplicate = False
        if not duplicate:
            entries.insert(0, ("last-turn", last_path))
    return entries


def list_turn_summaries(log_dir: Path) -> list[dict[str, Any]]:
    summaries: list[dict[str, Any]] = []
    for turn_id, path in discover_turn_paths(log_dir):
        try:
            turn = analyze_turn(path, turn_id=turn_id, show_titles=False, t3_logs=False)
            summaries.append(summarize_turn(turn))
        except Exception:
            continue
    summaries.sort(
        key=lambda item: (item.get("started_at") or "", item.get("elapsed_ms") or 0),
        reverse=True,
    )
    return summaries


def turns_payload(log_dir: Path) -> dict[str, Any]:
    turns = list_turn_summaries(log_dir)
    real_count = sum(1 for item in turns if not item["isTestTraffic"])
    test_count = sum(1 for item in turns if item["isTestTraffic"])
    return {
        "turns": turns,
        "total": len(turns),
        "real_count": real_count,
        "test_count": test_count,
        "generated_at": now_iso(),
    }


def valid_turn_id(turn_id: str) -> bool:
    return bool(re.fullmatch(r"[A-Za-z0-9._-]+", turn_id or ""))


def find_turn_path(log_dir: Path, turn_id: str) -> Path | None:
    if not valid_turn_id(turn_id):
        return None
    for candidate_id, path in discover_turn_paths(log_dir):
        if candidate_id == turn_id:
            return path
    return None


def log_signature(log_dir: Path) -> tuple[Any, ...]:
    items: list[tuple[str, int, int]] = []
    candidates: list[Path] = []
    turns_dir = log_dir / "turns"
    if turns_dir.is_dir():
        try:
            candidates.extend(turns_dir.glob("*.log"))
        except OSError:
            pass
    last_path = log_dir / "last-turn.log"
    if last_path.is_file():
        candidates.append(last_path)
    for path in sorted(candidates, key=lambda item: str(item)):
        try:
            stat = path.stat()
            items.append((str(path), stat.st_mtime_ns, stat.st_size))
        except OSError:
            continue
    return tuple(items)


def choose_latest_turn(log_dir: Path, include_tests: bool = False) -> tuple[dict[str, Any], Path] | None:
    candidates: list[tuple[dict[str, Any], Path]] = []
    for turn_id, path in discover_turn_paths(log_dir):
        try:
            turn = analyze_turn(path, turn_id=turn_id, show_titles=False, t3_logs=False)
        except Exception:
            continue
        if not include_tests and turn["isTestTraffic"]:
            continue
        candidates.append((turn, path))
    if not candidates:
        return None
    candidates.sort(
        key=lambda pair: (
            pair[0].get("started_at") or "",
            pair[1].stat().st_mtime if pair[1].exists() else 0,
        ),
        reverse=True,
    )
    return candidates[0]


def print_turn_report(turn: dict[str, Any]) -> None:
    print("ACP 调试观测 · 回合摘要")
    print("=" * 56)
    print(f"文件       : {turn.get('file_name', '-')}")
    print(f"时间       : {turn.get('started_at', '-')}")
    print(f"回合       : {turn.get('turn_id', '-')}  会话: {turn.get('session_id', '-') or '-'}")
    print(
        f"类型       : {'测试/合成流量' if turn.get('isTestTraffic') else '真实 T3 会话'}"
        f"    来源: {turn.get('src_cn', '-')}"
    )
    print(
        f"状态       : {turn.get('status', '-')}    总耗时: {turn.get('duration_cn', '-')}"
        f"    停止原因: {turn.get('stop_reason_cn', '-')}（{because_cn(turn.get('because'))}）"
    )
    print()
    print("阶段瀑布")
    for phase in turn.get("phases", []):
        print(
            f"  - {phase['label']}: {fmt_duration(phase['duration_ms'])}"
            f"（+{phase['start_ms']}ms → +{phase['end_ms']}ms）"
        )
    print()
    print("读到什么（Read）")
    read = turn.get("read", {})
    print(f"  {read.get('summary', '-')}")
    if read.get("proto_text"):
        print(f"  Protobuf: {read.get('proto_text')}")
    print()
    print("发给 T3 什么（Sent）")
    sent = turn.get("sent", {})
    print(f"  {sent.get('summary', '-')}")
    print()
    print("丢掉了什么 / 未转发（Dropped）")
    for item in turn.get("dropped", []):
        print(f"  - {item}")
    print()
    print("体验体检")
    for item in turn.get("diagnostics", []):
        print(f"  [{item.get('severity', 'info')}] {item.get('title', '')}: {item.get('detail', '')}")
    print()
    if turn.get("t3_rpcs"):
        print("T3 侧 ACP RPC 生命周期")
        for rpc in turn["t3_rpcs"]:
            print(
                f"  - {rpc['method']}（{rpc['method_cn']}）: {rpc['status_cn']}，"
                f"耗时 {rpc['duration_cn']}"
            )
        print()
    print("关键时间线")
    shown = 0
    for entry in turn.get("timeline", []):
        if entry.get("type") == "heartbeat":
            if entry.get("count", 0) < 2:
                continue
            print(f"  {fmt_elapsed(entry.get('elapsed_ms'))}  {entry.get('summary')}")
        else:
            print(f"  {fmt_elapsed(entry.get('elapsed_ms'))}  {entry.get('summary')}")
        shown += 1
        if shown >= 80:
            print("  …（其余时间线请在 Web 面板中查看）")
            break
    if turn.get("show_titles"):
        print()
        print("（已通过 --show-titles 显示标题原文）")


def follow_log(path: Path, show_titles: bool = False) -> None:
    print(f"实时跟踪 {path}（Ctrl-C 退出）")
    offset = 0
    file_id: tuple[int, int] | None = None
    pending_key: tuple[Any, ...] | None = None
    pending_count = 0
    pending_start = 0
    pending_end = 0
    pending_state: dict[str, Any] = {}

    def flush_pending() -> None:
        nonlocal pending_key, pending_count
        if pending_key is not None and pending_count > 1:
            duration = max(0, pending_end - pending_start)
            print(
                f"  ↳ 持续轮询等待 {fmt_duration(duration)}"
                f"（共 {pending_count} 次心跳，状态无变化）"
            )
        pending_key = None
        pending_count = 0

    while True:
        if not path.is_file():
            time.sleep(0.25)
            continue
        try:
            st = path.stat()
            size = st.st_size
            current_id = (st.st_ino, st.st_dev)
        except OSError:
            time.sleep(0.25)
            continue
        if follow_should_reset_offset(file_id, current_id, offset, size):
            if file_id is not None and file_id != current_id:
                flush_pending()
                offset = 0
                print("检测到日志文件轮换，开始跟踪新文件…")
            elif size < offset:
                flush_pending()
                offset = 0
                print("检测到日志被截断，开始跟踪新回合…")
        file_id = current_id
        if size > offset:
            try:
                with path.open("r", encoding="utf-8", errors="replace") as handle:
                    handle.seek(offset)
                    chunk = handle.read()
                    offset = handle.tell()
            except OSError:
                time.sleep(0.25)
                continue
            for line in chunk.splitlines():
                event = parse_line(line, 0)
                if event is None:
                    continue
                if event["kind"] == "obs":
                    key = fold_key(event.get("obs") or {})
                    if pending_key == key:
                        pending_count += 1
                        pending_end = int(event.get("elapsed_ms", pending_end))
                    else:
                        flush_pending()
                        pending_key = key
                        pending_count = 1
                        pending_start = int(event.get("elapsed_ms", 0))
                        pending_end = pending_start
                        pending_state = event.get("obs") or {}
                        print(
                            f"{fmt_elapsed(event.get('elapsed_ms'))} "
                            f"{translate_event(event, show_titles)}"
                        )
                else:
                    flush_pending()
                    print(
                        f"{fmt_elapsed(event.get('elapsed_ms'))} "
                        f"{translate_event(event, show_titles)}"
                    )
        time.sleep(0.2)


REPORT_CSS = """
:root{--bg:#0b1020;--panel:#121a31;--panel2:#18213d;--line:#263252;--text:#e8eefc;--muted:#9fb0d0;--indigo:#6366f1;--cyan:#06b6d4;--purple:#a855f7;--green:#22c55e;--amber:#f59e0b;--red:#ef4444}
*{box-sizing:border-box}body{margin:0;background:linear-gradient(135deg,#080d1b,#111a33 55%,#0c1428);color:var(--text);font:14px/1.6 -apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Hiragino Sans GB",sans-serif}
.wrap{max-width:1180px;margin:0 auto;padding:28px 22px 48px}h1{font-size:24px;margin:0 0 4px}h2{font-size:16px;margin:24px 0 10px;color:#dbe7ff}h3{font-size:14px;margin:0 0 8px;color:#dbe7ff}.muted{color:var(--muted)}
.meta{display:flex;flex-wrap:wrap;gap:8px 18px;color:var(--muted);font-size:13px}.card{background:linear-gradient(180deg,var(--panel),var(--panel2));border:1px solid var(--line);border-radius:14px;padding:14px 16px;box-shadow:0 10px 30px rgba(0,0,0,.18)}
.kpis{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:10px;margin-top:16px}.kpi .label{color:var(--muted);font-size:12px}.kpi .value{font-size:20px;font-weight:700;margin-top:2px}
.phases{display:flex;height:34px;border-radius:10px;overflow:hidden;border:1px solid var(--line);background:#0b1224}.phase{display:flex;align-items:center;justify-content:center;min-width:2px;font-size:11px;color:#08101f;font-weight:700;overflow:hidden;white-space:nowrap}
.legend{display:flex;flex-wrap:wrap;gap:8px 14px;margin-top:10px;font-size:12px;color:var(--muted)}.dot{display:inline-block;width:9px;height:9px;border-radius:50%;margin-right:5px}
.cols{display:grid;grid-template-columns:repeat(3,1fr);gap:12px}.col ul{margin:0;padding-left:18px}.col li{margin:5px 0}.col.read{border-top:3px solid var(--cyan)}.col.sent{border-top:3px solid var(--green)}.col.drop{border-top:3px solid var(--amber)}
.diag{display:grid;grid-template-columns:repeat(auto-fit,minmax(280px,1fr));gap:10px}.diag-item{border-left:4px solid var(--muted);padding:10px 12px;border-radius:10px;background:var(--panel);border-top:1px solid var(--line);border-right:1px solid var(--line);border-bottom:1px solid var(--line)}
.diag-item.warn{border-left-color:var(--amber)}.diag-item.error{border-left-color:var(--red)}.diag-item.ok{border-left-color:var(--green)}.diag-item.info{border-left-color:var(--cyan)}.diag-title{font-weight:700}.diag-detail{color:var(--muted);font-size:13px;margin-top:2px}
.rpc{width:100%;border-collapse:collapse}.rpc td,.rpc th{text-align:left;padding:7px 8px;border-bottom:1px solid var(--line)}.rpc th{color:var(--muted);font-weight:600}
details.timeline-item{margin:6px 0;border:1px solid var(--line);border-radius:10px;background:rgba(18,26,49,.78)}details.timeline-item summary{cursor:pointer;padding:9px 12px;display:flex;gap:10px;align-items:baseline}.timeline-item .t{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;color:var(--cyan);font-size:12px;flex:0 0 auto}.badge{font-size:11px;padding:1px 7px;border-radius:999px;background:#223052;color:#b9c9e8;flex:0 0 auto}
pre.raw{margin:0;padding:10px 12px;border-top:1px solid var(--line);overflow:auto;white-space:pre-wrap;word-break:break-word;color:#b8c7e4;font:12px/1.55 ui-monospace,SFMono-Regular,Menlo,monospace;background:#0a1122;border-radius:0 0 10px 10px}
@media(max-width:820px){.cols{grid-template-columns:1fr}}
"""


def render_report_html(turn: dict[str, Any]) -> str:
    esc = lambda value: html.escape("" if value is None else str(value), quote=True)
    phases = turn.get("phases", [])
    total_ms = max(1, max((int(p.get("end_ms", 0)) for p in phases), default=1))
    phase_html = []
    legend_html = []
    for index, phase in enumerate(phases):
        pct = max(0.0, min(100.0, phase.get("duration_ms", 0) / total_ms * 100))
        color = phase.get("color") or ["#6366f1", "#06b6d4", "#a855f7", "#22c55e", "#f59e0b"][index % 5]
        phase_html.append(
            f'<div class="phase" style="width:{pct:.2f}%;background:{esc(color)}" '
            f'title="{esc(phase.get("label"))} · {esc(fmt_duration(phase.get("duration_ms")))}">'
            f'{esc(fmt_duration(phase.get("duration_ms")))}</div>'
        )
        legend_html.append(
            f'<span><span class="dot" style="background:{esc(color)}"></span>'
            f'{esc(phase.get("label"))} · {esc(fmt_duration(phase.get("duration_ms")))}</span>'
        )
    read = turn.get("read", {})
    read_items = [
        ("读取来源", read.get("mode")),
        ("pk", read.get("pk")),
        ("opt 范围", read.get("opt_range")),
        ("rows", read.get("rows")),
        ("act 进度", read.get("act_progression")),
        ("完整度", read.get("comp")),
        ("目标", read.get("goal")),
        ("投递", read.get("deliv")),
        ("轻量 AX 切换", read.get("lw_transition")),
        ("等待输入", read.get("wait")),
        ("审批卡", read.get("card")),
        ("未解码字段", "、".join(read.get("undecoded_fields", [])) or "无"),
    ]
    read_html = "".join(f"<li><b>{esc(k)}：</b>{esc(v)}</li>" for k, v in read_items)
    sent = turn.get("sent", {})
    sent_items = [
        ("agent_thought_chunk", f"{sent.get('agent_thought_chunks', 0)} 块 / {sent.get('agent_thought_chars', 0)} 字"),
        ("agent_message_chunk", f"{sent.get('agent_message_chunks', 0)} 块 / {sent.get('agent_message_chars', 0)} 字"),
        ("tailHoldback 释放", f"{sent.get('tail_holdback_flushed_count', 0)} 次 / {sent.get('tail_holdback_flushed_chars', 0)} 字"),
        ("session/request_permission", f"{sent.get('session_request_permission_count', 0)} 次"),
        ("stopReason", f"{sent.get('stop_reason_cn', '-')}（{sent.get('stop_reason', '-')}）"),
    ]
    sent_html = "".join(f"<li><b>{esc(k)}：</b>{esc(v)}</li>" for k, v in sent_items)
    dropped_html = "".join(f"<li>{esc(item)}</li>" for item in turn.get("dropped", []))
    diag_html = "".join(
        f'<div class="diag-item {esc(item.get("severity", "info"))}">'
        f'<div class="diag-title">{esc(item.get("title"))}</div>'
        f'<div class="diag-detail">{esc(item.get("detail"))}</div></div>'
        for item in turn.get("diagnostics", [])
    )
    rpc_html = ""
    if turn.get("t3_rpcs"):
        rows = "".join(
            f"<tr><td>{esc(rpc.get('method'))}（{esc(rpc.get('method_cn'))}）</td>"
            f"<td>{esc(rpc.get('status_cn'))}</td><td>{esc(rpc.get('duration_cn'))}</td>"
            f"<td>{esc(rpc.get('started_at'))}</td></tr>"
            for rpc in turn.get("t3_rpcs", [])
        )
        rpc_html = (
            "<h2>T3 侧 ACP RPC 生命周期</h2><div class='card'><table class='rpc'>"
            "<tr><th>方法</th><th>状态</th><th>耗时</th><th>开始时间</th></tr>"
            f"{rows}</table></div>"
        )
    timeline_html_parts = []
    for entry in turn.get("timeline", []):
        raw_lines = entry.get("raw_lines") or [entry.get("raw", "")]
        badge = (
            f'<span class="badge">{esc(entry.get("count"))} 次心跳</span>'
            if entry.get("type") == "heartbeat"
            else f'<span class="badge">{esc(entry.get("kind", "event"))}</span>'
        )
        timeline_html_parts.append(
            f'<details class="timeline-item"><summary><span class="t">'
            f'{esc(fmt_elapsed(entry.get("elapsed_ms")))}</span>{badge}'
            f'<span>{esc(entry.get("summary"))}</span></summary>'
            f'<pre class="raw">{esc(chr(10).join(raw_lines))}</pre></details>'
        )
    timeline_html = "".join(timeline_html_parts)
    title_note = "标题已脱敏" if not turn.get("show_titles") else "标题已按请求显示"
    meta = (
        f"文件 {esc(turn.get('file_name'))} · 开始 {esc(turn.get('started_at'))} · "
        f"回合 {esc(turn.get('turn_id'))} · 会话 {esc(turn.get('session_id'))} · "
        f"{'测试/合成流量' if turn.get('isTestTraffic') else '真实 T3 会话'} · {title_note}"
    )
    return f"""<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>ACP 调试报告 · {esc(turn.get('id'))}</title><style>{REPORT_CSS}</style></head>
<body><div class="wrap">
<h1>ACP 调试观测报告</h1><div class="meta">{meta}</div>
<div class="kpis">
<div class="card kpi"><div class="label">总耗时</div><div class="value">{esc(turn.get('duration_cn'))}</div></div>
<div class="card kpi"><div class="label">发送提示词</div><div class="value">{esc(fmt_duration(turn.get('send_ms')))}</div></div>
<div class="card kpi"><div class="label">最长静默</div><div class="value">{esc(fmt_duration(turn.get('maxSilentGapMs')))}</div></div>
<div class="card kpi"><div class="label">正文 / 思考</div><div class="value">{esc(turn.get('answer_chars'))} / {esc(turn.get('thought_chars'))} 字</div></div>
<div class="card kpi"><div class="label">轮询次数</div><div class="value">{esc(turn.get('obs_count'))}</div></div>
<div class="card kpi"><div class="label">停止原因</div><div class="value">{esc(turn.get('stop_reason_cn'))}</div></div>
</div>
<h2>阶段瀑布</h2><div class="card"><div class="phases">{''.join(phase_html)}</div><div class="legend">{''.join(legend_html)}</div></div>
<h2>读到了什么 ↔ 发给了 T3 什么 ↔ 丢掉了什么 / 未转发</h2>
<div class="cols">
<div class="card col read"><h3>读到什么（Read）</h3><ul>{read_html}</ul></div>
<div class="card col sent"><h3>发给 T3 什么（Sent）</h3><ul>{sent_html}</ul></div>
<div class="card col drop"><h3>丢掉了什么 / 未转发（Dropped）</h3><ul>{dropped_html}</ul></div>
</div>
<h2>体验体检</h2><div class="diag">{diag_html}</div>
{rpc_html}
<h2>中文时间线</h2>{timeline_html}
</div></body></html>"""


INDEX_HTML = r"""<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>ACP 调试观测面板</title>
<style>
:root{--bg:#080d1b;--panel:#121a31;--panel2:#18213d;--line:#263252;--text:#e8eefc;--muted:#9fb0d0;--indigo:#6366f1;--cyan:#06b6d4;--purple:#a855f7;--green:#22c55e;--amber:#f59e0b;--red:#ef4444}
*{box-sizing:border-box}body{margin:0;background:radial-gradient(1200px 700px at 10% -10%,#1b2550 0,transparent 55%),linear-gradient(135deg,#080d1b,#0d1428);color:var(--text);font:14px/1.55 -apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Hiragino Sans GB",sans-serif;min-height:100vh}
button{font:inherit;color:inherit;cursor:pointer}.top{display:flex;align-items:center;gap:14px;padding:14px 20px;border-bottom:1px solid var(--line);background:rgba(8,13,27,.86);backdrop-filter:blur(10px);position:sticky;top:0;z-index:10}
.brand{font-size:18px;font-weight:800;letter-spacing:.2px}.brand small{font-size:11px;color:var(--muted);font-weight:500;margin-left:8px}.grow{flex:1}.pill{display:inline-flex;align-items:center;gap:6px;border:1px solid var(--line);background:#10192f;border-radius:999px;padding:5px 10px;font-size:12px;color:var(--muted)}
.live-dot{width:8px;height:8px;border-radius:50%;background:#64748b}.live-dot.on{background:var(--green);box-shadow:0 0 0 4px rgba(34,197,94,.16)}.live-dot.off{background:var(--red)}
.btn{border:1px solid var(--line);background:#17223f;border-radius:9px;padding:7px 11px;color:#dce7ff}.btn:hover{background:#1e2c50}.btn.primary{background:linear-gradient(135deg,#4f46e5,#0891b2);border-color:#4f46e5}.btn.warn{background:#3a2a16;border-color:#6b4a1f;color:#ffd18a}
.layout{display:grid;grid-template-columns:290px 1fr;min-height:calc(100vh - 57px)}.sidebar{border-right:1px solid var(--line);background:rgba(12,19,38,.7);padding:14px;overflow:auto;max-height:calc(100vh - 57px);position:sticky;top:57px}
.filter-row{display:flex;gap:7px;margin-bottom:10px}.filter-btn{flex:1;border:1px solid var(--line);background:#111a31;border-radius:8px;padding:7px;font-size:12px;color:var(--muted)}.filter-btn.active{background:#23315a;color:#fff;border-color:#4c63a8}
.turn-card{border:1px solid var(--line);background:linear-gradient(180deg,#121a31,#0f172c);border-radius:11px;padding:10px 11px;margin:8px 0;cursor:pointer}.turn-card:hover{border-color:#3c4f82}.turn-card.active{border-color:var(--cyan);box-shadow:0 0 0 1px rgba(6,182,212,.35)}
.turn-card .when{font-size:12px;color:var(--muted)}.turn-card .line{font-weight:650;margin:2px 0}.turn-card .sub{font-size:12px;color:var(--muted)}.tag{display:inline-block;font-size:10px;padding:1px 6px;border-radius:999px;background:#26345b;color:#c5d4f1;margin-right:4px}.tag.test{background:#3b2a16;color:#ffd18a}.tag.ok{background:#163a2a;color:#9df3c4}.tag.bad{background:#3d1d24;color:#ffb3bd}
.main{padding:18px 22px 48px;min-width:0}.empty{color:var(--muted);padding:50px;text-align:center}.kpis{display:grid;grid-template-columns:repeat(auto-fit,minmax(145px,1fr));gap:10px}.card{background:linear-gradient(180deg,var(--panel),var(--panel2));border:1px solid var(--line);border-radius:13px;padding:13px 15px;box-shadow:0 10px 28px rgba(0,0,0,.16)}.kpi .label{color:var(--muted);font-size:12px}.kpi .value{font-size:20px;font-weight:800;margin-top:2px;word-break:break-word}
h2{font-size:15px;margin:20px 0 9px;color:#dbe7ff}h3{font-size:13px;margin:0 0 8px;color:#dbe7ff}.muted{color:var(--muted)}
.phases{display:flex;height:32px;border-radius:9px;overflow:hidden;border:1px solid var(--line);background:#0b1224}.phase{display:flex;align-items:center;justify-content:center;min-width:2px;font-size:11px;color:#07101d;font-weight:800;overflow:hidden;white-space:nowrap}.legend{display:flex;flex-wrap:wrap;gap:7px 14px;margin-top:9px;font-size:12px;color:var(--muted)}.dot{display:inline-block;width:8px;height:8px;border-radius:50%;margin-right:5px}
.cols{display:grid;grid-template-columns:repeat(3,1fr);gap:11px}.col ul{margin:0;padding-left:17px}.col li{margin:4px 0}.col.read{border-top:3px solid var(--cyan)}.col.sent{border-top:3px solid var(--green)}.col.drop{border-top:3px solid var(--amber)}
.diag{display:grid;grid-template-columns:repeat(auto-fit,minmax(260px,1fr));gap:9px}.diag-item{border-left:4px solid var(--muted);padding:9px 11px;border-radius:9px;background:var(--panel);border-top:1px solid var(--line);border-right:1px solid var(--line);border-bottom:1px solid var(--line)}.diag-item.warn{border-left-color:var(--amber)}.diag-item.error{border-left-color:var(--red)}.diag-item.ok{border-left-color:var(--green)}.diag-item.info{border-left-color:var(--cyan)}.diag-title{font-weight:700}.diag-detail{color:var(--muted);font-size:12.5px}
.toolbar{display:flex;gap:8px;align-items:center;margin:9px 0}.timeline details{margin:5px 0;border:1px solid var(--line);border-radius:9px;background:rgba(18,26,49,.75)}.timeline summary{cursor:pointer;padding:8px 11px;display:flex;gap:9px;align-items:baseline}.timeline .t{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;color:var(--cyan);font-size:12px;flex:0 0 auto}.badge{font-size:10px;padding:1px 6px;border-radius:999px;background:#223052;color:#b9c9e8;flex:0 0 auto}
pre.raw{margin:0;padding:9px 11px;border-top:1px solid var(--line);overflow:auto;white-space:pre-wrap;word-break:break-word;color:#b8c7e4;font:12px/1.55 ui-monospace,SFMono-Regular,Menlo,monospace;background:#0a1122;border-radius:0 0 9px 9px}.timeline:not(.show-raw) details:not([open]) pre.raw{display:none}
.rpc{width:100%;border-collapse:collapse}.rpc td,.rpc th{text-align:left;padding:6px 8px;border-bottom:1px solid var(--line)}.rpc th{color:var(--muted);font-weight:600}
@media(max-width:980px){.layout{grid-template-columns:1fr}.sidebar{position:static;max-height:none;border-right:0;border-bottom:1px solid var(--line)}.cols{grid-template-columns:1fr}}
</style></head>
<body>
<header class="top">
  <div class="brand">ACP 调试观测面板<small>只读 · 本地 127.0.0.1</small></div>
  <div class="grow"></div>
  <span class="pill"><span id="liveDot" class="live-dot"></span><span id="liveText">连接中…</span></span>
  <button id="titleBtn" class="btn warn" type="button">显示标题</button>
  <button id="refreshBtn" class="btn" type="button">刷新</button>
  <button id="exportBtn" class="btn primary" type="button">导出 HTML 报告</button>
</header>
<div class="layout">
  <aside class="sidebar">
    <div class="filter-row">
      <button id="filterReal" class="filter-btn active" type="button">仅看真实 T3 会话</button>
      <button id="filterAll" class="filter-btn" type="button">全部</button>
    </div>
    <div id="turnList" class="muted">加载中…</div>
  </aside>
  <main id="main" class="main"><div class="empty">请选择一个回合</div></main>
</div>
<script>
const esc = (v) => String(v ?? '').replace(/[&<>"']/g, (c) => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const state = { turns: [], filter: 'real', selected: null, detail: null, showTitles: false, rawOpen: false, streamOk: false };
const $ = (id) => document.getElementById(id);
const fmtMs = (ms) => { const n = Math.max(0, Math.round(Number(ms) || 0)); return n < 1000 ? n + 'ms' : (n / 1000).toFixed(1) + ' 秒'; };
const fmtElapsed = (ms) => '+' + (Math.max(0, Math.round(Number(ms) || 0)) / 1000).toFixed(1) + 's';
function visibleTurns() { return state.turns.filter(t => state.filter === 'all' || !t.isTestTraffic); }
function renderSidebar() {
  $('filterReal').classList.toggle('active', state.filter === 'real');
  $('filterAll').classList.toggle('active', state.filter === 'all');
  const list = visibleTurns();
  if (!list.length) { $('turnList').innerHTML = '<div class="muted">没有符合条件的回合</div>'; return; }
  $('turnList').innerHTML = list.map(t => {
    const testTag = t.isTestTraffic ? '<span class="tag test">测试</span>' : '<span class="tag">真实</span>';
    const statusClass = t.stop_reason === 'failure' ? 'bad' : (t.in_progress ? '' : 'ok');
    return '<div class="turn-card ' + (t.id === state.selected ? 'active' : '') + '" data-id="' + esc(t.id) + '">'
      + '<div class="when">' + esc((t.started_at || '').replace('T', ' ').replace('.000Z', 'Z')) + '</div>'
      + '<div class="line">' + testTag + '<span class="tag ' + statusClass + '">' + esc(t.status) + '</span>' + esc(t.duration_cn) + '</div>'
      + '<div class="sub">' + esc(t.src_cn) + ' · ' + esc(t.stop_reason_cn) + '</div>'
      + '<div class="sub">正文 ' + esc(t.answer_chars) + ' 字 / 思考 ' + esc(t.thought_chars) + ' 字 · ' + esc(t.maxSilentGapMs) + 'ms 静默</div>'
      + '</div>';
  }).join('');
}
function renderKpis(d) {
  return '<div class="kpis">'
    + '<div class="card kpi"><div class="label">总耗时</div><div class="value">' + esc(d.duration_cn) + '</div></div>'
    + '<div class="card kpi"><div class="label">发送提示词</div><div class="value">' + esc(fmtMs(d.send_ms)) + '</div></div>'
    + '<div class="card kpi"><div class="label">最长静默</div><div class="value">' + esc(fmtMs(d.maxSilentGapMs)) + (d.maxSilentGapActIncreased ? ' ↑' : '') + '</div></div>'
    + '<div class="card kpi"><div class="label">正文 / 思考</div><div class="value">' + esc(d.answer_chars) + ' / ' + esc(d.thought_chars) + ' 字</div></div>'
    + '<div class="card kpi"><div class="label">轮询次数</div><div class="value">' + esc(d.obs_count) + '</div></div>'
    + '<div class="card kpi"><div class="label">停止原因</div><div class="value">' + esc(d.stop_reason_cn) + '</div></div>'
    + '</div>';
}
function renderPhases(d) {
  const phases = d.phases || [];
  const total = Math.max(1, ...phases.map(p => Number(p.end_ms) || 0));
  const bars = phases.map((p, i) => {
    const pct = Math.max(0, Math.min(100, (Number(p.duration_ms) || 0) / total * 100));
    const color = ['#6366f1','#06b6d4','#a855f7','#22c55e','#f59e0b'][i % 5];
    return '<div class="phase" style="width:' + pct.toFixed(2) + '%;background:' + color + '" title="' + esc(p.label) + ' · ' + esc(fmtMs(p.duration_ms)) + '">' + esc(fmtMs(p.duration_ms)) + '</div>';
  }).join('');
  const legend = phases.map((p, i) => {
    const color = ['#6366f1','#06b6d4','#a855f7','#22c55e','#f59e0b'][i % 5];
    return '<span><span class="dot" style="background:' + color + '"></span>' + esc(p.label) + ' · ' + esc(fmtMs(p.duration_ms)) + '</span>';
  }).join('');
  return '<div class="card"><div class="phases">' + bars + '</div><div class="legend">' + legend + '</div></div>';
}
function renderColumns(d) {
  const r = d.read || {}, s = d.sent || {};
  const readRows = [
    ['读取来源', r.mode], ['pk', r.pk], ['opt 范围', r.opt_range], ['rows', r.rows],
    ['act 进度', r.act_progression], ['完整度', r.comp], ['目标', r.goal], ['投递', r.deliv],
    ['轻量 AX 切换', r.lw_transition], ['等待输入', r.wait], ['审批卡', r.card],
    ['未解码字段', (r.undecoded_fields || []).join('、') || '无']
  ];
  const sentRows = [
    ['agent_thought_chunk', s.agent_thought_chunks + ' 块 / ' + s.agent_thought_chars + ' 字'],
    ['agent_message_chunk', s.agent_message_chunks + ' 块 / ' + s.agent_message_chars + ' 字'],
    ['tailHoldback 释放', s.tail_holdback_flushed_count + ' 次 / ' + s.tail_holdback_flushed_chars + ' 字'],
    ['session/request_permission', s.session_request_permission_count + ' 次'],
    ['stopReason', s.stop_reason_cn + '（' + s.stop_reason + '）']
  ];
  const ul = (rows) => '<ul>' + rows.map(([k,v]) => '<li><b>' + esc(k) + '：</b>' + esc(v) + '</li>').join('') + '</ul>';
  return '<div class="cols">'
    + '<div class="card col read"><h3>读到什么（Read）</h3>' + ul(readRows) + '</div>'
    + '<div class="card col sent"><h3>发给 T3 什么（Sent）</h3>' + ul(sentRows) + '</div>'
    + '<div class="card col drop"><h3>丢掉了什么 / 未转发（Dropped）</h3><ul>' + (d.dropped || []).map(x => '<li>' + esc(x) + '</li>').join('') + '</ul></div>'
    + '</div>';
}
function renderDiagnostics(d) {
  return '<div class="diag">' + (d.diagnostics || []).map(x => {
    const sev = ['warn','info','ok','error'].includes(x.severity) ? x.severity : 'info';
    return '<div class="diag-item ' + sev + '"><div class="diag-title">' + esc(x.title) + '</div><div class="diag-detail">' + esc(x.detail) + '</div></div>';
  }).join('') + '</div>';
}
function renderRpc(d) {
  if (!d.t3_rpcs || !d.t3_rpcs.length) return '';
  const rows = d.t3_rpcs.map(r => '<tr><td>' + esc(r.method) + '（' + esc(r.method_cn) + '）</td><td>' + esc(r.status_cn) + '</td><td>' + esc(r.duration_cn) + '</td><td>' + esc(r.started_at) + '</td></tr>').join('');
  return '<h2>T3 侧 ACP RPC 生命周期</h2><div class="card"><table class="rpc"><tr><th>方法</th><th>状态</th><th>耗时</th><th>开始时间</th></tr>' + rows + '</table></div>';
}
function renderTimeline(d) {
  const items = (d.timeline || []).map(e => {
    const raw = (e.raw_lines || [e.raw || '']).join('\n');
    const badge = e.type === 'heartbeat' ? '<span class="badge">' + esc(e.count) + ' 次心跳</span>' : '<span class="badge">' + esc(e.kind || 'event') + '</span>';
    return '<details class="timeline-item" ' + (state.rawOpen ? 'open' : '') + '><summary><span class="t">' + esc(fmtElapsed(e.elapsed_ms)) + '</span>' + badge + '<span>' + esc(e.summary) + '</span></summary><pre class="raw">' + esc(raw) + '</pre></details>';
  }).join('');
  return '<div class="toolbar"><button id="rawToggle" class="btn" type="button">' + (state.rawOpen ? '收起原始日志' : '展开原始日志') + '</button><span class="muted">共 ' + (d.timeline || []).length + ' 个折叠项</span></div><div class="timeline ' + (state.rawOpen ? 'show-raw' : '') + '">' + items + '</div>';
}
function renderDetail() {
  const d = state.detail;
  if (!d) { $('main').innerHTML = '<div class="empty">请选择一个回合</div>'; return; }
  const titleNote = d.show_titles ? '标题原文已显示' : '标题已脱敏';
  $('main').innerHTML =
    '<div class="muted">文件 ' + esc(d.file_name) + ' · 开始 ' + esc(d.started_at) + ' · 回合 ' + esc(d.turn_id) + ' · 会话 ' + esc(d.session_id) + ' · ' + (d.isTestTraffic ? '测试/合成流量' : '真实 T3 会话') + ' · ' + titleNote + '</div>'
    + renderKpis(d)
    + '<h2>阶段瀑布</h2>' + renderPhases(d)
    + '<h2>读到了什么 ↔ 发给了 T3 什么 ↔ 丢掉了什么 / 未转发</h2>' + renderColumns(d)
    + '<h2>体验体检</h2>' + renderDiagnostics(d)
    + renderRpc(d)
    + '<h2>中文时间线</h2>' + renderTimeline(d);
  const rawBtn = $('rawToggle');
  if (rawBtn) rawBtn.onclick = () => { state.rawOpen = !state.rawOpen; renderDetail(); };
}
async function fetchDetail(id) {
  if (!id) { state.detail = null; renderDetail(); return; }
  try {
    const res = await fetch('/api/turn/' + encodeURIComponent(id) + '?show_titles=' + (state.showTitles ? '1' : '0'));
    if (!res.ok) throw new Error('HTTP ' + res.status);
    state.detail = await res.json();
    state.selected = id;
    renderSidebar();
    renderDetail();
  } catch (err) {
    $('main').innerHTML = '<div class="empty">读取回合失败：' + esc(err.message) + '</div>';
  }
}
function applyTurns(payload) {
  state.turns = payload.turns || [];
  if (!state.selected || !visibleTurns().some(t => t.id === state.selected)) {
    const first = visibleTurns()[0];
    state.selected = first ? first.id : null;
    if (state.selected) fetchDetail(state.selected); else { state.detail = null; renderDetail(); }
  }
  renderSidebar();
}
async function refresh() {
  try {
    const res = await fetch('/api/turns');
    applyTurns(await res.json());
  } catch (err) { $('turnList').innerHTML = '<div class="muted">加载失败：' + esc(err.message) + '</div>'; }
}
$('filterReal').onclick = () => { state.filter = 'real'; renderSidebar(); if (state.selected && !visibleTurns().some(t => t.id === state.selected)) { state.selected = null; const first = visibleTurns()[0]; if (first) fetchDetail(first.id); else { state.detail = null; renderDetail(); } } };
$('filterAll').onclick = () => { state.filter = 'all'; renderSidebar(); if (state.selected && !visibleTurns().some(t => t.id === state.selected)) { state.selected = null; const first = visibleTurns()[0]; if (first) fetchDetail(first.id); else { state.detail = null; renderDetail(); } } };
$('turnList').addEventListener('click', (event) => { const card = event.target.closest('[data-id]'); if (card) fetchDetail(card.dataset.id); });
$('refreshBtn').onclick = refresh;
$('titleBtn').onclick = () => { state.showTitles = !state.showTitles; $('titleBtn').textContent = state.showTitles ? '隐藏标题' : '显示标题'; $('titleBtn').classList.toggle('warn', !state.showTitles); if (state.selected) fetchDetail(state.selected); };
$('exportBtn').onclick = () => { if (!state.selected) return; window.location = '/api/export/' + encodeURIComponent(state.selected) + '?show_titles=' + (state.showTitles ? '1' : '0'); };
function connectStream() {
  if (!window.EventSource) { $('liveText').textContent = 'SSE 不可用'; return; }
  const source = new EventSource('/api/stream');
  source.onopen = () => { state.streamOk = true; $('liveDot').className = 'live-dot on'; $('liveText').textContent = '实时监听中'; };
  source.onerror = () => { state.streamOk = false; $('liveDot').className = 'live-dot off'; $('liveText').textContent = '重连中…'; };
  const onData = (event) => { try { applyTurns(JSON.parse(event.data)); } catch (_) {} };
  source.addEventListener('snapshot', onData);
  source.addEventListener('update', onData);
}
refresh();
connectStream();
</script></body></html>"""


class InspectorHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    block_on_close = False

    def __init__(self, server_address: tuple[str, int], config: InspectorConfig):
        self.config = config
        super().__init__(server_address, InspectorHandler)


class InspectorHandler(BaseHTTPRequestHandler):
    server_version = "ACPInspector/1.0"

    def log_message(self, fmt: str, *args: Any) -> None:
        return

    def _send(
        self,
        status: int,
        body: bytes,
        content_type: str,
        extra_headers: dict[str, str] | None = None,
    ) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; "
            "connect-src 'self'; img-src 'self' data:; base-uri 'none'; form-action 'none'",
        )
        self.send_header("Cache-Control", "no-store")
        for key, value in (extra_headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _send_json(self, status: int, payload: Any) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self._send(status, body, "application/json; charset=utf-8")

    def _show_titles(self, query: dict[str, list[str]]) -> bool:
        config = self.server.config  # type: ignore[attr-defined]
        requested = query.get("show_titles", ["0"])[0].lower() in ("1", "true", "yes", "on")
        return bool(config.show_titles or requested)

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        path = parsed.path
        query = parse_qs(parsed.query)
        config: InspectorConfig = self.server.config  # type: ignore[attr-defined]
        if path == "/":
            self._send(200, INDEX_HTML.encode("utf-8"), "text/html; charset=utf-8")
            return
        if path == "/api/turns":
            self._send_json(200, turns_payload(config.log_dir))
            return
        if path == "/api/stream":
            self._stream(config)
            return
        if path.startswith("/api/turn/"):
            turn_id = unquote(path[len("/api/turn/"):])
            if not valid_turn_id(turn_id):
                self._send_json(400, {"error": "无效的回合 ID"})
                return
            turn_path = find_turn_path(config.log_dir, turn_id)
            if turn_path is None:
                self._send_json(404, {"error": "未找到回合", "id": turn_id})
                return
            show_titles = self._show_titles(query)
            turn = analyze_turn(
                turn_path,
                turn_id=turn_id,
                show_titles=show_titles,
                t3_logs=config.t3_logs,
                provider_log_dir=config.provider_log_dir,
            )
            self._send_json(200, turn)
            return
        if path.startswith("/api/export/"):
            turn_id = unquote(path[len("/api/export/"):])
            if not valid_turn_id(turn_id):
                self._send_json(400, {"error": "无效的回合 ID"})
                return
            turn_path = find_turn_path(config.log_dir, turn_id)
            if turn_path is None:
                self._send_json(404, {"error": "未找到回合", "id": turn_id})
                return
            show_titles = self._show_titles(query)
            turn = analyze_turn(
                turn_path,
                turn_id=turn_id,
                show_titles=show_titles,
                t3_logs=config.t3_logs,
                provider_log_dir=config.provider_log_dir,
            )
            body = render_report_html(turn).encode("utf-8")
            filename = f"acp-report-{re.sub(r'[^A-Za-z0-9._-]', '_', turn_id)}.html"
            self._send(
                200,
                body,
                "text/html; charset=utf-8",
                {"Content-Disposition": f'attachment; filename="{filename}"'},
            )
            return
        self._send_json(404, {"error": "未找到接口", "path": path})

    def _stream(self, config: InspectorConfig) -> None:
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "keep-alive")
        self.send_header("X-Accel-Buffering", "no")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        last_signature: tuple[Any, ...] | None = None
        last_ping = time.time()
        try:
            while True:
                signature = log_signature(config.log_dir)
                if signature != last_signature:
                    payload = turns_payload(config.log_dir)
                    event_name = "snapshot" if last_signature is None else "update"
                    data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
                    self.wfile.write(f"event: {event_name}\n".encode("utf-8"))
                    self.wfile.write(b"data: " + data + b"\n\n")
                    self.wfile.flush()
                    last_signature = signature
                    last_ping = time.time()
                elif time.time() - last_ping >= 15:
                    self.wfile.write(b": ping\n\n")
                    self.wfile.flush()
                    last_ping = time.time()
                time.sleep(0.3)
        except (BrokenPipeError, ConnectionResetError, OSError):
            return


def make_server(config: InspectorConfig, port: int = 18923) -> InspectorHTTPServer:
    return InspectorHTTPServer(("127.0.0.1", int(port)), config)


def run_self_tests() -> int:
    passed = 0

    def check(condition: bool, message: str) -> None:
        nonlocal passed
        if not condition:
            raise AssertionError(message)
        passed += 1

    legacy = parse_line("begin session/prompt turnId=legacy sessionId=sess-x promptLen=3", 1)
    check(legacy is not None and legacy["kind"] == "begin" and legacy["elapsed_ms"] == 0, "legacy line parsing")
    for sample in (
        "approval kind=tool",
        "permission_req session/request_permission kind=tool optionCount=2",
        "permission_res outcome kind=tool optionCount=2 decision=allow elapsedMs=12",
        "click decision=allow result=1",
        "cancel because=client",
        "confirm_read fromDB=1 comp=complete answerLen=10 emittedLen=10 authLen=10 reflowed=0",
        "stopReason=end_turn because=db-complete",
        "rename skipped reason=unchanged",
        "unknown_event foo=bar",
    ):
        event = parse_line(sample, 1)
        check(event is not None and bool(translate_event(event, False)), f"event parsing/translation: {sample}")
    check("发送者=2" in proto_summary("2:2,10:2,16:2,29:0,32:2,41:0,37:0")[0], "proto known fields")
    check(proto_summary("2:2,32:1,37:0")[2] == ["f37"], "proto undecoded field f37")
    check(
        follow_should_reset_offset((1, 2), (3, 2), 100, 200) is True,
        "follow inode/device rotation resets offset",
    )
    check(
        follow_should_reset_offset((1, 2), (1, 2), 500, 100) is True,
        "follow truncate resets offset when size shrinks",
    )
    check(
        follow_should_reset_offset(None, (1, 2), 0, 0) is False,
        "follow initial open does not reset offset",
    )
    malformed_rename = parse_line(
        "2026-12-19T10:00:00.000Z +00001ms rename broken title=super-secret source=t3",
        1,
    )
    check(malformed_rename is not None, "malformed rename parsing")
    check(
        "super-secret" not in translate_event(malformed_rename, False),
        "malformed rename fallback title redaction",
    )
    check(
        REDACTED_TITLE in redact_title_line(
            "2026-12-19T10:00:00.000Z +00001ms rename skipped reason=stale title=hidden source=t3"
        ),
        "rename skipped line title redaction",
    )

    with tempfile.TemporaryDirectory(prefix="acp-inspector-test-") as tmp:
        log_dir = Path(tmp)
        turns_dir = log_dir / "turns"
        turns_dir.mkdir(parents=True)
        real_lines = [
            "2026-12-19T09:09:08.493Z +00001ms begin session/prompt turnId=a3f3a728 sessionId=sess_b626e44c-98a chatUUID= promptLen=11925 replySource=auto tailHoldback=24 dbSettle=2 dbCompleteSettle=0.15 dbThoughts=1",
            "2026-12-19T09:09:20.345Z +11852ms send_prompt elapsedMs=11848 ok=1",
            "2026-12-19T09:09:20.348Z +11856ms baseline chatUUID=c_9a66bb71d5777834 dbValid=- dbIdx=- dbPK=- axCount=-",
            "2026-12-19T09:09:20.628Z +12136ms baseline chatUUID=c_9a66bb71d5777834 dbValid=1 dbIdx=2 dbPK=254 axCount=1",
            "2026-12-19T09:09:20.629Z +12136ms emit_thought chunkLen=35 totalThought=35 chunkIdx=1",
            "2026-12-19T09:09:20.629Z +12137ms obs opt=1 src=db stop=1 comp=streaming signal=streaming deliv=delivered(index:2) goal=running rows=1 answerLen=0 emittedLen=0 authLen=0 held=0 thLen=35 wait=0 card=- lw=0 db=pk=254 opt=1 idx=2 rows=1 act=1 comp=partial seg=unspecified stopped=0 abort=unspecified deliv=delivered(index:2) wait=0 consent=0 elicit=0 goal=running thChars=35 v=2:2,10:2,32:1,37:0",
            "2026-12-19T09:09:25.546Z +17053ms emit_thought chunkLen=80 totalThought=115 chunkIdx=2",
        ]
        for offset in range(5):
            real_lines.append(
                f"2026-12-19T09:09:{25 + offset:02d}.600Z +{17055 + offset * 100}ms obs opt=2 src=db stop=1 comp=streaming signal=streaming deliv=delivered(index:2) goal=running rows=1 answerLen=0 emittedLen=0 authLen=0 held=0 thLen=113 wait=0 card=- lw=0 db=pk=255 opt=2 idx=2 rows=1 act=3 comp=partial seg=unspecified stopped=0 abort=unspecified deliv=delivered(index:2) wait=0 consent=0 elicit=0 goal=running thChars=113 v=2:2,10:2,32:1,37:0"
            )
        real_lines.extend(
            [
                "2026-12-19T09:09:47.799Z +38500ms obs opt=4 src=db stop=1 comp=streaming signal=streaming deliv=delivered(index:2) goal=running rows=1 answerLen=0 emittedLen=0 authLen=0 held=0 thLen=113 wait=0 card=- lw=0 db=pk=255 opt=4 idx=2 rows=1 act=5 comp=partial seg=unspecified stopped=0 abort=unspecified deliv=delivered(index:2) wait=0 consent=0 elicit=0 goal=running thChars=113 v=2:2,10:2,32:1,37:0",
                "2026-12-19T09:09:47.800Z +38856ms emit_thought chunkLen=35 totalThought=148 chunkIdx=3",
                "2026-12-19T09:09:47.850Z +39175ms emit_answer chunkLen=109 totalEmitted=109 authLen=133 held=24 reflow=0 chunkIdx=1",
                "2026-12-19T09:09:48.000Z +40887ms diff_event kind=holdback_flush flushedChars=24 reason=calm",
                "2026-12-19T09:09:48.001Z +40891ms emit_answer chunkLen=24 totalEmitted=133 authLen=133 held=0 reflow=0 chunkIdx=2",
                "2026-12-19T09:09:48.002Z +40892ms obs opt=5 src=db stop=1 comp=streaming signal=streaming deliv=delivered(index:2) goal=running rows=1 answerLen=133 emittedLen=133 authLen=133 held=0 thLen=145 wait=0 card=- lw=1 db=pk=255 opt=5 idx=2 rows=1 act=6 comp=partial seg=unspecified stopped=0 abort=unspecified deliv=delivered(index:2) wait=0 consent=0 elicit=0 goal=running thChars=145 v=2:2,10:2,32:1,37:0",
                "2026-12-19T09:09:48.100Z +41041ms obs opt=6 src=db stop=1 comp=streaming signal=streaming deliv=delivered(index:2) goal=done rows=1 answerLen=133 emittedLen=133 authLen=133 held=0 thLen=145 wait=0 card=- lw=1 db=pk=255 opt=6 idx=2 rows=1 act=7 comp=partial seg=unspecified stopped=0 abort=unspecified deliv=delivered(index:2) wait=0 consent=0 elicit=0 goal=done thChars=145 v=2:2,10:2,32:1,37:0",
                "2026-12-19T09:09:51.614Z +43122ms confirm_read fromDB=1 comp=complete answerLen=133 emittedLen=133 authLen=133 reflowed=0",
                "2026-12-19T09:09:51.620Z +43127ms stopReason=end_turn because=db-complete obs opt=7 src=db stop=0 comp=complete signal=complete deliv=delivered(index:2) goal=done rows=1 answerLen=133 emittedLen=133 authLen=133 held=0 thLen=145 wait=0 card=- lw=1 db=pk=255 opt=7 idx=2 rows=1 act=7 comp=complete seg=unspecified stopped=0 abort=unspecified deliv=delivered(index:2) wait=0 consent=0 elicit=0 goal=done thChars=145 v=2:2,10:2,32:2,37:0",
                "2026-12-19T09:09:51.621Z +43129ms end stopReason=end_turn because=db-complete elapsedMs=43129 polls=156 answerChunks=2 thoughtChunks=3 reflows=1 emittedLen=133 authLen=145 thoughtLen=145 src=db",
                "2026-12-19T09:09:51.627Z +43135ms rename applied chat=c_9a66bb71d5777834 title=<img src=x onerror=alert(1)> source=t3",
            ]
        )
        real_path = turns_dir / "20261219-090908-492-a3f3a728.log"
        real_path.write_text("\n".join(real_lines) + "\n", encoding="utf-8")

        test_path = turns_dir / "20261219-080000-000-chat-test.log"
        test_path.write_text(
            "\n".join(
                [
                    "2026-12-19T08:00:00.000Z +00001ms begin session/prompt turnId=chat-test sessionId=sess-unit-1 chatUUID= promptLen=5 replySource=auto tailHoldback=24 dbSettle=2 dbCompleteSettle=0.15 dbThoughts=1",
                    "2026-12-19T08:00:00.001Z +00002ms send_prompt elapsedMs=1 ok=1",
                    "2026-12-19T08:00:00.002Z +00003ms baseline chatUUID=chat-close-1 dbValid=- dbIdx=- dbPK=- axCount=-",
                    "2026-12-19T08:00:00.003Z +00004ms emit_answer chunkLen=4 totalEmitted=4 authLen=4 held=0 reflow=0 chunkIdx=1",
                    "2026-12-19T08:00:00.004Z +00005ms end stopReason=end_turn because=copy-settled elapsedMs=5 polls=1 answerChunks=1 thoughtChunks=0 reflows=0 emittedLen=4 authLen=4 thoughtLen=0 src=ax",
                ]
            )
            + "\n",
            encoding="utf-8",
        )
        active_path = turns_dir / "20261219-080500-000-active.log"
        active_path.write_text(
            "\n".join(
                [
                    "2026-12-19T08:05:00.000Z +00001ms begin session/prompt turnId=active sessionId=sess_active chatUUID=c_active promptLen=10 replySource=auto tailHoldback=24 dbSettle=2 dbCompleteSettle=0.15 dbThoughts=1",
                    "2026-12-19T08:05:00.100Z +00002ms send_prompt elapsedMs=2 ok=1",
                ]
            )
            + "\n",
            encoding="utf-8",
        )

        real_turn = analyze_turn(real_path, "real", show_titles=False, t3_logs=False)
        check(real_turn["isTestTraffic"] is False, "real traffic classification")
        check(real_turn["read"]["act_progression"] == "1 → 3 → 5 → 6 → 7", "act progression")
        check(real_turn["read"]["lw_transition"] == "0 → 1", "lw transition")
        check("f37" in real_turn["read"]["undecoded_fields"], "undecoded f37 in read model")
        check(any(e["type"] == "heartbeat" and e["count"] >= 5 for e in real_turn["timeline"]), "heartbeat folding")
        check(any("持续轮询等待" in e.get("summary", "") for e in real_turn["timeline"]), "heartbeat Chinese summary")
        check(real_turn["maxSilentGapMs"] >= 20000 and real_turn["maxSilentGapActIncreased"], "silent gap + act increase")
        check([p["label"] for p in real_turn["phases"]] == ["发送提示词到 Gemini", "等待首个响应", "思考与内部工具执行", "流式正文输出", "收尾与完成确认"], "phase labels")
        check(sum(p["duration_ms"] for p in real_turn["phases"]) == real_turn["elapsed_ms"], "phase waterfall sum")
        check(real_turn["dropped"] and any("静默工具活动窗口" in x for x in real_turn["dropped"]), "dropped silent window")
        check(any(d["severity"] == "warn" and "发送" in d["title"] for d in real_turn["diagnostics"]), "slow send diagnostic")
        check(any(d["severity"] == "warn" and "静默" in d["title"] for d in real_turn["diagnostics"]), "silent gap diagnostic")
        check(any(d["severity"] == "warn" and "未解码" in d["title"] for d in real_turn["diagnostics"]), "undecoded diagnostic")
        check(any(d["severity"] == "warn" and "截断" in d["title"] for d in real_turn["diagnostics"]), "truncation diagnostic")
        check(any(d["severity"] == "info" and "重排" in d["title"] for d in real_turn["diagnostics"]), "reflow diagnostic")
        check(any(d["severity"] == "info" and "轻量 AX" in d["title"] for d in real_turn["diagnostics"]), "lw=1 diagnostic")
        check("alert(1)" not in real_turn["raw_lines"][-1], "default title redaction in raw lines")
        check(REDACTED_TITLE in real_turn["timeline"][-1]["summary"], "default title redaction in summary")

        revealed = analyze_turn(real_path, "real", show_titles=True, t3_logs=False)
        check("alert(1)" in revealed["raw_lines"][-1], "opt-in title reveal")
        check("alert(1)" in revealed["timeline"][-1]["summary"], "opt-in title reveal in summary")

        test_turn = analyze_turn(test_path, "test", show_titles=False, t3_logs=False)
        check(test_turn["isTestTraffic"] is True, "chat- test classification")
        check(any(d["severity"] == "warn" and "AX" in d["title"] for d in test_turn["diagnostics"]), "AX fallback diagnostic")
        active_turn = analyze_turn(active_path, "active", show_titles=False, t3_logs=False)
        check(active_turn["in_progress"] is True, "in-progress detection")
        check(any(d["severity"] == "info" and "进行中" in d["title"] for d in active_turn["diagnostics"]), "in-progress diagnostic")

        script = str(Path(__file__).resolve())
        latest_cmd = [sys.executable, script, "--log-dir", str(log_dir), "--latest", "--no-t3-logs"]
        latest_proc = subprocess.run(latest_cmd, capture_output=True, text=True, timeout=30)
        check(latest_proc.returncode == 0, "CLI --latest exit code")
        check("回合摘要" in latest_proc.stdout and "体验体检" in latest_proc.stdout, "CLI --latest Chinese output")
        check("持续轮询等待" in latest_proc.stdout, "CLI --latest folded heartbeat")
        file_proc = subprocess.run(
            [sys.executable, script, "--log-dir", str(log_dir), "--file", str(real_path), "--no-t3-logs"],
            capture_output=True,
            text=True,
            timeout=30,
        )
        check(file_proc.returncode == 0 and "读到什么" in file_proc.stdout, "CLI --file")
        json_proc = subprocess.run(
            [sys.executable, script, "--log-dir", str(log_dir), "--latest", "--json", "--no-t3-logs"],
            capture_output=True,
            text=True,
            timeout=30,
        )
        parsed_json = json.loads(json_proc.stdout)
        check(parsed_json["id"] == "20261219-090908-492-a3f3a728", "CLI --json latest selection")
        check(parsed_json["maxSilentGapMs"] >= 20000, "CLI --json content")

        config = InspectorConfig(log_dir=log_dir, t3_logs=False)
        server = make_server(config, 0)
        port = server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            import urllib.error
            import urllib.request

            base = f"http://127.0.0.1:{port}"

            def get(path: str) -> tuple[int, str, bytes]:
                try:
                    with urllib.request.urlopen(base + path, timeout=10) as response:
                        return response.status, response.headers.get("Content-Type", ""), response.read()
                except urllib.error.HTTPError as error:
                    return error.code, error.headers.get("Content-Type", ""), error.read()

            status, content_type, body = get("/")
            index_text = body.decode("utf-8")
            check(status == 200 and "text/html" in content_type, "HTTP /")
            check(APP_TITLE in index_text and "EventSource" in index_text and "const esc" in index_text, "HTTP UI content")
            check("cdn." not in index_text.lower(), "no external CDN in UI")
            status, _, body = get("/api/turns")
            turns_json = json.loads(body)
            check(status == 200 and turns_json["total"] >= 3, "HTTP /api/turns")
            check(turns_json["real_count"] >= 1, "HTTP /api/turns real count")
            status, _, body = get("/api/turn/20261219-090908-492-a3f3a728")
            turn_json = json.loads(body)
            check(status == 200 and turn_json["id"] == "20261219-090908-492-a3f3a728", "HTTP /api/turn/<id>")
            check("file_path" not in turn_json, "HTTP turn JSON omits file_path")
            check("file_name" in turn_json, "HTTP turn JSON keeps file_name")
            check("alert(1)" not in json.dumps(turn_json, ensure_ascii=False), "HTTP turn default redaction")
            status, _, body = get("/api/turn/20261219-090908-492-a3f3a728?show_titles=1")
            turn_revealed = json.loads(body)
            check(status == 200 and "alert(1)" in json.dumps(turn_revealed, ensure_ascii=False), "HTTP turn reveal")
            status, _, body = get("/api/export/20261219-090908-492-a3f3a728?show_titles=1")
            export_text = body.decode("utf-8")
            check(status == 200 and "&lt;img" in export_text, "HTTP export escapes HTML")
            check("<img src=x" not in export_text, "HTTP export XSS escaping")
            status, _, body = get("/api/export/20261219-090908-492-a3f3a728")
            export_redacted = body.decode("utf-8")
            check(status == 200 and "alert(1)" not in export_redacted, "HTTP export default redaction")

            for traversal_path in (
                "/api/turn/..%2Fetc%2Fpasswd",
                "/api/turn/../last-turn.log",
                "/api/export/..%2Ffoo",
                "/api/turn/",
            ):
                trav_status, _, trav_body = get(traversal_path)
                check(
                    trav_status in (400, 404),
                    f"HTTP path traversal blocked: {traversal_path} -> {trav_status}",
                )
                body_text = trav_body.decode("utf-8", errors="replace")
                check(
                    "/etc/passwd" not in body_text and "root:" not in body_text,
                    f"HTTP path traversal does not leak filesystem: {traversal_path}",
                )
        finally:
            server.shutdown()
            server.server_close()

    print(f"自检通过（{passed} 项断言）")
    return 0


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="零依赖、只读的 ACP TurnLog 中文观测面板"
    )
    parser.add_argument(
        "--log-dir",
        default=os.environ.get("GEMINI_TASK_ACP_LOG_DIR") or str(DEFAULT_LOG_DIR),
        help="TurnLog 目录（默认 ~/.config/gemini-task-acp 或 GEMINI_TASK_ACP_LOG_DIR）",
    )
    parser.add_argument("--port", type=int, default=18923, help="HTTP 端口（默认 18923，仅绑定 127.0.0.1）")
    parser.add_argument("--open", action="store_true", help="启动 Web 面板后打开浏览器")
    parser.add_argument("--no-t3-logs", action="store_true", help="不读取 T3 provider 日志")
    parser.add_argument("--show-titles", action="store_true", help="显示 rename applied 的标题原文")
    parser.add_argument("--latest", action="store_true", help="在终端查看最新真实回合")
    parser.add_argument("--include-tests", action="store_true", help="--latest 时包含测试/合成流量")
    parser.add_argument("--file", metavar="PATH", help="检查指定 TurnLog 文件")
    parser.add_argument("--follow", action="store_true", help="实时跟踪 last-turn.log")
    parser.add_argument("--export", metavar="OUT.html", help="导出独立 HTML 报告（配合 --file 或 --latest）")
    parser.add_argument("--json", action="store_true", help="输出解析后的 JSON（配合 --file 或 --latest）")
    parser.add_argument("--self-test", action="store_true", help="运行内置自检")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if args.self_test:
        try:
            return run_self_tests()
        except AssertionError as error:
            print(f"自检失败：{error}", file=sys.stderr)
            return 1
        except Exception as error:
            print(f"自检异常：{error}", file=sys.stderr)
            return 1

    log_dir = Path(args.log_dir).expanduser()
    provider_dir = DEFAULT_PROVIDER_LOG_DIR
    config = InspectorConfig(
        log_dir=log_dir,
        show_titles=args.show_titles,
        t3_logs=not args.no_t3_logs,
        provider_log_dir=provider_dir,
    )

    if args.follow:
        follow_path = log_dir / "last-turn.log"
        try:
            follow_log(follow_path, show_titles=args.show_titles)
        except KeyboardInterrupt:
            print("\n已停止跟踪。")
        return 0

    if args.latest or args.file or args.export or args.json:
        if args.export and not args.file and not args.latest:
            args.latest = True
        if args.json and not args.file and not args.latest:
            args.latest = True
        if args.file:
            path = Path(args.file).expanduser()
            if not path.is_file():
                print(f"找不到 TurnLog 文件：{path}", file=sys.stderr)
                return 1
            turn_id = path.stem
        else:
            chosen = choose_latest_turn(log_dir, include_tests=args.include_tests)
            if chosen is None:
                print(f"未找到 TurnLog 文件：{log_dir}", file=sys.stderr)
                return 1
            _, path = chosen
            turn_id = path.stem if path.name != "last-turn.log" else "last-turn"
        turn = analyze_turn(
            path,
            turn_id=turn_id,
            show_titles=args.show_titles,
            t3_logs=not args.no_t3_logs,
            provider_log_dir=provider_dir,
        )
        if args.json:
            print(json.dumps(turn, ensure_ascii=False, indent=2))
            return 0
        if args.export:
            out_path = Path(args.export).expanduser()
            out_path.parent.mkdir(parents=True, exist_ok=True)
            out_path.write_text(render_report_html(turn), encoding="utf-8")
            print(f"已导出 HTML 报告：{out_path}")
            return 0
        print_turn_report(turn)
        return 0

    try:
        server = make_server(config, args.port)
    except OSError as error:
        print(f"无法启动 HTTP 服务（127.0.0.1:{args.port}）：{error}", file=sys.stderr)
        return 1
    host, port = server.server_address
    url = f"http://{host}:{port}/"
    print(f"{APP_TITLE} 已启动：{url}")
    print("仅绑定 127.0.0.1，只读访问日志目录；按 Ctrl-C 退出。")
    if args.open:
        try:
            webbrowser.open(url)
        except Exception:
            pass
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n正在关闭…")
    finally:
        server.shutdown()
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
