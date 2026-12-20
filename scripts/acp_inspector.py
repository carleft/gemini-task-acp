#!/usr/bin/env python3
"""零依赖、只读的 ACP TurnLog 中文观测面板。"""

from __future__ import annotations

import argparse
import difflib
import html
import json
import os
import re
import stat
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
LAYER_PREFIX_RE = re.compile(
    r"^\[(?P<layer>[A-Za-z_][A-Za-z0-9_-]*)\](?:\s+(?P<rest>.*))?$"
)
KV_RE = re.compile(r"(?<![A-Za-z0-9_.-])([A-Za-z_][A-Za-z0-9_.-]*)=")
OBSERVATION_KINDS = ("db_change",)


@dataclass
class InspectorConfig:
    log_dir: Path
    show_titles: bool = False
    t3_logs: bool = True
    provider_log_dir: Path = DEFAULT_PROVIDER_LOG_DIR
    trace_dir: Path | None = None

    def resolved_trace_dir(self) -> Path:
        return resolve_trace_dir(self.log_dir, self.trace_dir)


def now_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def parse_iso_epoch(value: str) -> float | None:
    if not value:
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except Exception:
        return None


def ensure_utc_iso(value: Any) -> str:
    raw = str(value or "").strip()
    if not raw:
        return ""
    try:
        parsed = datetime.fromisoformat(raw.replace("Z", "+00:00"))
    except Exception:
        return raw
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return (
        parsed.astimezone(timezone.utc)
        .isoformat(timespec="milliseconds")
        .replace("+00:00", "Z")
    )


def parse_archive_stamp_utc(stem: str) -> str:
    match = re.match(
        r"^(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})-(\d{3})", str(stem or "")
    )
    if not match:
        return ""
    try:
        parsed = datetime(
            int(match.group(1)),
            int(match.group(2)),
            int(match.group(3)),
            int(match.group(4)),
            int(match.group(5)),
            int(match.group(6)),
            int(match.group(7)) * 1000,
            tzinfo=timezone.utc,
        )
    except ValueError:
        return ""
    return parsed.isoformat(timespec="milliseconds").replace("+00:00", "Z")


def fmt_local_datetime(value: Any, with_date: bool = True) -> str:
    raw = str(value or "").strip()
    if not raw:
        return "-"
    epoch = parse_iso_epoch(raw)
    if epoch is None:
        return raw
    local = datetime.fromtimestamp(epoch, tz=timezone.utc).astimezone()
    return local.strftime("%Y-%m-%d %H:%M:%S" if with_date else "%H:%M:%S")


def fmt_local_time(value: Any) -> str:
    return fmt_local_datetime(value, with_date=False)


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
    source_match = re.search(r"(?:^|\s)source=(\S+)", tail)
    if source_match:
        fields["source"] = source_match.group(1)
    reason_match = re.search(r"(?:^|\s)reason=(\S+)", tail)
    if reason_match:
        fields["reason"] = reason_match.group(1)
    title_len_match = re.search(r"(?:^|\s)titleLen=(\d+)", tail)
    if title_len_match:
        fields["titleLen"] = title_len_match.group(1)
    elif " title=" in tail:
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
    if not stamped:
        return None
    iso = stamped.group("iso") or ""
    elapsed = int(stamped.group("elapsed") or 0)
    prefixed = stamped.group("kind") or ""
    if stamped.group("rest"):
        prefixed = f"{prefixed} {stamped.group('rest')}"
    layer_match = LAYER_PREFIX_RE.match(prefixed.strip())
    if not layer_match:
        return None
    layer = layer_match.group("layer") or ""
    remainder = (layer_match.group("rest") or "").strip()
    tid_match = re.match(r"^turnId=(\S+)(?:\s+|$)", remainder)
    if not tid_match:
        return None
    turn_id = tid_match.group(1)
    remainder = remainder[tid_match.end():]
    seq_match = re.match(r"^obsSeq=(\d+)(?:\s+|$)", remainder)
    if not seq_match:
        return None
    obs_seq = int(seq_match.group(1))
    remainder = remainder[seq_match.end():]
    parts = remainder.strip().split(None, 1)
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
        "layer": layer,
        "turn_id": turn_id,
        "obs_seq": obs_seq,
    }
    if kind == "db_change":
        event["obs"] = parse_kv(rest)
        event["fields"] = dict(event["obs"])
    elif kind == "rename":
        event["fields"] = parse_rename_rest(rest)
    else:
        event["fields"] = parse_kv(rest)
    return event


def redact_title_in_text(text: str) -> str:
    if " titleLen=" in text:
        return text
    if " title=" not in text:
        return text
    start = text.find(" title=") + len(" title=")
    end = text.rfind(" source=")
    if end < start:
        end = len(text)
    return text[:start] + REDACTED_TITLE + text[end:]


def redact_title_line(line: str) -> str:
    if "rename" not in line:
        return line
    if " titleLen=" in line:
        return line
    if " title=" not in line:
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
    "db-pending": "DB（等待新行）",
    "-": "未知",
    "": "未知",
}

COMP_CN = {
    "streaming": "流式中",
    "complete": "已完成",
    "stopped": "已停止",
    "unknown": "未知",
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
    "db-settled": "DB 已稳定",
    "db-stopped": "DB 已停止",
    "empty-settled": "空回复已稳定",
    "db-stopped-empty": "DB 停止且空回复",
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
    "no-user-row": "等待用户消息入库",
    "awaiting-assistant-row": "已见用户行，等待助手回复入库",
    "no-user-row-timeout": "超时：未见新用户消息入库",
    "no-assistant-row-timeout": "超时：未见助手回复入库",
    "permission-click": "审批按钮点击失败",
    "": "未知",
}

DB_DIAG_CN = {
    "no-new-row": "未见新行（旧版诊断）",
    "no-user-row": "等待用户消息入库",
    "awaiting-assistant-row": "已见用户行，等待助手回复入库",
    "no-user-row-timeout": "超时：未见新用户消息入库",
    "no-assistant-row-timeout": "超时：未见助手回复入库",
}

DIFF_KIND_CN = {
    "hold": "暂缓发送",
    "glitch": "忽略异常回退",
    "reflow": "正文重排",
    "resync": "尾部锚点重同步",
    "holdback_flush": "刷新尾部保留",
}

PRESENTER_STREAM_CN = {
    "thought": "思考",
    "status": "状态",
    "answer": "正文",
    "toolCall": "工具调用",
    "image": "图片",
}

PRESENTER_DROP_REASON_CN = {
    "late_thought_after_answer": "正文已发后才到达的思考",
    "late_status_after_answer": "正文已发后才到达的状态",
    "duplicate_cross_source": "与另一来源（f21/f31）步骤文案重复",
    "duplicate_status": "重复状态",
    "empty_status": "空状态",
    "duplicate_thought": "重复思考",
    "suppressed_f31_status": "f31 状态进度已抑制（仅保留 f21 思考）",
    "duplicate_image_content": "同回合已发送相同图片内容（按内容哈希去重）",
    "undeliverable_image": "图片无法投递",
    "unsupported_image": "客户端不支持图片",
}

EXPECTED_DROP_REASONS = ("suppressed_f31_status", "duplicate_image_content")

TOOL_KIND_CN = {
    "search": "搜索",
    "fetch": "获取",
    "read": "读取",
    "edit": "编辑",
    "delete": "删除",
    "move": "移动",
    "execute": "执行",
    "other": "其他",
}

TOOL_STATUS_CN = {
    "pending": "等待中",
    "in_progress": "进行中",
    "completed": "已完成",
    "cancelled": "已取消",
    "failed": "失败",
}

IMAGE_RENDER_MODE_CN = {
    "markdown_url": "Markdown 链接",
    "markdown_file": "Markdown 本地文件",
    "acp_image_block": "ACP 图片块",
}

IMAGE_SELECTION_CN = {
    "db_row": "按DB行定位",
    "db_conv_idx": "按会话图序定位",
    "miss": "未挂载延后",
    "chat_mismatch": "会话未匹配",
    "no_address": "无DB地址",
}

ENGINE_EVENT_CN = {
    "phase_change": "阶段切换",
    "flush": "刷新尾部",
    "finish": "完成收尾",
    "turn_ended": "回合结束",
    "confirm_read": "确认读取",
    "cancel": "取消回合",
    "fail": "失败",
    "permission_required": "等待授权",
    "tool_call": "工具调用",
    "tool_call_update": "工具调用更新",
    "image": "生成图片",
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


def db_diag_cn(value: Any) -> str:
    text = str(value or "").strip()
    return DB_DIAG_CN.get(text, text)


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


def tool_kind_cn(value: Any) -> str:
    text = str(value or "")
    return TOOL_KIND_CN.get(text, text or "未知")


def tool_status_cn(value: Any) -> str:
    text = str(value or "")
    return TOOL_STATUS_CN.get(text, text or "未知")


def image_render_mode_cn(value: Any) -> str:
    text = str(value or "")
    return IMAGE_RENDER_MODE_CN.get(text, text or "未知")


DATA_IMAGE_RE = re.compile(r"data:image/[A-Za-z0-9.+-]+;base64,", re.IGNORECASE)
BASE64_RUN_RE = re.compile(r"[A-Za-z0-9+/]{200,}={0,2}")
BASE64_KEYS = ("data", "imageData", "imageDataBase64", "base64", "image_data")


def _iter_string_values(value: Any, key_path: str = ""):
    if isinstance(value, dict):
        for key, item in value.items():
            child = f"{key_path}.{key}" if key_path else str(key)
            yield from _iter_string_values(item, child)
    elif isinstance(value, list):
        for index, item in enumerate(value):
            yield from _iter_string_values(item, f"{key_path}[{index}]")
    elif isinstance(value, str):
        yield key_path, value


def detect_base64_leaks(value: Any) -> list[str]:
    """Detect base64 image payloads in trace/log values (metadata must stay text-free)."""
    leaks: list[str] = []
    if isinstance(value, str):
        if DATA_IMAGE_RE.search(value):
            leaks.append("data:image/ 前缀")
        match = BASE64_RUN_RE.search(value)
        if match:
            leaks.append(f"超长 base64 串（{len(match.group(0))} 字符）")
        return leaks
    for key_path, text in _iter_string_values(value):
        leaf = key_path.rsplit(".", 1)[-1].split("[", 1)[0]
        if leaf in BASE64_KEYS and len(text) >= 32:
            leaks.append(f"{key_path}（{len(text)} 字符）")
        if DATA_IMAGE_RE.search(text):
            leaks.append(f"{key_path}: data:image/ 前缀")
        match = BASE64_RUN_RE.search(text)
        if match:
            leaks.append(f"{key_path}: 超长 base64 串（{len(match.group(0))} 字符）")
    unique: list[str] = []
    for item in leaks:
        if item not in unique:
            unique.append(item)
    return unique[:5]


def _as_bool(value: Any) -> bool:
    if isinstance(value, bool):
        return value
    return str(value or "").strip().lower() in ("1", "true", "yes", "on")


def _count_lines(value: Any) -> int:
    if isinstance(value, list):
        return len([item for item in value if str(item).strip()])
    if isinstance(value, bool):
        return 0
    if isinstance(value, int):
        return max(0, value)
    if isinstance(value, str) and value.strip():
        return len([line for line in value.splitlines() if line.strip()])
    return 0


def _lines_text(value: Any) -> str:
    if isinstance(value, list):
        return "\n\n".join(str(item) for item in value)
    if isinstance(value, str):
        return value
    return ""


def _remy_status_count_from_obs(obs: dict[str, Any] | None) -> int:
    if not obs:
        return 0
    raw = obs.get("remyStatusLines")
    if raw not in (None, ""):
        count = _count_lines(raw)
        if count:
            return count
    for key in ("remyLines", "remyStatusCount"):
        value = as_int(obs.get(key), 0) or 0
        if value:
            return value
    return 0


def event_layer_prefix(event: dict[str, Any]) -> str:
    parts: list[str] = []
    layer = str(event.get("layer") or "")
    if layer:
        parts.append(f"[{layer}]")
    obs_seq = event.get("obs_seq")
    if obs_seq is not None:
        parts.append(f"obs#{obs_seq}")
    return (" ".join(parts) + " ") if parts else ""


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
    parts: list[str] = []
    if obs.get("changed") not in (None, ""):
        parts.append("状态有变化" if str(obs.get("changed")) == "1" else "状态无变化")
    parts.extend([
        f"来源 {src_cn(obs.get('src'))}",
        f"停止按钮={'可见' if str(obs.get('stop')) == '1' else '不可见'}",
        f"完整度 {comp_cn(obs.get('comp'))}",
        f"信号 {comp_cn(obs.get('signal'))}",
        f"投递 {deliv_cn(obs.get('deliv'))}",
        f"目标 {goal_cn(obs.get('goal'))}",
    ])
    if obs.get("rows") not in (None, ""):
        parts.append(f"行数 {obs.get('rows')}")
    if obs.get("act") not in (None, ""):
        parts.append(f"活动块 act={obs.get('act')}")
    if obs.get("idx") not in (None, "", "-"):
        parts.append(f"idx={obs.get('idx')}")
    if obs.get("answerLen") is not None:
        parts.append(
            f"正文 {obs.get('answerLen')} 字，已发 {obs.get('emittedLen', '-')}/"
            f"权威 {obs.get('authLen', '-')}（暂留 {obs.get('held', '-')}）"
        )
    if obs.get("thLen") is not None:
        parts.append(f"思考 {obs.get('thLen')} 字")
    if obs.get("remyLines") not in (None, ""):
        remy_text = f"Remy 状态 {obs.get('remyLines')} 行"
        if obs.get("remyChars") not in (None, ""):
            remy_text += f" / {obs.get('remyChars')} 字"
        parts.append(remy_text)
    if obs.get("tools") not in (None, ""):
        parts.append(f"工具调用 {obs.get('tools')}")
    if obs.get("images") not in (None, ""):
        parts.append(f"图片 {obs.get('images')}")
    if str(obs.get("wait")) == "1":
        parts.append("等待用户输入")
    if obs.get("card") not in (None, "", "-"):
        parts.append(f"审批卡 {obs.get('card')}")
    if obs.get("actionCards") not in (None, "", "0", 0):
        parts.append(f"动作卡 {obs.get('actionCards')}")
    if str(obs.get("pendingCard")) == "1":
        parts.append("⚠️ 待审批卡片")
    if obs.get("consent") not in (None, "", "0"):
        parts.append(f"授权块 {obs.get('consent')}")
    if obs.get("elicit") not in (None, "", "0"):
        parts.append(f"追问/表单块 elicit={obs.get('elicit')}")
    if obs.get("f52") not in (None, "", "0"):
        parts.append(f"后续建议 f52={obs.get('f52')}")
    if obs.get("f61") not in (None, "", "0"):
        parts.append(f"HTML 文档产物 f61={obs.get('f61')}")
    if obs.get("sources") not in (None, "", "0"):
        parts.append(f"引用来源 {obs.get('sources')}")
    if obs.get("unkF19") not in (None, "", "0", "-", "none"):
        parts.append(f"⚠️ 未知 f19 块 {obs.get('unkF19')}")
    if obs.get("opt") not in (None, "", "-"):
        parts.append(f"opt={obs.get('opt')}")
    if obs.get("pk") not in (None, "", "-"):
        parts.append(f"pk={obs.get('pk')}")
    if obs.get("v"):
        proto_text, _, _ = proto_summary(str(obs.get("v")))
        if proto_text:
            parts.append(f"protobuf：{proto_text}")
    diag_raw = str(obs.get("diag") or obs.get("diagnostic") or "").strip()
    if diag_raw and diag_raw not in ("-", "none"):
        mapped = db_diag_cn(diag_raw)
        if mapped != diag_raw:
            parts.append(f"诊断：{mapped}（{diag_raw}）")
        else:
            parts.append(f"诊断：{diag_raw}")
    if obs.get("error"):
        err_raw = str(obs.get("error")).strip()
        mapped = db_diag_cn(err_raw)
        if mapped != err_raw:
            parts.append(f"错误：{mapped}（{err_raw}）")
        else:
            parts.append(f"错误：{err_raw}")
    if str(obs.get("err")) == "1":
        parts.append("读取错误")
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
            f"DB 静默 {fields.get('dbSettle', '-')}s / "
            f"完成静默 {fields.get('dbCompleteSettle', '-')}s"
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
    if kind == "db_change":
        summary = obs_summary(obs or {})
        if str((obs or {}).get("changed")) == "1":
            return f"DB 变化：{summary}"
        return f"DB 轮询：{summary}"
    if kind == "diff_decision":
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
                f"当前长度 {fields.get('curLen', '-')} 字"
            )
        if diff_kind == "resync":
            return (
                f"{label}：共享前缀 {fields.get('shared', '-')} 字，"
                f"已发 {fields.get('prevEmitted', '-')} -> {fields.get('emittedLen', '-')} 字，"
                f"当前长度 {fields.get('curLen', '-')} 字"
            )
        if diff_kind == "hold":
            return (
                f"{label}：共享前缀 {fields.get('shared', '-')} 字，"
                f"已发 {fields.get('prevEmitted', '-')} 字，当前 {fields.get('curLen', '-')} 字，"
                f"暂留 {fields.get('held', '-')} 字"
            )
        if diff_kind == "glitch":
            return (
                f"{label}：当前 {fields.get('curLen', '-')} 字，"
                f"已发 {fields.get('emittedLen', '-')} / 权威 {fields.get('authLen', '-')}"
            )
        return f"{label}：{event.get('rest', '')}"
    if kind == "phase_change":
        return (
            f"阶段切换：{fields.get('from', '-')} → {fields.get('to', '-')}"
            f"（原因：{because_cn(fields.get('reason'))}）"
        )
    if kind == "presenter_emit":
        stream = str(fields.get("stream", ""))
        stream_cn = PRESENTER_STREAM_CN.get(stream, stream or "未知")
        return (
            f"呈现器发送{stream_cn}块 #{fields.get('chunkIdx', '-')} → "
            f"{fields.get('client', '-')}：{fields.get('textLen', '-')} 字"
            f"（累计 {fields.get('totalLen', '-')} 字，"
            f"id={fields.get('messageId', '-')}，来源 {fields.get('source', '-')}，"
            f"重排={'是' if fields.get('reflowed') == '1' else '否'}）"
        )
    if kind == "presenter_drop":
        stream = str(fields.get("stream", ""))
        stream_cn = PRESENTER_STREAM_CN.get(stream, stream or "未知")
        reason = str(fields.get("reason", ""))
        reason_cn = PRESENTER_DROP_REASON_CN.get(reason, reason or "未知")
        image_key_suffix = (
            f"，imageKey={fields.get('imageKey')}"
            if fields.get("imageKey")
            else ""
        )
        if reason in EXPECTED_DROP_REASONS:
            return (
                f"呈现器抑制{stream_cn}块（原因：{reason_cn}）："
                f"{fields.get('textLen', '-')} 字，来源 {fields.get('source', '-')}，"
                f"客户端 {fields.get('client', '-')}，id={fields.get('messageId', '-')}"
                f"{image_key_suffix}"
            )
        return (
            f"⚠️ 呈现器丢弃{stream_cn}块（原因：{reason_cn}）："
            f"{fields.get('textLen', '-')} 字，来源 {fields.get('source', '-')}，"
            f"客户端 {fields.get('client', '-')}，id={fields.get('messageId', '-')}"
            f"{image_key_suffix}"
        )
    if kind == "acp_send":
        send_kind = str(fields.get("kind", ""))
        label = ACP_KIND_CN.get(send_kind, send_kind or "未知")
        source = str(fields.get("source", "") or "")
        if send_kind in ("tool_call", "tool_call_update"):
            return (
                f"发给 T3 {label}（{send_kind}）："
                f"id=…{fields.get('toolCallIdSuffix', '-')}"
                f"（长度 {fields.get('toolCallIdLen', '-')}），"
                f"类型 {tool_kind_cn(fields.get('toolKind'))}（{fields.get('toolKind', '-')}），"
                f"状态 {tool_status_cn(fields.get('status'))}（{fields.get('status', '-')}），"
                f"来源 {source or '-'}"
            )
        if source == "image" or fields.get("renderMode"):
            return (
                f"发给 T3 {label}（{send_kind}，图片）："
                f"imageKey={fields.get('imageKey', '-')}，"
                f"mimeType={fields.get('mimeType', '-')}，"
                f"大小 {fields.get('byteSize', '-')} 字节，"
                f"渲染模式 {image_render_mode_cn(fields.get('renderMode'))}"
                f"（{fields.get('renderMode', '-')}），来源 {source or '-'}"
            )
        return (
            f"发给 T3 {label}（{send_kind}）：{fields.get('textLen', '-')} 字，"
            f"累计 {fields.get('cumulativeLen', '-')} 字，"
            f"来源 {source or '-'}，id={fields.get('messageId', '-')}，"
            f"重排={'是' if fields.get('reflowed') == '1' else '否'}"
        )
    if kind == "image_export":
        result = str(fields.get("result", "-"))
        result_cn = {
            "ok": "成功",
            "miss": "未命中",
            "cancelled": "已取消",
        }.get(result, result)
        extra = ""
        selection = str(fields.get("selection", "") or "")
        if selection:
            selection_cn = IMAGE_SELECTION_CN.get(selection, selection)
            extra += f"，定位 {selection_cn}（{selection}）"
        if fields.get("cards") not in (None, ""):
            extra += f"，AX 卡片 {fields.get('cards')}"
        if fields.get("dbTotal") not in (None, ""):
            extra += f"，DB 总图 {fields.get('dbTotal')}"
        if fields.get("targetIdx") not in (None, ""):
            extra += f"，目标索引 {fields.get('targetIdx')}"
        if fields.get("minIdx") not in (None, ""):
            extra += f"，最小索引 {fields.get('minIdx')}"
        if fields.get("mimeType"):
            extra += f"，mimeType={fields.get('mimeType')}"
        if fields.get("byteSize") is not None:
            extra += f"，大小 {fields.get('byteSize')} 字节"
        if fields.get("ms") is not None:
            extra += f"，耗时 {fmt_duration(as_int(fields.get('ms'), 0))}"
        if fields.get("deferred") is not None and _as_bool(fields.get("deferred")):
            extra += "，延后导出（deferred）"
        if fields.get("retry") is not None and _as_bool(fields.get("retry")):
            extra += "，重试（retry）"
        return f"AX 图片导出：{result_cn}（{result}）{extra}"
    if kind == "observe":
        return (
            f"AX 观察：耗时 {fmt_duration(as_int(fields.get('ms'), 0))}，"
            f"停止按钮={'可见' if fields.get('stop') == '1' else '不可见'}，"
            f"授权块={'是' if fields.get('consent') == '1' else '否'}，"
            f"来源 {src_cn(fields.get('src'))}"
        )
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
        outcome = str(fields.get("outcome", "") or "")
        outcome_cn = {
            "selected": "已选择",
            "cancelled": "已取消",
            "no_response_or_failed": "无响应/失败",
        }.get(outcome, outcome)
        prefix = f"{outcome_cn}，" if outcome_cn else ""
        return (
            f"授权结果：{prefix}类型 {fields.get('kind', '-')}，"
            f"选项数 {fields.get('optionCount', '-')}，"
            f"决策 {decision}，耗时 {fmt_duration(as_int(fields.get('elapsedMs'), 0))}"
        )
    if kind == "click":
        decision = "允许" if fields.get("decision") == "allow" else "拒绝"
        result_raw = str(fields.get("result", "")).lower()
        result = "成功" if result_raw in ("1", "true", "yes", "ok") else "未成功"
        reason = str(fields.get("reason", "") or "").strip()
        suffix = f"，原因 {reason}" if result == "未成功" and reason else ""
        return f"点击审批按钮：{decision}，结果 {result}{suffix}"
    if kind == "cancel":
        return f"取消回合：原因 {because_cn(fields.get('because'))}"
    if kind == "confirm_read":
        return (
            f"确认读取：来源 {'DB' if fields.get('fromDB') == '1' else '未知'}，"
            f"完整度 {comp_cn(fields.get('comp'))}，正文 {fields.get('answerLen', '-')} 字，"
            f"已发 {fields.get('emittedLen', '-')} / 权威 {fields.get('authLen', '-')}，"
            f"重排={'是' if fields.get('reflowed') == '1' else '否'}"
        )
    if kind in ("tool_call", "tool_call_update"):
        label = "工具调用" if kind == "tool_call" else "工具调用更新"
        return (
            f"{label}（{kind}）：id=…{fields.get('toolCallIdSuffix', '-')}"
            f"（长度 {fields.get('toolCallIdLen', '-')}），"
            f"类型 {tool_kind_cn(fields.get('kind'))}（{fields.get('kind', '-')}），"
            f"状态 {tool_status_cn(fields.get('status'))}（{fields.get('status', '-')}），"
            f"工具总数 {fields.get('tools', '-')}"
        )
    if kind == "image":
        return (
            f"生成图片：imageKey={fields.get('imageKey', '-')}，"
            f"mimeType={fields.get('mimeType', '-')}，"
            f"大小 {fields.get('byteSize', '-')} 字节，"
            f"来源 {fields.get('block', '-')}，图片总数 {fields.get('images', '-')}"
        )
    if kind == "end":
        extra = ""
        if fields.get("statusChunks") is not None:
            extra += f" / 状态块 {fields.get('statusChunks')}"
        if fields.get("toolCalls") is not None:
            extra += f" / 工具调用 {fields.get('toolCalls')}"
        if fields.get("images") is not None:
            extra += f" / 图片 {fields.get('images')}"
        if fields.get("thoughtLen") is not None:
            extra += f"，思考 {fields.get('thoughtLen')} 字"
        return (
            f"回合结束：{stop_reason_cn(fields.get('stopReason'))}"
            f"（{fields.get('stopReason', '-')}），原因 {because_cn(fields.get('because'))}，"
            f"总耗时 {fmt_duration(as_int(fields.get('elapsedMs'), event.get('elapsed_ms', 0)))}，"
            f"轮询 {fields.get('polls', '-')} 次，正文块 {fields.get('answerChunks', '-')} / "
            f"思考块 {fields.get('thoughtChunks', '-')}{extra}，重排 {fields.get('reflows', '-')}，"
            f"已发 {fields.get('emittedLen', '-')} / 权威 {fields.get('authLen', '-')} 字，"
            f"来源 {src_cn(fields.get('src'))}"
        )
    if kind == "rename":
        action = fields.get("action", "")
        if action == "applied":
            if show_titles and fields.get("title"):
                title = str(fields.get("title"))
            elif fields.get("titleLen"):
                title = f"{fields.get('titleLen')} 字"
            else:
                title = REDACTED_TITLE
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
    if kind == "unhandled_prompt_blocks":
        has_data = fields.get("hasDataCount", fields.get("hasData", "0"))
        has_uri = fields.get("hasURICount", fields.get("hasUri", "0"))
        return (
            f"未支持输入内容块：{fields.get('count', '-')} 个，"
            f"类型 {fields.get('types', '-')}，"
            f"mime={fields.get('mimeTypes', '-')}，"
            f"含 data={has_data} / uri={has_uri}"
        )
    if kind == "prompt_attachments":
        return (
            f"输入图片附件：{fields.get('count', '-')} 张"
            f"（临时文件 {fields.get('tempCount', '0')} 张），"
            f"总大小 {fields.get('totalBytes', '-')} 字节，"
            f"mime={fields.get('mimeTypes', '-')}"
        )
    if kind == "reconcile_pending":
        return (
            f"等待尾部对账：已发 {fields.get('emittedLen', '-')} / "
            f"权威 {fields.get('authLen', '-')} 字"
        )
    return f"未知事件 {kind}：{event.get('rest', '')}"


def fold_key(obs: dict[str, Any]) -> tuple[Any, ...]:
    keys = (
        "src",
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
        "actionCards",
        "pendingCard",
        "consent",
        "elicit",
        "f52",
        "f61",
        "sources",
        "unkF19",
        "v",
        "opt",
        "changed",
        "idx",
        "remyLines",
        "remyChars",
        "err",
    )
    return tuple(str(obs.get(key, "")) for key in keys)


def build_timeline(
    events: list[dict[str, Any]], show_titles: bool
) -> list[dict[str, Any]]:
    timeline: list[dict[str, Any]] = []
    index = 0
    while index < len(events):
        event = events[index]
        if event.get("kind") not in OBSERVATION_KINDS:
            is_expected_drop = (
                event.get("kind") == "presenter_drop"
                and str((event.get("fields") or {}).get("reason", ""))
                in EXPECTED_DROP_REASONS
            )
            timeline.append(
                {
                    "type": "event",
                    "kind": event.get("kind", ""),
                    "elapsed_ms": event.get("elapsed_ms", 0),
                    "iso": event.get("iso", ""),
                    "summary": translate_event(event, show_titles),
                    "raw": event_raw(event, show_titles),
                    "layer": event.get("layer", ""),
                    "turn_id": event.get("turn_id", ""),
                    "obs_seq": event.get("obs_seq"),
                    "expected_drop": is_expected_drop,
                }
            )
            index += 1
            continue
        key = fold_key(event.get("obs") or {})
        end = index + 1
        while (
            end < len(events)
            and events[end].get("kind") in OBSERVATION_KINDS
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
                    "iso": group[0].get("iso", ""),
                    "summary": (
                        f"持续轮询等待 {fmt_duration(duration_ms)}"
                        f"（共 {len(group)} 次心跳，状态无变化）"
                    ),
                    "raw_lines": [event_raw(item, show_titles) for item in group],
                    "layer": group[0].get("layer", ""),
                    "turn_id": group[0].get("turn_id", ""),
                    "obs_seq": group[0].get("obs_seq"),
                    "kind": group[0].get("kind", "obs"),
                }
            )
        else:
            timeline.append(
                {
                    "type": "event",
                    "kind": event.get("kind", "obs"),
                    "elapsed_ms": event.get("elapsed_ms", 0),
                    "iso": event.get("iso", ""),
                    "summary": translate_event(event, show_titles),
                    "raw": event_raw(event, show_titles),
                    "layer": event.get("layer", ""),
                    "turn_id": event.get("turn_id", ""),
                    "obs_seq": event.get("obs_seq"),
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
) -> tuple[bool, list[str]]:
    reasons: list[str] = []
    chat = (chat_uuid or "").lower()
    if chat.startswith(("chat-", "test-", "mock-", "fixture-", "unit-")):
        reasons.append(f"chatUUID 为合成前缀（{chat_uuid}）")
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
                "期间没有新的思考/正文/工具/图片增量。"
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

    if str(turn.get("src") or "").startswith("db"):
        diagnostics.append(
            {
                "severity": "ok",
                "title": "使用 DB 解密读取",
                "detail": "本回合主路径为 DB 解密读取。",
            }
        )

    if turn.get("presenter_drops"):
        details = turn.get("presenter_drop_details") or []
        diagnostics.append(
            {
                "severity": "info",
                "title": f"呈现器丢弃了 {turn.get('presenter_drops')} 个块",
                "detail": "；".join(details[:3])
                or "重复状态或迟到的思考/状态已按策略丢弃。",
            }
        )
    if turn.get("suppressed_status_drops"):
        diagnostics.append(
            {
                "severity": "info",
                "title": f"已抑制 {turn.get('suppressed_status_drops')} 条 f31 状态进度",
                "detail": "f31 状态行按策略丢弃，仅转发 f21 思考，属于预期行为。",
            }
        )
    if turn.get("duplicate_image_drops"):
        diagnostics.append(
            {
                "severity": "info",
                "title": f"已按内容哈希去重 {turn.get('duplicate_image_drops')} 张同回合重复图片",
                "detail": "相同图片内容在同回合只发送一次，重复块按预期抑制，不计入异常。",
            }
        )
    if turn.get("tool_calls"):
        diagnostics.append(
            {
                "severity": "info",
                "title": f"转发结构化工具调用 {turn.get('tool_calls')} 个",
                "detail": (
                    f"tool_call / tool_call_update 共 {turn.get('tool_call_chunks', 0)} 次。"
                ),
            }
        )
    if turn.get("image_chunks"):
        diagnostics.append(
            {
                "severity": "info",
                "title": f"转发生成图片 {turn.get('image_chunks')} 张",
                "detail": (
                    f"DB 读到 {turn.get('db_images', 0)} 张，"
                    f"已发 {turn.get('emitted_images', 0)} 张。"
                ),
            }
        )
    if turn.get("image_leaks"):
        diagnostics.append(
            {
                "severity": "error",
                "title": "日志疑似泄漏图片 base64 数据",
                "detail": "；".join(turn.get("image_leaks", [])[:3]),
            }
        )
    if turn.get("status_chunks"):
        diagnostics.append(
            {
                "severity": "info",
                "title": "收到状态进度块",
                "detail": (
                    f"共 {turn.get('status_chunks')} 个状态块 / "
                    f"{turn.get('status_chars', 0)} 字（f31 状态进度，不计入 f21 思考）。"
                ),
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
                            "iso": ensure_utc_iso(timestamp),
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
                "started_at": ensure_utc_iso(start["iso"]),
                "finished_at": ensure_utc_iso(finish["iso"]) if finish else None,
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
    send_event = next((event for event in events if event["kind"] == "send_prompt"), None)
    obs_events = [event for event in events if event["kind"] in OBSERVATION_KINDS]
    presenter_emit_events = [
        event for event in events if event["kind"] == "presenter_emit"
    ]
    presenter_drop_events = [
        event for event in events if event["kind"] == "presenter_drop"
    ]
    acp_send_events = [event for event in events if event["kind"] == "acp_send"]

    def _emit_text_len(event: dict[str, Any]) -> int:
        fields = event.get("fields", {})
        return as_int(fields.get("textLen"), 0) or 0

    def _stream_events(stream_name: str) -> list[dict[str, Any]]:
        return [
            event
            for event in presenter_emit_events
            if str(event.get("fields", {}).get("stream", "")) == stream_name
        ]

    def _acp_send_kind(event: dict[str, Any]) -> tuple[str, str]:
        fields = event.get("fields", {})
        return (
            str(fields.get("kind", "")),
            str(fields.get("source", "")),
        )

    def _is_image_send(kind: str, source: str) -> bool:
        return kind == "agent_message_chunk" and source == "image"

    def _is_tool_send(kind: str, source: str) -> bool:
        return kind in ("tool_call", "tool_call_update")

    def _is_text_answer_send(kind: str, source: str) -> bool:
        return kind == "agent_message_chunk" and source != "image"

    if presenter_emit_events:
        thought_events = _stream_events("thought")
        status_events = _stream_events("status")
        answer_events = _stream_events("answer")
        tool_events = _stream_events("toolCall")
        image_events = _stream_events("image")
        if not thought_events:
            thought_events = [
                event
                for event in acp_send_events
                if _acp_send_kind(event)[0] == "agent_thought_chunk"
                and _acp_send_kind(event)[1] != "f31"
            ]
        if not status_events:
            status_events = [
                event
                for event in acp_send_events
                if _acp_send_kind(event)[0] == "agent_thought_chunk"
                and _acp_send_kind(event)[1] == "f31"
            ]
        if not answer_events:
            answer_events = [
                event
                for event in acp_send_events
                if _is_text_answer_send(*_acp_send_kind(event))
            ]
        if not tool_events:
            tool_events = [
                event
                for event in acp_send_events
                if _is_tool_send(*_acp_send_kind(event))
            ]
        if not image_events:
            image_events = [
                event
                for event in acp_send_events
                if _is_image_send(*_acp_send_kind(event))
            ]
    elif acp_send_events:
        thought_events = [
            event
            for event in acp_send_events
            if _acp_send_kind(event)[0] == "agent_thought_chunk"
            and _acp_send_kind(event)[1] != "f31"
        ]
        status_events = [
            event
            for event in acp_send_events
            if _acp_send_kind(event)[0] == "agent_thought_chunk"
            and _acp_send_kind(event)[1] == "f31"
        ]
        answer_events = [
            event
            for event in acp_send_events
            if _is_text_answer_send(*_acp_send_kind(event))
        ]
        tool_events = [
            event
            for event in acp_send_events
            if _is_tool_send(*_acp_send_kind(event))
        ]
        image_events = [
            event
            for event in acp_send_events
            if _is_image_send(*_acp_send_kind(event))
        ]
    else:
        thought_events = []
        status_events = []
        answer_events = []
        tool_events = []
        image_events = []
    emit_events = thought_events + status_events + answer_events + tool_events + image_events
    suppressed_drop_events = [
        event
        for event in presenter_drop_events
        if str(event.get("fields", {}).get("reason", "")) in EXPECTED_DROP_REASONS
        and str(event.get("fields", {}).get("reason", "")) != "duplicate_image_content"
    ]
    duplicate_image_drop_events = [
        event
        for event in presenter_drop_events
        if str(event.get("fields", {}).get("reason", "")) == "duplicate_image_content"
    ]
    unexpected_drop_events = [
        event
        for event in presenter_drop_events
        if str(event.get("fields", {}).get("reason", "")) not in EXPECTED_DROP_REASONS
    ]
    diff_events = [
        event
        for event in events
        if event["kind"] == "diff_decision"
    ]
    permission_events = [event for event in events if event["kind"] == "permission_req"]
    permission_res_events = [
        event for event in events if event["kind"] == "permission_res"
    ]
    phase_change_events = [
        event for event in events if event["kind"] == "phase_change"
    ]
    observe_events = [event for event in events if event["kind"] == "observe"]
    layers = sorted(
        {str(event.get("layer")) for event in events if event.get("layer")}
    )
    prefix_turn_id = next(
        (
            str(event.get("turn_id"))
            for event in events
            if event.get("turn_id") and event.get("turn_id") != "-"
        ),
        "",
    )

    begin_fields = begin.get("fields", {}) if begin else {}
    end_fields = end_event.get("fields", {}) if end_event else {}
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

    started_at = ensure_utc_iso(events[0].get("iso", "") if events else "")
    if not started_at:
        started_at = parse_archive_stamp_utc(path.stem)
    if not started_at:
        try:
            started_at = ensure_utc_iso(
                datetime.fromtimestamp(path.stat().st_mtime, timezone.utc)
            )
        except OSError:
            started_at = ""
    ended_at = ensure_utc_iso(
        end_event.get("iso", "")
        if end_event and end_event.get("iso")
        else (events[-1].get("iso", "") if events else "")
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
    because = str(end_fields.get("because", "") or "")
    if not because:
        for event in reversed(events):
            if event["kind"] == "cancel":
                because = str(event.get("fields", {}).get("because", "") or "")
                break

    is_test, test_reasons = classify_test_traffic(chat_uuid)
    in_progress = end_event is None

    act_values: list[str] = []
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
    v_value = str(last_obs.get("v", "") or "")
    proto_text, proto_decoded, undecoded_fields = proto_summary(v_value)
    undecoded_display = [
        f"f{field.lstrip('f')}"
        for field in undecoded_fields
    ]

    thought_chars = sum(_emit_text_len(event) for event in thought_events)
    answer_chars = sum(_emit_text_len(event) for event in answer_events)
    status_chars = sum(_emit_text_len(event) for event in status_events)
    end_status_chunks = as_int(end_fields.get("statusChunks"))
    status_chunk_count = (
        end_status_chunks
        if end_status_chunks is not None
        else len(status_events)
    )
    tool_acp_events = [
        event
        for event in acp_send_events
        if str(event.get("fields", {}).get("kind", "")) in ("tool_call", "tool_call_update")
    ]
    tool_engine_events = [
        event
        for event in events
        if event["kind"] in ("tool_call", "tool_call_update")
    ]
    image_acp_events = [
        event
        for event in acp_send_events
        if str(event.get("fields", {}).get("kind", "")) == "agent_message_chunk"
        and str(event.get("fields", {}).get("source", "")) == "image"
    ]
    image_engine_events = [
        event for event in events if event["kind"] == "image"
    ]
    tool_call_chunks = len(tool_acp_events) or len(tool_engine_events)
    tool_call_ids = [
        str(event.get("fields", {}).get("messageId", "") or "")
        for event in tool_events
        if str(event.get("fields", {}).get("messageId", "") or "") not in ("", "-")
    ]
    if not tool_call_ids:
        tool_call_ids = [
            str(event.get("fields", {}).get("toolCallIdSuffix", "") or "")
            for event in tool_engine_events
            if str(event.get("fields", {}).get("toolCallIdSuffix", "") or "") not in ("", "-")
        ]
    tool_call_count = len(dict.fromkeys(tool_call_ids))
    end_tool_calls = as_int(end_fields.get("toolCalls"))
    if end_tool_calls is not None:
        tool_call_count = max(tool_call_count, end_tool_calls)
    image_chunks = len(image_acp_events) or len(image_events) or len(image_engine_events)
    emitted_images = len({
        str(event.get("fields", {}).get("imageKey", "") or "")
        for event in image_acp_events
        if str(event.get("fields", {}).get("imageKey", "") or "")
    })
    if emitted_images == 0:
        emitted_images = len({
            str(event.get("fields", {}).get("imageKey", "") or "")
            for event in image_engine_events
            if str(event.get("fields", {}).get("imageKey", "") or "")
        })
    if emitted_images == 0:
        emitted_images = image_chunks
    db_images_values = [
        as_int((event.get("obs") or {}).get("images"), 0) or 0
        for event in obs_events
    ]
    db_images = max(db_images_values) if db_images_values else 0
    end_images = as_int(end_fields.get("images"))
    if end_images is not None:
        db_images = max(db_images, end_images)
    if db_images == 0:
        db_images = max(
            [
                as_int(event.get("fields", {}).get("images"), 0) or 0
                for event in image_engine_events
            ]
            or [0]
        )
    tools_values = [
        as_int((event.get("obs") or {}).get("tools"), 0) or 0
        for event in obs_events
    ]
    read_tools = max(tools_values) if tools_values else 0
    if read_tools == 0:
        read_tools = max(
            [
                as_int(event.get("fields", {}).get("tools"), 0) or 0
                for event in tool_engine_events
            ]
            or [0]
        )
    image_leaks = detect_base64_leaks(text)
    remy_lines_values = [
        _remy_status_count_from_obs(event.get("obs"))
        for event in obs_events
    ]
    remy_lines = max(remy_lines_values) if remy_lines_values else 0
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
        "wait": "是" if str(last_obs.get("wait")) == "1" else "否",
        "card": str(last_obs.get("card", "-") or "-"),
        "action_cards": str(last_obs.get("actionCards", "0") or "0"),
        "pending_card": "是" if str(last_obs.get("pendingCard")) == "1" else "否",
        "consent": str(last_obs.get("consent", "0") or "0"),
        "elicit": str(last_obs.get("elicit", "0") or "0"),
        "remy_lines": remy_lines,
        "tools": read_tools,
        "images": db_images,
        "proto_decoded": proto_decoded,
        "proto_text": proto_text,
        "undecoded_fields": undecoded_display,
    }
    pending_card_summary = (
        "；⚠️ 待审批卡片" if read_info["pending_card"] == "是" else ""
    )
    read_info["summary"] = (
        f"来源 {read_info['mode']}；pk={pk}；opt {opt_range}；rows={rows}；"
        f"act {read_info['act_progression']}；完整度 {read_info['comp']}；"
        f"目标 {read_info['goal']}；投递 {read_info['deliv']}；"
        f"Remy 状态 {remy_lines} 行；工具 {read_tools} 个；图片 {db_images} 张；"
        f"动作卡 {read_info['action_cards']}{pending_card_summary}；"
        f"等待输入 {read_info['wait']}；"
        f"审批卡 {read_info['card']}；未解码字段 "
        f"{('、'.join(undecoded_display) if undecoded_display else '无')}"
    )

    sent_info = {
        "agent_thought_chunks": len(thought_events),
        "agent_thought_chars": thought_chars,
        "agent_message_chunks": len(answer_events),
        "agent_message_chars": answer_chars,
        "tool_calls": tool_call_count,
        "tool_call_chunks": tool_call_chunks,
        "image_chunks": image_chunks,
        "emitted_images": emitted_images,
        "db_images": db_images,
        "suppressed_status_drops": len(suppressed_drop_events),
        "duplicate_image_drops": len(duplicate_image_drop_events),
        "status_chunks": status_chunk_count,
        "status_chars": status_chars,
        "presenter_drops": len(unexpected_drop_events),
        "holdback_flush_count": len(flush_events),
        "holdback_flush_chars": flush_chars,
        "session_request_permission_count": len(permission_events),
        "permission_response_count": len(permission_res_events),
        "stop_reason": stop_reason,
        "stop_reason_cn": stop_reason_cn(stop_reason),
    }
    sent_info["summary"] = (
        f"agent_thought_chunk {len(thought_events)} 块 / {thought_chars} 字；"
        f"agent_message_chunk {len(answer_events)} 块 / {answer_chars} 字；"
        f"工具调用 {tool_call_count} 个 / {tool_call_chunks} 次；"
        f"图片 {emitted_images} 张 / {image_chunks} 块；"
        f"状态块 {status_chunk_count} 块 / {status_chars} 字；"
        f"f31 状态抑制 {len(suppressed_drop_events)} 条；"
        f"同回合重复图片抑制 {len(duplicate_image_drop_events)} 张；"
        f"呈现器丢弃 {len(unexpected_drop_events)} 次；"
        f"尾部暂留释放 {len(flush_events)} 次 / {flush_chars} 字；"
        f"session/request_permission {len(permission_events)} 次；"
        f"stopReason={stop_reason_cn(stop_reason)}（{stop_reason or '-'}）"
    )

    dropped: list[str] = [
        "plan：未作为结构化 plan 更新转发。",
        "非图片 artifacts / attachments：未作为独立附件转发"
        "（生成图片已作为 image 块转发，工具调用已作为 tool_call / tool_call_update 转发）。",
    ]
    if suppressed_drop_events:
        dropped.append(
            f"f31 状态进度：已按策略抑制 {len(suppressed_drop_events)} 条"
            "（仅保留 f21 思考，属于预期行为）。"
        )
    if duplicate_image_drop_events:
        dropped.append(
            f"重复图片内容：已按内容哈希去重抑制 {len(duplicate_image_drop_events)} 张"
            "（同回合已发送相同图片内容，属于预期行为）。"
        )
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
    if unexpected_drop_events:
        dropped.append(
            f"呈现器丢弃 {len(unexpected_drop_events)} 个块："
            + "；".join(
                translate_event(event, show_titles)
                for event in unexpected_drop_events[:3]
            )
            + ("…" if len(unexpected_drop_events) > 3 else "")
        )

    timeline = build_timeline(events, show_titles)
    raw_lines = [event_raw(event, show_titles) for event in events]
    phase_changes = [
        {
            "elapsed_ms": int(event.get("elapsed_ms", 0)),
            "from": str(event.get("fields", {}).get("from", "") or ""),
            "to": str(event.get("fields", {}).get("to", "") or ""),
            "reason": str(event.get("fields", {}).get("reason", "") or ""),
            "obs_seq": event.get("obs_seq"),
        }
        for event in phase_change_events
    ]

    result: dict[str, Any] = {
        "id": turn_id or path.stem,
        "file_name": path.name,
        "started_at": started_at,
        "ended_at": ended_at,
        "elapsed_ms": elapsed_ms,
        "duration_cn": fmt_duration(elapsed_ms),
        "turn_id": str(
            begin_fields.get("turnId", "")
            or prefix_turn_id
            or (turn_id or path.stem)
        ),
        "session_id": session_id,
        "chat_uuid": chat_uuid,
        "prompt_len": prompt_len,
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
        "status_chunks": status_chunk_count,
        "status_chars": status_chars,
        "presenter_drops": len(unexpected_drop_events),
        "presenter_drop_details": [
            translate_event(event, show_titles) for event in unexpected_drop_events
        ],
        "suppressed_status_drops": len(suppressed_drop_events),
        "suppressed_status_drop_details": [
            translate_event(event, show_titles) for event in suppressed_drop_events
        ],
        "duplicate_image_drops": len(duplicate_image_drop_events),
        "duplicate_image_drop_details": [
            translate_event(event, show_titles)
            for event in duplicate_image_drop_events
        ],
        "tool_calls": tool_call_count,
        "tool_call_chunks": tool_call_chunks,
        "image_chunks": image_chunks,
        "db_images": db_images,
        "emitted_images": emitted_images,
        "image_leaks": image_leaks,
        "remy_lines": remy_lines,
        "layers": layers,
        "phase_changes": phase_changes,
        "permission_results": [
            {
                "elapsed_ms": int(event.get("elapsed_ms", 0)),
                "outcome": str(event.get("fields", {}).get("outcome", "") or ""),
                "decision": str(event.get("fields", {}).get("decision", "") or ""),
                "kind": str(event.get("fields", {}).get("kind", "") or ""),
            }
            for event in permission_res_events
        ],
        "ax_observe_count": len(observe_events),
        "reflows": reflows,
        "final_emitted_len": final_emitted,
        "final_auth_len": final_auth,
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
        "started_at": ensure_utc_iso(turn["started_at"]),
        "ended_at": ensure_utc_iso(turn["ended_at"]),
        "elapsed_ms": turn["elapsed_ms"],
        "duration_cn": turn["duration_cn"],
        "turn_id": turn["turn_id"],
        "session_id": turn["session_id"],
        "chat_uuid": turn["chat_uuid"],
        "prompt_len": turn["prompt_len"],
        "db_answer_len": None,
        "client_answer_len": None,
        "trace_in_progress": False,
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
        "status_chunks": turn.get("status_chunks", 0),
        "presenter_drops": turn.get("presenter_drops", 0),
        "suppressed_status_drops": turn.get("suppressed_status_drops", 0),
        "duplicate_image_drops": turn.get("duplicate_image_drops", 0),
        "tool_calls": turn.get("tool_calls", 0),
        "tool_call_chunks": turn.get("tool_call_chunks", 0),
        "image_chunks": turn.get("image_chunks", 0),
        "db_images": turn.get("db_images", 0),
        "emitted_images": turn.get("emitted_images", 0),
        "remy_lines": turn.get("remy_lines", 0),
        "has_layers": bool(turn.get("layers")),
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
            for _ in range(4):
                line = handle.readline()
                if not line:
                    break
                match = re.search(r"\bturnId=([A-Za-z0-9_.-]+)", line)
                if match and match.group(1) != "-":
                    return match.group(1)
    except OSError:
        return ""
    return ""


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


def list_turn_summaries(
    log_dir: Path, trace_dir: Path | None = None
) -> list[dict[str, Any]]:
    trace_entries = list_trace_entries(log_dir, trace_dir)
    matched_trace_ids: set[str] = set()
    summaries: list[dict[str, Any]] = []
    for turn_id, path in discover_turn_paths(log_dir):
        try:
            turn = analyze_turn(path, turn_id=turn_id, show_titles=False, t3_logs=False)
            summary = summarize_turn(turn)
        except Exception:
            continue
        entry = find_trace_for_turn(trace_entries, turn)
        if entry is not None:
            meta = entry.get("meta") or {}
            summary["has_trace"] = True
            summary["trace_id"] = entry["id"]
            summary["answer_exact_match"] = meta.get("answer_exact_match")
            summary["thoughts_glued"] = meta.get("thoughts_glued")
            summary["thought_order_drift"] = meta.get("thought_order_drift")
            summary["post_answer_thought"] = bool(meta.get("post_answer_thought"))
            summary["prompt_preview"] = meta.get("prompt_preview")
            summary["db_answer_len"] = int(meta.get("db_answer_len") or 0)
            summary["client_answer_len"] = int(meta.get("client_answer_len") or 0)
            summary["trace_in_progress"] = not bool(meta.get("has_turn_end"))
            summary["status_chunks"] = max(
                int(summary.get("status_chunks") or 0),
                int(meta.get("status_chunk_count") or 0),
            )
            summary["presenter_drops"] = max(
                int(summary.get("presenter_drops") or 0),
                int(meta.get("unexpected_drop_count") or 0),
            )
            summary["suppressed_status_drops"] = max(
                int(summary.get("suppressed_status_drops") or 0),
                int(meta.get("suppressed_status_drop_count") or 0),
            )
            summary["duplicate_image_drops"] = max(
                int(summary.get("duplicate_image_drops") or 0),
                int(meta.get("duplicate_image_drop_count") or 0),
            )
            summary["tool_calls"] = max(
                int(summary.get("tool_calls") or 0),
                int(meta.get("tool_call_count") or 0),
            )
            summary["tool_call_chunks"] = max(
                int(summary.get("tool_call_chunks") or 0),
                int(meta.get("tool_call_chunk_count") or 0),
            )
            summary["db_images"] = max(
                int(summary.get("db_images") or 0),
                int(meta.get("db_image_count") or 0),
            )
            summary["emitted_images"] = max(
                int(summary.get("emitted_images") or 0),
                int(meta.get("emitted_image_count") or 0),
            )
            summary["image_chunks"] = max(
                int(summary.get("image_chunks") or 0),
                int(meta.get("image_chunk_count") or 0),
            )
            summary["remy_lines"] = max(
                int(summary.get("remy_lines") or 0),
                int(meta.get("final_remy_status_lines") or 0),
            )
            summary["client_adapter"] = meta.get("client_adapter") or ""
            matched_trace_ids.add(entry["id"])
        else:
            summary["has_trace"] = False
            summary["trace_id"] = None
            summary["answer_exact_match"] = None
            summary["thoughts_glued"] = None
            summary["thought_order_drift"] = None
            summary["post_answer_thought"] = None
            summary["prompt_preview"] = None
            summary["db_answer_len"] = None
            summary["client_answer_len"] = None
            summary["trace_in_progress"] = False
            summary["client_adapter"] = ""
        summary["trace_only"] = False
        summaries.append(summary)
    for entry in trace_entries:
        if entry["id"] in matched_trace_ids:
            continue
        summaries.append(summarize_trace_only(entry))
    summaries.sort(
        key=lambda item: (item.get("started_at") or "", item.get("elapsed_ms") or 0),
        reverse=True,
    )
    chronological = sorted(
        summaries,
        key=lambda item: (item.get("started_at") or "", item.get("elapsed_ms") or 0),
    )
    for index, item in enumerate(chronological, 1):
        item["round_no"] = index
    return summaries


def turns_payload(log_dir: Path, trace_dir: Path | None = None) -> dict[str, Any]:
    turns = list_turn_summaries(log_dir, trace_dir)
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


# ---------------------------------------------------------------------------
# 内容抓包（TurnTrace JSONL v1）加载、对照与异常检测
# ---------------------------------------------------------------------------

TRACE_ENV_VARS = ("GEMINI_TASK_ACP_TRACE_CONTENT",)
TRACE_TOGGLE_NAME = "trace-content.enabled"
TRACE_LAST_NAME = "last-trace.jsonl"

DIFF_DECISION_CN = {
    "holdback": "暂存尾部 holdback",
    "candidate_hold": "等待确认（候选扣留）",
    "reflow": "触发重排 reflow",
    "resync": "尾部锚点重同步 resync",
    "glitch_ignored": "忽略抖动",
    "flush_tail": "释放尾部 flush_tail",
}

ACP_KIND_CN = {
    "agent_thought_chunk": "思考增量",
    "agent_message_chunk": "正文增量",
    "tool_call": "工具调用",
    "tool_call_update": "工具调用更新",
    "permission_request": "权限请求",
    "permission_response": "权限响应",
}

_TRACE_META_CACHE: dict[str, tuple[tuple[int, int], dict[str, Any]]] = {}
_TRACE_META_LOCK = threading.Lock()


class TraceToggleError(Exception):
    pass


def resolve_trace_dir(log_dir: Path, trace_dir: Path | None = None) -> Path:
    if trace_dir is not None:
        return Path(trace_dir).expanduser()
    env_value = os.environ.get("GEMINI_TASK_ACP_TRACE_DIR")
    if env_value:
        return Path(env_value).expanduser()
    return log_dir / "traces"


def resolve_last_trace_path(log_dir: Path, trace_dir: Path | None = None) -> Path:
    explicit_trace_dir = trace_dir is not None or bool(
        os.environ.get("GEMINI_TASK_ACP_TRACE_DIR")
    )
    target_dir = resolve_trace_dir(log_dir, trace_dir)
    if explicit_trace_dir:
        return target_dir / TRACE_LAST_NAME
    return log_dir / TRACE_LAST_NAME


def trace_toggle_path(log_dir: Path) -> Path:
    return log_dir / TRACE_TOGGLE_NAME


def trace_env_enabled() -> bool:
    for name in TRACE_ENV_VARS:
        value = os.environ.get(name)
        if value is not None and value.strip().lower() in ("1", "true", "yes", "on"):
            return True
    return False


def trace_file_enabled(log_dir: Path) -> bool:
    path = trace_toggle_path(log_dir)
    try:
        st = path.lstat()
    except OSError:
        return False
    return stat.S_ISREG(st.st_mode)


def _regular_file_nofollow(path: Path) -> bool:
    try:
        st = path.lstat()
    except OSError:
        return False
    return stat.S_ISREG(st.st_mode)


def trace_status(log_dir: Path, trace_dir: Path | None = None) -> dict[str, Any]:
    env_enabled = trace_env_enabled()
    file_enabled = trace_file_enabled(log_dir)
    entries = list_trace_entries(log_dir, trace_dir)
    return {
        "enabled": bool(env_enabled or file_enabled),
        "env_enabled": env_enabled,
        "file_enabled": file_enabled,
        "trace_count": len(entries),
    }


def set_trace_toggle(
    log_dir: Path, enabled: bool, trace_dir: Path | None = None
) -> dict[str, Any]:
    path = trace_toggle_path(log_dir)
    try:
        st = path.lstat()
    except FileNotFoundError:
        st = None
    except OSError as error:
        raise TraceToggleError(f"无法检查内容抓包开关：{error}") from error
    if st is not None and stat.S_ISLNK(st.st_mode):
        raise TraceToggleError("拒绝操作符号链接：trace-content.enabled")
    if enabled:
        try:
            log_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
            try:
                os.chmod(log_dir, 0o700)
            except OSError:
                pass
        except OSError as error:
            raise TraceToggleError(f"无法创建日志目录：{error}") from error
        flags = os.O_WRONLY | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0)
        try:
            fd = os.open(path, flags, 0o600)
        except OSError as error:
            raise TraceToggleError(f"无法创建内容抓包开关：{error}") from error
        try:
            os.ftruncate(fd, 0)
            os.write(fd, b"1\n")
            try:
                os.fchmod(fd, 0o600)
            except OSError:
                pass
        except OSError as error:
            raise TraceToggleError(f"无法写入内容抓包开关：{error}") from error
        finally:
            os.close(fd)
    else:
        if st is not None:
            if not stat.S_ISREG(st.st_mode):
                raise TraceToggleError("拒绝删除非普通文件：trace-content.enabled")
            try:
                os.unlink(path)
            except FileNotFoundError:
                pass
            except OSError as error:
                raise TraceToggleError(f"无法删除内容抓包开关：{error}") from error
    return trace_status(log_dir, trace_dir)


def clear_traces(log_dir: Path, trace_dir: Path | None = None) -> int:
    target_dir = resolve_trace_dir(log_dir, trace_dir)
    removed = 0

    def unlink_regular(path: Path) -> None:
        nonlocal removed
        try:
            st = path.lstat()
        except OSError:
            return
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            return
        try:
            os.unlink(path)
        except OSError:
            return
        removed += 1

    if target_dir.is_dir():
        try:
            with os.scandir(target_dir) as iterator:
                for entry in iterator:
                    if not entry.name.endswith(".jsonl"):
                        continue
                    try:
                        if entry.is_symlink() or not entry.is_file(follow_symlinks=False):
                            continue
                    except OSError:
                        continue
                    try:
                        os.unlink(entry.path)
                        removed += 1
                    except OSError:
                        continue
        except OSError:
            pass
    unlink_regular(log_dir / TRACE_LAST_NAME)
    if target_dir != log_dir:
        unlink_regular(target_dir / TRACE_LAST_NAME)
    return removed


def parse_trace_events(path: Path) -> tuple[list[dict[str, Any]], int]:
    events: list[dict[str, Any]] = []
    skipped = 0
    try:
        with path.open("r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                raw = line.strip()
                if not raw:
                    continue
                try:
                    obj = json.loads(raw)
                except Exception:
                    skipped += 1
                    continue
                if isinstance(obj, dict):
                    events.append(obj)
                else:
                    skipped += 1
    except OSError:
        pass
    return events, skipped


def read_trace_meta(path: Path) -> dict[str, Any]:
    try:
        st = path.stat()
    except OSError:
        return {}
    key = str(path)
    sig = (st.st_mtime_ns, st.st_size)
    with _TRACE_META_LOCK:
        cached = _TRACE_META_CACHE.get(key)
        if cached is not None and cached[0] == sig:
            return dict(cached[1])
    meta: dict[str, Any] = {
        "file_name": path.name,
        "mtime_ns": st.st_mtime_ns,
        "size": st.st_size,
        "event_count": 0,
        "skipped_lines": 0,
        "turn_id": "",
        "session_id": "",
        "chat_uuid": "",
        "prompt_len": None,
        "prompt_preview": None,
        "trace_trigger": "",
        "started_at": "",
        "ended_at": "",
        "elapsed_ms": 0,
        "has_turn_end": False,
        "stop_reason": "",
        "because": "",
        "answer_exact_match": None,
        "db_answer_len": 0,
        "client_answer_len": 0,
        "client_thoughts_len": 0,
        "final_db_thoughts_count": 0,
        "answer_chunk_count": 0,
        "thought_chunk_count": 0,
        "thought_field21_count": 0,
        "thoughts_exact_match": None,
        "thoughts_glued": None,
        "thought_order_drift": None,
        "post_answer_thought": False,
        "reflow_count": 0,
        "final_completion_signal": "",
        "final_delivery_status": "",
        "client_adapter": "",
        "status_chunk_count": 0,
        "client_status_len": 0,
        "final_client_status": "",
        "presenter_drop_count": 0,
        "suppressed_status_drop_count": 0,
        "unexpected_drop_count": 0,
        "tool_call_count": 0,
        "tool_call_chunk_count": 0,
        "db_image_count": 0,
        "emitted_image_count": 0,
        "image_chunk_count": 0,
        "image_leaks": [],
        "engine_event_count": 0,
        "presenter_decision_count": 0,
        "final_remy_status_lines": 0,
        "final_remy_status_text": "",
        "final_goal_status": "",
        "final_has_elicitations_block": False,
        "final_browser_waiting_for_user": False,
        "final_remy_task_complete": False,
    }
    events, skipped = parse_trace_events(path)
    meta["event_count"] = len(events)
    meta["skipped_lines"] = skipped
    begin = next((ev for ev in events if ev.get("type") == "turn_begin"), None)
    end = next((ev for ev in reversed(events) if ev.get("type") == "turn_end"), None)
    last_obs = None
    assembled_answer = 0
    assembled_thoughts = 0
    assembled_status = 0
    assembled_thought_chunks = 0
    assembled_status_chunks = 0
    assembled_tool_chunks = 0
    assembled_tool_ids: list[str] = []
    assembled_image_chunks = 0
    assembled_image_keys: list[str] = []
    presenter_drops = 0
    suppressed_status_drops = 0
    duplicate_image_drops = 0
    unexpected_drops = 0
    presenter_decisions = 0
    engine_events = 0
    acp_send_events: list[dict[str, Any]] = []
    dropped_thought_decisions: list[dict[str, Any]] = []
    last_elapsed = 0
    for ev in events:
        ev_type = ev.get("type")
        if ev_type == "observation_change":
            last_obs = ev
            f21 = as_int(ev.get("thoughtField21Count"))
            if f21 is not None and f21 > meta["thought_field21_count"]:
                meta["thought_field21_count"] = f21
            tool_count = as_int(ev.get("toolCallCount"))
            if tool_count is not None and tool_count > meta["tool_call_count"]:
                meta["tool_call_count"] = tool_count
            image_count = as_int(ev.get("generatedImageCount"))
            if image_count is not None and image_count > meta["db_image_count"]:
                meta["db_image_count"] = image_count
        elif ev_type == "acp_send":
            acp_send_events.append(ev)
            kind = str(ev.get("kind") or "")
            text = str(ev.get("text") or "")
            if kind == "agent_message_chunk":
                if str(ev.get("source") or "") == "image":
                    assembled_image_chunks += 1
                    image_key = str(ev.get("imageKey") or "")
                    if image_key:
                        assembled_image_keys.append(image_key)
                else:
                    assembled_answer += len(text)
            elif kind == "agent_thought_chunk":
                if str(ev.get("source") or "") == "f31":
                    assembled_status += len(text)
                    assembled_status_chunks += 1
                else:
                    assembled_thoughts += len(text)
                    assembled_thought_chunks += 1
            elif kind in ("tool_call", "tool_call_update"):
                assembled_tool_chunks += 1
                tool_call_id = str(ev.get("toolCallId") or "")
                if tool_call_id:
                    assembled_tool_ids.append(tool_call_id)
        elif ev_type == "engine_event":
            engine_events += 1
        elif ev_type == "presenter_decision":
            presenter_decisions += 1
            if str(ev.get("action") or "") == "drop":
                presenter_drops += 1
                reason = str(ev.get("reason") or "")
                if reason == "duplicate_image_content":
                    duplicate_image_drops += 1
                elif reason in EXPECTED_DROP_REASONS:
                    suppressed_status_drops += 1
                else:
                    unexpected_drops += 1
                if str(ev.get("stream") or "") == "thought":
                    dropped_thought_decisions.append(
                        {
                            "action": "drop",
                            "stream": "thought",
                            "reason": str(ev.get("reason") or ""),
                            "source": ev.get("source"),
                            "text": str(ev.get("text") or ""),
                        }
                    )
        val = as_int(ev.get("elapsedMs"))
        if val is not None:
            last_elapsed = val
    meta["engine_event_count"] = engine_events
    meta["presenter_decision_count"] = presenter_decisions
    meta["presenter_drop_count"] = presenter_drops
    meta["suppressed_status_drop_count"] = suppressed_status_drops
    meta["duplicate_image_drop_count"] = duplicate_image_drops
    meta["unexpected_drop_count"] = unexpected_drops
    meta["image_leaks"] = detect_base64_leaks(events)
    meta["post_answer_thought"] = bool(find_post_answer_thoughts(acp_send_events))
    meta["started_at"] = ensure_utc_iso(
        (begin or events[0]).get("ts") if events else ""
    )
    if not meta["started_at"]:
        meta["started_at"] = parse_archive_stamp_utc(path.stem)
    if not meta["started_at"]:
        meta["started_at"] = ensure_utc_iso(
            datetime.fromtimestamp(st.st_mtime, timezone.utc)
        )
    meta["ended_at"] = ensure_utc_iso(events[-1].get("ts") if events else "")
    if begin:
        meta["turn_id"] = str(begin.get("turnId") or "")
        meta["session_id"] = str(begin.get("sessionId") or "")
        meta["chat_uuid"] = str(begin.get("chatUUID") or "")
        meta["prompt_len"] = as_int(begin.get("promptLen"))
        preview = begin.get("promptPreview")
        meta["prompt_preview"] = str(preview) if preview is not None else None
        meta["trace_trigger"] = str(begin.get("traceTrigger") or "")
        meta["client_adapter"] = str(begin.get("clientAdapter") or "")
    if not meta["turn_id"] and path.name != TRACE_LAST_NAME and "-" in path.stem:
        meta["turn_id"] = path.stem.rsplit("-", 1)[-1]
    meta["elapsed_ms"] = last_elapsed
    if end:
        meta["has_turn_end"] = True
        meta["stop_reason"] = str(end.get("stopReason") or "")
        meta["because"] = str(end.get("because") or "")
        end_elapsed = as_int(end.get("elapsedMs"))
        if end_elapsed is not None:
            meta["elapsed_ms"] = end_elapsed
        db_answer = str(end.get("finalDbAnswer") or "")
        client_answer = str(end.get("finalClientAnswer") or "")
        meta["db_answer_len"] = len(db_answer)
        meta["client_answer_len"] = len(client_answer)
        client_thoughts_text = str(end.get("finalClientThoughts") or "")
        meta["client_thoughts_len"] = len(client_thoughts_text)
        db_thoughts = end.get("finalDbThoughts")
        meta["final_db_thoughts_count"] = len(db_thoughts) if isinstance(db_thoughts, list) else 0
        exact = end.get("answerExactMatch")
        if isinstance(exact, bool):
            meta["answer_exact_match"] = exact
        else:
            meta["answer_exact_match"] = db_answer == client_answer
        meta["answer_chunk_count"] = as_int(end.get("answerChunkCount"), 0) or 0
        meta["thought_chunk_count"] = as_int(end.get("thoughtChunkCount"), 0) or 0
        meta["status_chunk_count"] = as_int(end.get("statusChunkCount"), 0) or 0
        meta["final_client_status"] = str(end.get("finalClientStatus") or "")
        meta["client_status_len"] = len(meta["final_client_status"])
        meta["presenter_drop_count"] = as_int(
            end.get("presenterDropCount"), presenter_drops
        ) or presenter_drops
        meta["unexpected_drop_count"] = max(
            0,
            meta["presenter_drop_count"]
            - suppressed_status_drops
            - duplicate_image_drops,
        )
        end_tool_calls = as_int(end.get("toolCallCount"))
        if end_tool_calls is not None:
            meta["tool_call_count"] = max(
                meta["tool_call_count"], end_tool_calls
            )
        else:
            meta["tool_call_count"] = max(
                meta["tool_call_count"], len(set(assembled_tool_ids))
            )
        meta["tool_call_chunk_count"] = as_int(
            end.get("toolCallChunkCount"), assembled_tool_chunks
        ) or assembled_tool_chunks
        end_db_images = as_int(end.get("dbImageCount"))
        if end_db_images is not None:
            meta["db_image_count"] = max(meta["db_image_count"], end_db_images)
        assembled_emitted_images = (
            len(set(assembled_image_keys)) or assembled_image_chunks
        )
        meta["emitted_image_count"] = as_int(
            end.get("emittedImageCount"), assembled_emitted_images
        ) or assembled_emitted_images
        meta["image_chunk_count"] = as_int(
            end.get("imageChunkCount"), assembled_image_chunks
        ) or assembled_image_chunks
        final_remy = end.get("finalRemyStatusLines")
        meta["final_remy_status_lines"] = _count_lines(final_remy)
        meta["final_remy_status_text"] = _lines_text(final_remy)
        meta["final_goal_status"] = str(end.get("finalGoalStatus") or "")
        meta["final_has_elicitations_block"] = _as_bool(
            end.get("finalHasElicitationsBlock")
        )
        meta["final_browser_waiting_for_user"] = _as_bool(
            end.get("finalBrowserWaitingForUser")
        )
        meta["final_remy_task_complete"] = _as_bool(
            end.get("finalRemyTaskComplete")
        )
        explicit_drift = end.get("thoughtOrderDrift")
        thought_chunks_for_consistency = meta["thought_chunk_count"]
        thought_consistency = analyze_thought_consistency(
            db_thoughts if isinstance(db_thoughts, list) else [],
            client_thoughts_text,
            thought_chunks_for_consistency,
            explicit_drift if isinstance(explicit_drift, bool) else None,
            excluded_lines=collect_t3_dropped_f21_thoughts(dropped_thought_decisions),
        )
        meta["thoughts_exact_match"] = thought_consistency["exact_match"]
        meta["thoughts_glued"] = thought_consistency["glued"]
        meta["thought_order_drift"] = thought_consistency["order_drift"]
        meta["reflow_count"] = as_int(end.get("reflowCount"), 0) or 0
        meta["final_completion_signal"] = str(end.get("finalCompletionSignal") or "")
        meta["final_delivery_status"] = str(end.get("finalDeliveryStatus") or "")
    else:
        if last_obs:
            meta["db_answer_len"] = len(str(last_obs.get("answer") or ""))
            thoughts = last_obs.get("thoughts")
            meta["final_db_thoughts_count"] = len(thoughts) if isinstance(thoughts, list) else 0
            meta["final_completion_signal"] = str(last_obs.get("completionSignal") or "")
            meta["final_delivery_status"] = str(last_obs.get("deliveryStatus") or "")
            meta["final_remy_status_lines"] = _remy_status_count_from_obs(last_obs)
            meta["final_remy_status_text"] = _lines_text(last_obs.get("remyStatusLines"))
            meta["final_goal_status"] = str(last_obs.get("goalStatus") or "")
            meta["final_has_elicitations_block"] = _as_bool(
                last_obs.get("hasElicitationsBlock")
            )
            meta["final_browser_waiting_for_user"] = _as_bool(
                last_obs.get("browserWaitingForUser")
            )
            meta["final_remy_task_complete"] = _as_bool(
                last_obs.get("remyTaskComplete")
            )
        meta["client_answer_len"] = assembled_answer
        meta["client_thoughts_len"] = assembled_thoughts
        meta["thought_chunk_count"] = assembled_thought_chunks
        meta["status_chunk_count"] = assembled_status_chunks
        meta["client_status_len"] = assembled_status
        meta["tool_call_count"] = max(
            meta["tool_call_count"], len(set(assembled_tool_ids))
        )
        meta["tool_call_chunk_count"] = assembled_tool_chunks
        meta["emitted_image_count"] = (
            len(set(assembled_image_keys)) or assembled_image_chunks
        )
        meta["image_chunk_count"] = assembled_image_chunks
        meta["presenter_drop_count"] = presenter_drops
        meta["suppressed_status_drop_count"] = suppressed_status_drops
        meta["duplicate_image_drop_count"] = duplicate_image_drops
        meta["unexpected_drop_count"] = unexpected_drops
    with _TRACE_META_LOCK:
        _TRACE_META_CACHE[key] = (sig, dict(meta))
    return meta


def list_trace_entries(
    log_dir: Path, trace_dir: Path | None = None, dedupe: bool = True
) -> list[dict[str, Any]]:
    target_dir = resolve_trace_dir(log_dir, trace_dir)
    entries: list[dict[str, Any]] = []
    if target_dir.is_dir():
        try:
            candidates = sorted(target_dir.glob("*.jsonl"), key=lambda item: item.name)
        except OSError:
            candidates = []
        for path in candidates:
            if path.name == TRACE_LAST_NAME:
                continue
            if not _regular_file_nofollow(path):
                continue
            entries.append(
                {
                    "id": path.stem,
                    "file_name": path.name,
                    "path": path,
                    "kind": "archive",
                    "meta": read_trace_meta(path),
                }
            )
    last_candidates = [resolve_last_trace_path(log_dir, trace_dir)]
    for fallback_last in (log_dir / TRACE_LAST_NAME, target_dir / TRACE_LAST_NAME):
        if fallback_last not in last_candidates:
            last_candidates.append(fallback_last)
    for last_path in last_candidates:
        if _regular_file_nofollow(last_path):
            entries.append(
                {
                    "id": "last-trace",
                    "file_name": last_path.name,
                    "path": last_path,
                    "kind": "last",
                    "meta": read_trace_meta(last_path),
                }
            )
            break
    entries.sort(
        key=lambda item: (
            str(item["meta"].get("started_at") or ""),
            int(item["meta"].get("mtime_ns") or 0),
            item["id"],
        ),
        reverse=True,
    )
    if dedupe:
        archive_turn_ids = {
            str(entry["meta"].get("turn_id") or "")
            for entry in entries
            if entry["kind"] == "archive"
        }
        archive_turn_ids.discard("")
        entries = [
            entry
            for entry in entries
            if not (
                entry["kind"] == "last"
                and str(entry["meta"].get("turn_id") or "") in archive_turn_ids
            )
        ]
    return entries


def valid_trace_id(trace_id: str) -> bool:
    if not trace_id or len(trace_id) > 160 or ".." in trace_id:
        return False
    return bool(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", trace_id))


def find_trace_entry(
    log_dir: Path, trace_dir: Path | None, trace_id: str
) -> dict[str, Any] | None:
    if not valid_trace_id(trace_id):
        return None
    for entry in list_trace_entries(log_dir, trace_dir, dedupe=False):
        if entry["id"] == trace_id:
            return entry
    return None


def choose_latest_trace(log_dir: Path, trace_dir: Path | None = None) -> tuple[str, Path] | None:
    target_dir = resolve_trace_dir(log_dir, trace_dir)
    last_candidates = [resolve_last_trace_path(log_dir, trace_dir)]
    for fallback_last in (log_dir / TRACE_LAST_NAME, target_dir / TRACE_LAST_NAME):
        if fallback_last not in last_candidates:
            last_candidates.append(fallback_last)
    for last_path in last_candidates:
        if _regular_file_nofollow(last_path):
            return "last-trace", last_path
    entries = [
        entry
        for entry in list_trace_entries(log_dir, trace_dir, dedupe=False)
        if entry["kind"] == "archive"
    ]
    if not entries:
        return None
    entries.sort(
        key=lambda item: (
            int(item["meta"].get("mtime_ns") or 0),
            str(item["meta"].get("started_at") or ""),
        ),
        reverse=True,
    )
    return entries[0]["id"], entries[0]["path"]


def trace_preview(text: str, limit: int = 60) -> str:
    value = str(text or "")
    compact = value.replace("\r", "").replace("\n", "↵").replace("\t", "→")
    if len(compact) > limit:
        return compact[:limit] + f"…（共 {len(value)} 字）"
    return compact


def find_post_answer_thoughts(
    acp_sends: list[dict[str, Any]],
) -> list[dict[str, Any]]:
    """Return f21 agent_thought_chunk sends that arrived after any answer chunk."""
    seen_answer = False
    offenders: list[dict[str, Any]] = []
    for send in acp_sends or []:
        kind = str(send.get("kind") or "")
        if kind == "agent_message_chunk":
            if str(send.get("source") or "") == "image":
                continue
            seen_answer = True
        elif kind == "agent_thought_chunk":
            if str(send.get("source") or "") == "f31":
                continue
            if seen_answer:
                offenders.append(send)
    return offenders


def build_diff_ops(left: str, right: str) -> list[dict[str, Any]]:
    left = str(left or "")
    right = str(right or "")
    matcher = difflib.SequenceMatcher(None, left, right, autojunk=False)
    ops: list[dict[str, Any]] = []
    for tag, i1, i2, j1, j2 in matcher.get_opcodes():
        ops.append(
            {
                "op": tag,
                "left_start": i1,
                "left_end": i2,
                "right_start": j1,
                "right_end": j2,
                "left_text": left[i1:i2],
                "right_text": right[j1:j2],
            }
        )
    return ops


def compute_text_tail_diff(previous: str, current: str) -> dict[str, Any]:
    previous = str(previous or "")
    current = str(current or "")
    if previous == current:
        return {
            "kind": "unchanged",
            "prefix_len": len(current),
            "removed": "",
            "added": "",
            "suffix_len": 0,
        }
    if not current:
        return {
            "kind": "cleared",
            "prefix_len": 0,
            "removed": previous,
            "added": "",
            "suffix_len": 0,
        }
    limit = min(len(previous), len(current))
    prefix = 0
    while prefix < limit and previous[prefix] == current[prefix]:
        prefix += 1
    suffix = 0
    max_suffix = limit - prefix
    while (
        suffix < max_suffix
        and previous[len(previous) - 1 - suffix] == current[len(current) - 1 - suffix]
    ):
        suffix += 1
    removed_end = len(previous) - suffix if suffix else len(previous)
    added_end = len(current) - suffix if suffix else len(current)
    removed = previous[prefix:removed_end]
    added = current[prefix:added_end]
    if not removed and prefix == len(previous):
        kind = "append"
    elif len(current) < len(previous) and not added:
        kind = "shrink"
    else:
        kind = "rewrite"
    return {
        "kind": kind,
        "prefix_len": prefix,
        "removed": removed,
        "added": added,
        "suffix_len": suffix,
    }


def compute_thoughts_diff(previous: list[str], current: list[str]) -> dict[str, Any]:
    prev = [str(item) for item in (previous or [])]
    curr = [str(item) for item in (current or [])]
    added: list[dict[str, Any]] = []
    removed: list[dict[str, Any]] = []
    changed: list[dict[str, Any]] = []
    matcher = difflib.SequenceMatcher(None, prev, curr, autojunk=False)
    ops: list[dict[str, Any]] = []
    for tag, i1, i2, j1, j2 in matcher.get_opcodes():
        ops.append(
            {
                "op": tag,
                "prev_index": i1,
                "curr_index": j1,
                "removed": prev[i1:i2],
                "added": curr[j1:j2],
            }
        )
        if tag == "equal":
            continue
        if tag == "insert":
            for index in range(j1, j2):
                added.append({"index": index, "text": curr[index]})
        elif tag == "delete":
            for index in range(i1, i2):
                removed.append({"index": index, "text": prev[index]})
        else:
            for index in range(i1, i2):
                removed.append({"index": index, "text": prev[index]})
            for index in range(j1, j2):
                added.append({"index": index, "text": curr[index]})
            for old_index, new_index in zip(range(i1, i2), range(j1, j2)):
                changed.append(
                    {
                        "index": new_index,
                        "before": prev[old_index],
                        "after": curr[new_index],
                    }
                )
    return {
        "added": added,
        "removed": removed,
        "changed": changed,
        "ops": ops,
        "added_count": len(added),
        "removed_count": len(removed),
        "changed_count": len(changed),
    }


T3_EXPECTED_DROP_REASONS = ("late_thought_after_answer", "duplicate_cross_source")


def collect_t3_dropped_f21_thoughts(
    presenter_decisions: list[dict[str, Any]],
) -> list[str]:
    """f21 thoughts T3 drops by design: late after answer or cross-source duplicate."""
    dropped: list[str] = []
    for item in presenter_decisions:
        if item.get("action") != "drop":
            continue
        if item.get("stream") != "thought":
            continue
        if item.get("reason") not in T3_EXPECTED_DROP_REASONS:
            continue
        source = str(item.get("source") or "f21")
        if source not in ("f21", "-", ""):
            continue
        text = str(item.get("text") or "").strip()
        if text:
            dropped.append(text)
    return dropped


def append_client_chunk(
    existing: str,
    text: str,
    message_id: str | None,
    previous_message_id: str | None,
) -> str:
    """Mirror TurnTrace.appendClientChunk: same messageId appends, distinct joins with blank line."""
    if not existing:
        return text
    if previous_message_id is not None and message_id is not None:
        if previous_message_id == message_id:
            return existing + text
        return existing + "\n\n" + text
    if previous_message_id is None and message_id is None:
        return existing + text
    return existing + "\n\n" + text


def analyze_thought_consistency(
    db_thoughts: list[str],
    client_thoughts: str,
    thought_chunk_count: int,
    explicit_order_drift: bool | None = None,
    excluded_lines: list[str] | None = None,
) -> dict[str, Any]:
    """Separate missing-newline gluing (bug) from clean order drift (benign)."""
    db_lines = [
        str(item).strip() for item in (db_thoughts or []) if str(item).strip()
    ]
    client_text = str(client_thoughts or "")
    client_lines = [
        line.strip() for line in client_text.splitlines() if line.strip()
    ]
    unique_db_lines = list(dict.fromkeys(db_lines))
    glued_pairs: list[tuple[str, str]] = []
    for first in unique_db_lines:
        for second in unique_db_lines:
            if first == second:
                continue
            if first + second in client_text:
                glued_pairs.append((first, second))
    missing_newline = (
        len(db_lines) >= 2
        and thought_chunk_count >= 2
        and "\n" not in client_text
    )
    glued = bool(glued_pairs) or missing_newline
    excluded = {str(line).strip() for line in (excluded_lines or []) if str(line).strip()}
    missing_lines = [
        line
        for line in unique_db_lines
        if line not in client_text and line not in excluded
    ]
    complete_lines = not missing_lines
    db_text = "\n\n".join(db_lines)
    exact_match = client_text.strip() == db_text
    clean_complete = (
        len(db_lines) >= 2
        and not glued
        and len(client_lines) == len(db_lines)
        and sorted(client_lines) == sorted(db_lines)
    )
    auto_drift = clean_complete and client_lines != db_lines
    if isinstance(explicit_order_drift, bool):
        order_drift = explicit_order_drift
    else:
        order_drift = auto_drift
    return {
        "db_lines": db_lines,
        "client_lines": client_lines,
        "glued": glued,
        "glued_pairs": glued_pairs,
        "missing_newline": missing_newline,
        "missing_lines": missing_lines,
        "excluded_dropped_lines": sorted(excluded),
        "complete_lines": complete_lines,
        "exact_match": exact_match,
        "thoughts_complete": complete_lines and not glued,
        "order_drift": order_drift,
        "order_drift_auto": auto_drift,
    }


def detect_trace_anomalies(
    frames: list[dict[str, Any]],
    comparison: dict[str, Any],
    observations: list[dict[str, Any]],
    diff_decisions: list[dict[str, Any]],
    acp_sends: list[dict[str, Any]],
    turn_end: dict[str, Any] | None,
    client_adapter: str = "",
    dropped_thought_lines: list[str] | None = None,
    duplicate_image_drops: int = 0,
) -> list[dict[str, str]]:
    anomalies: list[dict[str, str]] = []
    final = bool(comparison.get("final"))
    exact = comparison.get("answer_exact_match")
    db_answer = str(comparison.get("db_answer") or "")
    client_answer = str(comparison.get("client_answer") or "")
    db_len = int(comparison.get("db_answer_len") or len(db_answer))
    client_len = int(comparison.get("client_answer_len") or len(client_answer))

    dropped_set = {
        str(line).strip()
        for line in (dropped_thought_lines or [])
        if str(line).strip()
    }
    post_answer_sends = find_post_answer_thoughts(acp_sends)
    if post_answer_sends and client_adapter == "t3":
        snippets = "；".join(
            f"「{trace_preview(str(item.get('text') or ''), 80)}」"
            for item in post_answer_sends[:3]
        )
        first = post_answer_sends[0]
        first_meta = []
        if first.get("elapsed_ms") is not None:
            first_meta.append(f"+{first.get('elapsed_ms')}ms")
        if first.get("seq") is not None:
            first_meta.append(f"seq={first.get('seq')}")
        meta_text = f"（首个 {'，'.join(first_meta)}）" if first_meta else ""
        anomalies.append(
            {
                "severity": "error",
                "code": "post_answer_thought",
                "title": "正文发出后又推送了思考块",
                "detail": (
                    f"检测到 {len(post_answer_sends)} 个 agent_thought_chunk 在 "
                    f"agent_message_chunk 之后才推送给 T3{meta_text}。"
                    "这会导致 T3 Code 把同一条回复拆成两段，并在正文下方再渲染一个 "
                    "🧠 思考块。"
                    + (f" 越界思考文本：{snippets}。" if snippets else "")
                ),
            }
        )

    if comparison.get("thoughts_glued"):
        glued_pairs = comparison.get("thoughts_glued_pairs") or []
        pair_text = "；".join(
            f"「{trace_preview(a, 30)}」+「{trace_preview(b, 30)}」"
            for a, b in glued_pairs[:3]
        )
        anomalies.append(
            {
                "severity": "error",
                "code": "thoughts_glued",
                "title": "❌ 思考条目黏连无换行（缺少分隔符）",
                "detail": (
                    "T3 收到的思考条目之间缺少换行分隔符，出现直接黏连"
                    + (f"：{pair_text}" if pair_text else "")
                    + "。这会污染 T3 的思考展示，需要修复 ACP 增量分隔。"
                ),
            }
        )

    chunk_glued = comparison.get("thought_chunks_glued_pairs") or []
    if chunk_glued:
        def _glued_pair_text(pairs: list[dict[str, Any]]) -> str:
            return "；".join(
                f"「{trace_preview(str(pair.get('prev') or ''), 30)}」+"
                f"「{trace_preview(str(pair.get('cur') or ''), 30)}」"
                for pair in pairs[:3]
            )

        status_glued = [
            pair
            for pair in chunk_glued
            if pair.get("prev_source") == "f31" or pair.get("cur_source") == "f31"
        ]
        other_glued = [pair for pair in chunk_glued if pair not in status_glued]
        if status_glued:
            anomalies.append(
                {
                    "severity": "error",
                    "code": "status_chunks_glued",
                    "title": "❌ 状态块黏连无换行（缺少分隔符）",
                    "detail": (
                        "发给 T3 的状态/思考增量块之间缺少换行分隔符"
                        + (f"：{_glued_pair_text(status_glued)}" if status_glued else "")
                        + "。这会把状态进度黏进思考块，需要修复 ACP 增量分隔。"
                    ),
                }
            )
        if other_glued and not comparison.get("thoughts_glued"):
            anomalies.append(
                {
                    "severity": "error",
                    "code": "thought_chunks_glued",
                    "title": "❌ 思考块黏连无换行（缺少分隔符）",
                    "detail": (
                        "相邻发出的思考增量块之间缺少换行分隔符"
                        + (f"：{_glued_pair_text(other_glued)}" if other_glued else "")
                        + "。这会污染 T3 的思考展示，需要修复 ACP 增量分隔。"
                    ),
                }
            )

    reflow_count = int(comparison.get("reflow_count") or 0)
    if reflow_count > 0:
        extra = client_len - db_len
        detail = (
            f"检测到 {reflow_count} 次正文重发（reflow），"
            f"DB {db_len} 字 vs T3 收到 {client_len} 字"
            + (f"（多出 {extra} 字）" if extra > 0 else "")
            + "。T3 侧可能出现正文重复或回退重组，需排查流式增量重排。"
        )
        anomalies.append(
            {
                "severity": "error",
                "code": "answer_reflow_storm" if reflow_count >= 2 else "answer_reflow",
                "title": f"正文发生重发 (reflow ×{reflow_count})",
                "detail": detail,
            }
        )

    if final:
        mismatch = exact is False or (exact is None and db_answer != client_answer)
        pure_image_turn = (
            not db_answer
            and not client_answer
            and int(comparison.get("emitted_image_count") or 0) > 0
        )
        if mismatch:
            if pure_image_turn:
                mismatch = False
            elif db_answer.startswith(client_answer) and len(client_answer) < len(db_answer):
                missing = db_answer[len(client_answer):]
                detail = (
                    f"正文不一致（DB 读到 {db_len} 字，但发给 T3 拼出 {client_len} 字）："
                    f"T3 少了尾部 {len(missing)} 字「{trace_preview(missing, 80)}」。"
                )
            elif client_answer.startswith(db_answer) and len(client_answer) > len(db_answer):
                extra = client_answer[len(db_answer):]
                detail = (
                    f"正文不一致（DB 读到 {db_len} 字，但发给 T3 拼出 {client_len} 字）："
                    f"T3 多出 {len(extra)} 字「{trace_preview(extra, 80)}」。"
                )
            else:
                detail = (
                    f"正文不一致（DB 读到 {db_len} 字，但发给 T3 拼出 {client_len} 字）："
                    "内容存在改写或重排，详见下方并排对比。"
                )
            if mismatch:
                has_resync = any(
                    str(d.get("kind") or "") == "resync"
                    for d in (diff_decisions or [])
                )
                if reflow_count == 0 and has_resync:
                    anomalies.append(
                        {
                            "severity": "warn",
                            "code": "answer_mismatch",
                            "title": "正文存在中途改写（已通过 resync 保留前文）",
                            "detail": detail + " 追加式 resync 在中途改写后保留了客户端已显示的前文，未触发整段重排。",
                        }
                    )
                else:
                    anomalies.append(
                        {
                            "severity": "error",
                            "code": "answer_mismatch",
                            "title": "正文不一致",
                            "detail": detail,
                        }
                    )
        if not comparison.get("thoughts_glued") and comparison.get(
            "thought_order_drift"
        ) and comparison.get(
            "thoughts_complete"
        ):
            anomalies.append(
                {
                    "severity": "info",
                    "code": "thought_order_drift",
                    "title": "⚠️ 思考顺序漂移（DB 后来在前排插入了新思考，ACP 按先到先发追加，内容完整且已换行）",
                    "detail": (
                        "DB 最终思考顺序与 T3 拼接顺序不同，但所有思考行均完整出现"
                        "且换行分隔正常；属于异步 DB 前排插入导致的正常顺序漂移。"
                    ),
                }
            )
        elif not comparison.get("thoughts_glued") and comparison.get(
            "thoughts_exact_match"
        ) is False:
            missing_lines = [
                line
                for line in (comparison.get("thought_missing_lines") or [])
                if str(line).strip() not in dropped_set
            ]
            if dropped_set and not missing_lines:
                anomalies.append(
                    {
                        "severity": "info",
                        "code": "thoughts_t3_expected_drop",
                        "title": "T3 预期丢弃的思考（正文后到达 / 跨来源重复）",
                        "detail": (
                            "T3 呈现器按设计丢弃了 "
                            f"{len(dropped_set)} 条 f21 思考（正文后才到达或与 f31 状态步骤文案重复），"
                            "DB 最终摘要仍包含这些行。"
                        ),
                    }
                )
            elif missing_lines:
                detail = (
                    f"DB 思考摘要 {len(str(comparison.get('db_thoughts_text') or ''))} 字，"
                    f"T3 收到思考 {len(str(comparison.get('client_thoughts_text') or ''))} 字，内容不一致。"
                )
                detail += " 缺失行：" + "；".join(
                    trace_preview(line, 40) for line in missing_lines[:3]
                )
                anomalies.append(
                    {
                        "severity": "warn",
                        "code": "thoughts_mismatch",
                        "title": "思考摘要不一致",
                        "detail": detail,
                    }
                )

    pending: dict[str, dict[str, Any]] = {}
    delayed: list[str] = []
    for frame in frames:
        if frame.get("type") == "diff_decision":
            stream = str(frame.get("stream") or "answer")
            kind = str(frame.get("kind") or "")
            held = str(frame.get("held_tail") or "")
            elapsed = int(frame.get("elapsed_ms") or 0)
            if kind in ("holdback", "candidate_hold") and held:
                if stream not in pending:
                    pending[stream] = {"start": elapsed, "held": held, "kind": kind}
                else:
                    pending[stream]["held"] = held
            elif kind in ("flush_tail", "reflow", "resync") or not held:
                if stream in pending:
                    delay = max(0, elapsed - int(pending[stream]["start"]))
                    if delay > 3000:
                        delayed.append(
                            f"{stream} 流扣留 {len(str(pending[stream]['held']))} 字直到 +{elapsed}ms "
                            f"才释放（延迟 {delay}ms）"
                        )
                    del pending[stream]
        elif frame.get("type") == "acp_send" and frame.get("kind") == "agent_message_chunk":
            if "answer" in pending:
                text = str((frame.get("data") or {}).get("text") or "")
                held = str(pending["answer"]["held"])
                if held and held in text:
                    elapsed = int(frame.get("elapsed_ms") or 0)
                    delay = max(0, elapsed - int(pending["answer"]["start"]))
                    if delay > 3000:
                        delayed.append(
                            f"answer 流扣留 {len(held)} 字直到 +{elapsed}ms 才释放（延迟 {delay}ms）"
                        )
                    del pending["answer"]
    for stream, info in list(pending.items()):
        held = str(info.get("held") or "")
        final_text = client_answer if stream == "answer" else str(
            comparison.get("client_thoughts_text") or ""
        )
        if held and held in final_text:
            end_elapsed = int(
                (turn_end or {}).get("elapsedMs")
                or (frames[-1].get("elapsed_ms") if frames else 0)
            )
            delay = max(0, end_elapsed - int(info["start"]))
            if delay > 3000:
                delayed.append(
                    f"{stream} 流扣留 {len(held)} 字直到回合结束（+{end_elapsed}ms）才释放"
                    f"（延迟 {delay}ms）"
                )
        elif final:
            anomalies.append(
                {
                    "severity": "warn",
                    "code": "holdback_unreleased",
                    "title": "存在尾部扣留（holdback）未释放",
                    "detail": (
                        f"{stream} 流扣留了 {len(held)} 字「{trace_preview(held, 80)}」，"
                        "回合结束前未见释放。"
                    ),
                }
            )
    if delayed:
        anomalies.append(
            {
                "severity": "warn",
                "code": "holdback_delayed",
                "title": "尾部扣留（holdback）延迟释放",
                "detail": "；".join(delayed) + "。",
            }
        )

    bad_thoughts = [
        obs
        for obs in observations
        if str(obs.get("thought_change_kind") or "") in ("rewrite", "shrink")
    ]
    front_insertion_drift = bool(
        comparison.get("thought_order_drift") is True
        and comparison.get("thoughts_complete") is True
    )
    if bad_thoughts and not front_insertion_drift:
        first = bad_thoughts[0]
        anomalies.append(
            {
                "severity": "warn",
                "code": "thought_rewrite",
                "title": "思考摘要发生重写/回退",
                "detail": (
                    f"检测到 {len(bad_thoughts)} 次 thoughtChangeKind 为 rewrite/shrink"
                    f"（首次 +{first.get('elapsed_ms', 0)}ms，seq={first.get('seq')}），"
                    "可能导致流式重复或错乱。"
                ),
            }
        )

    growth_events: list[str] = []
    send_elapsed = sorted(int(item.get("elapsed_ms") or 0) for item in acp_sends)
    for prev, curr in zip(observations, observations[1:]):
        pdata = prev.get("data") or {}
        cdata = curr.get("data") or {}
        act_prev = as_int(pdata.get("activityBlockCount"))
        act_curr = as_int(cdata.get("activityBlockCount"))
        op_prev = as_int(pdata.get("operationCount"))
        op_curr = as_int(cdata.get("operationCount"))
        grew_act = act_prev is not None and act_curr is not None and act_curr > act_prev
        grew_op = op_prev is not None and op_curr is not None and op_curr > op_prev
        if not (grew_act or grew_op):
            continue
        left = int(prev.get("elapsed_ms") or 0)
        right = int(curr.get("elapsed_ms") or 0)
        if any(left < stamp <= right for stamp in send_elapsed):
            continue
        bits: list[str] = []
        if grew_act:
            bits.append(f"活动块 {act_prev}→{act_curr}")
        if grew_op:
            bits.append(f"操作数 {op_prev}→{op_curr}")
        growth_events.append(f"+{left}ms→+{right}ms（{'，'.join(bits)}）")
    if growth_events:
        anomalies.append(
            {
                "severity": "warn",
                "code": "activity_growth_silent",
                "title": "活动块/操作数增长但未发出增量",
                "detail": (
                    f"DB 出现活动块/操作数增长但期间未发出任何增量消息（{len(growth_events)} 次）："
                    + "；".join(growth_events[:6])
                    + ("…" if len(growth_events) > 6 else "")
                ),
            }
        )

    complete_obs = [
        obs
        for obs in observations
        if str((obs.get("data") or {}).get("completionSignal") or "").lower()
        in ("complete", "completed")
    ]
    end_elapsed = as_int((turn_end or {}).get("elapsedMs")) if turn_end else None
    if end_elapsed is None and frames:
        end_elapsed = int(frames[-1].get("elapsed_ms") or 0)
    if complete_obs:
        first_complete = complete_obs[0]
        complete_elapsed = int(first_complete.get("elapsed_ms") or 0)
        if turn_end and end_elapsed is not None and end_elapsed - complete_elapsed > 3000:
            anomalies.append(
                {
                    "severity": "warn",
                    "code": "completion_signal_slow_end",
                    "title": "completionSignal 已完成但仍等待很久",
                    "detail": (
                        f"DB 在 +{complete_elapsed}ms 已报告 completionSignal=complete，"
                        f"但回合直到 +{end_elapsed}ms 才结束（等待 {end_elapsed - complete_elapsed}ms）。"
                    ),
                }
            )
        elif not turn_end and end_elapsed is not None and end_elapsed - complete_elapsed > 3000:
            anomalies.append(
                {
                    "severity": "warn",
                    "code": "completion_signal_waiting",
                    "title": "completionSignal 已完成但尚未结束",
                    "detail": (
                        f"DB 在 +{complete_elapsed}ms 已报告 completionSignal=complete，"
                        f"但直到 +{end_elapsed}ms 回合仍未结束（已等待 {end_elapsed - complete_elapsed}ms）。"
                    ),
                }
            )
        if final and (exact is False or (exact is None and db_answer != client_answer)):
            anomalies.append(
                {
                    "severity": "warn",
                    "code": "completion_signal_early_end",
                    "title": "completionSignal 已完成但过早结束",
                    "detail": (
                        f"completionSignal 在 +{complete_elapsed}ms 已为 complete，"
                        "但最终 DB 正文与 T3 拼接正文不一致，疑似过早结束或尾部未送达。"
                    ),
                }
            )
        seen_complete = False
        regressed = False
        for obs in observations:
            sig = str((obs.get("data") or {}).get("completionSignal") or "").lower()
            if sig in ("complete", "completed"):
                seen_complete = True
            elif seen_complete and sig in ("none", "streaming", "partial"):
                regressed = True
                break
        if regressed:
            anomalies.append(
                {
                    "severity": "warn",
                    "code": "completion_signal_regressed",
                    "title": "完成信号发生回退",
                    "detail": "completionSignal 曾为 complete，之后又回到 streaming/partial，可能导致结束时机错乱。",
                }
            )
    elif turn_end:
        db_observations = [
            obs
            for obs in observations
            if str((obs.get("data") or {}).get("source") or "").startswith("db")
        ]
        if db_observations:
            last_sig = str(
                (observations[-1].get("data") or {}).get("completionSignal") or ""
            ) if observations else ""
            anomalies.append(
                {
                    "severity": "warn",
                    "code": "completion_signal_missing",
                    "title": "回合结束时未见 completionSignal=complete",
                    "detail": (
                        f"回合在 +{end_elapsed if end_elapsed is not None else '?'}ms 结束，"
                        f"但从未观察到 completionSignal=complete（最后信号：{last_sig or '-'}），可能过早结束。"
                    ),
                }
            )

    status_chunk_count = int(comparison.get("status_chunk_count") or 0)
    final_client_status = str(comparison.get("final_client_status") or "")
    if status_chunk_count > 0 or final_client_status.strip():
        anomalies.append(
            {
                "severity": "warn",
                "code": "f31_status_should_be_suppressed",
                "title": "f31 状态块泄露到客户端",
                "detail": (
                    f"新管道应完全抑制 f31 状态；statusChunkCount={status_chunk_count}，"
                    f"finalClientStatus 长度={len(final_client_status)}。"
                ),
            }
        )

    # suppressed_f31_status / duplicate_image_content are expected behavior, never anomalies.
    if duplicate_image_drops > 0:
        anomalies.append(
            {
                "severity": "info",
                "code": "images_duplicate_content_dropped",
                "title": f"已按内容哈希去重 {duplicate_image_drops} 张同回合重复图片",
                "detail": (
                    "呈现器已物化图片字节并检测到与同回合已发送图片内容相同，"
                    "因此抑制了重复图片块；属于预期行为，不计入异常。"
                ),
            }
        )
    image_leaks = comparison.get("image_leaks") or []
    if image_leaks:
        anomalies.append(
            {
                "severity": "error",
                "code": "image_base64_leak",
                "title": "内容抓包/日志疑似泄漏图片 base64",
                "detail": (
                    "检测到图片原始数据："
                    + "；".join(str(item) for item in image_leaks[:3])
                    + "。TurnTrace/TurnLog 只应保留 imageKey/mimeType/byteSize/renderMode 等元数据。"
                ),
            }
        )
    db_image_count = int(comparison.get("db_image_count") or 0)
    emitted_image_count = int(comparison.get("emitted_image_count") or 0)
    explained_image_drops = min(
        duplicate_image_drops,
        max(0, db_image_count - emitted_image_count),
    )
    unexplained_image_gap = max(
        0, db_image_count - emitted_image_count - explained_image_drops
    )
    if db_image_count > 0 and emitted_image_count == 0:
        if duplicate_image_drops > 0 and unexplained_image_gap == 0:
            pass
        else:
            anomalies.append(
                {
                    "severity": "error",
                    "code": "image_not_emitted",
                    "title": "生成图片未转发给客户端",
                    "detail": (
                        f"DB 读到 {db_image_count} 张生成图片，"
                        "但 T3 未收到任何图片块（emittedImageCount=0）。"
                    ),
                }
            )
    elif unexplained_image_gap > 0:
        anomalies.append(
            {
                "severity": "warn",
                "code": "image_count_mismatch",
                "title": "生成图片数量不一致",
                "detail": (
                    f"DB 读到 {db_image_count} 张生成图片，"
                    f"但仅发出 {emitted_image_count} 张"
                    + (
                        f"（其中 {explained_image_drops} 张已按内容哈希去重抑制）"
                        if explained_image_drops
                        else ""
                    )
                    + "。"
                ),
            }
        )
    tool_call_count = int(comparison.get("tool_call_count") or 0)
    tool_call_chunk_count = int(comparison.get("tool_call_chunk_count") or 0)
    if tool_call_count > 0 and tool_call_chunk_count == 0:
        anomalies.append(
            {
                "severity": "warn",
                "code": "tool_call_not_emitted",
                "title": "工具调用未转发给客户端",
                "detail": (
                    f"DB 读到 {tool_call_count} 个工具调用，"
                    "但未发出任何 tool_call / tool_call_update。"
                ),
            }
        )
    return anomalies


def build_paired_steps(frames: list[dict[str, Any]]) -> list[dict[str, Any]]:
    steps: list[dict[str, Any]] = []
    current: dict[str, Any] | None = None
    prev_signal = ""
    prev_activity: Any = None
    prev_stop: Any = None
    prev_elapsed = 0

    def make_step(
        kind: str,
        frame: dict[str, Any],
        label: str,
        observation: dict[str, Any] | None = None,
        signal_change: dict[str, Any] | None = None,
        activity_change: dict[str, Any] | None = None,
        stop_change: dict[str, Any] | None = None,
        engine_event: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        nonlocal prev_elapsed
        elapsed = int(frame.get("elapsed_ms") or 0)
        step = {
            "index": len(steps),
            "kind": kind,
            "ts": ensure_utc_iso(frame.get("ts") or ""),
            "elapsed_ms": elapsed,
            "gap_ms": max(0, elapsed - prev_elapsed),
            "seq": frame.get("seq") if observation is not None else None,
            "obs_seq": (
                (observation or {}).get("obs_seq")
                if observation is not None
                else frame.get("obs_seq")
            ),
            "label": label,
            "observation": observation,
            "sends": [],
            "decisions": [],
            "presenter_decisions": [],
            "engine_event": engine_event,
            "turn_end": frame if kind == "turn_end" else None,
            "signal_change": signal_change,
            "activity_change": activity_change,
            "stop_change": stop_change,
            "has_send": False,
            "has_holdback": False,
            "has_drop": False,
            "has_expected_drop": False,
            "has_diff": bool(
                (observation or {}).get("is_diff") or frame.get("is_diff")
            ),
            "is_anomaly": bool(
                (observation or {}).get("is_diff") or frame.get("is_diff")
            ),
            "streams": list((observation or frame).get("streams") or []),
        }
        prev_elapsed = elapsed
        return step

    for frame in frames:
        frame_type = str(frame.get("type") or "")
        if frame_type == "observation_change":
            data = frame.get("data") or {}
            signal = str(data.get("completionSignal") or "")
            activity = data.get("activityBlockCount")
            stop = data.get("stopVisible")
            seq = frame.get("seq")
            obs_seq = (frame.get("data") or {}).get("obsSeq", frame.get("obs_seq"))
            step_obs = dict(frame)
            step_obs["obs_seq"] = obs_seq
            step = make_step(
                "db_change",
                frame,
                f"DB 读取 #{seq if seq is not None else '-'}",
                observation=step_obs,
                signal_change=(
                    {"from": prev_signal, "to": signal}
                    if signal != prev_signal
                    else None
                ),
                activity_change=(
                    {"from": prev_activity, "to": activity}
                    if activity != prev_activity and activity is not None
                    else None
                ),
                stop_change=(
                    {"from": prev_stop, "to": stop} if stop != prev_stop else None
                ),
            )
            prev_signal = signal
            prev_activity = activity
            prev_stop = stop
            steps.append(step)
            current = step
            continue
        if frame_type == "diff_decision":
            kind = str(frame.get("kind") or "")
            if current is None or current.get("kind") != "db_change":
                current = make_step(
                    "standalone",
                    frame,
                    "DB 无新变化（定时/结束刷新）",
                )
                steps.append(current)
            current["decisions"].append(frame)
            if frame.get("held_tail"):
                current["has_holdback"] = True
            if kind in ("holdback", "candidate_hold", "glitch_ignored", "reflow"):
                current["is_anomaly"] = True
            for stream in frame.get("streams") or []:
                if stream not in current["streams"]:
                    current["streams"].append(stream)
            continue
        if frame_type == "presenter_decision":
            if current is None or current.get("kind") == "turn_end":
                current = make_step(
                    "standalone",
                    frame,
                    "DB 无新变化（定时/结束刷新）",
                )
                steps.append(current)
            current["presenter_decisions"].append(frame)
            if str(frame.get("action") or "") == "drop":
                expected = (
                    str(frame.get("reason") or "") in EXPECTED_DROP_REASONS
                )
                if expected:
                    current["has_expected_drop"] = True
                else:
                    current["has_drop"] = True
                    current["is_anomaly"] = True
            for stream in frame.get("streams") or []:
                if stream not in current["streams"]:
                    current["streams"].append(stream)
            continue
        if frame_type == "engine_event":
            step = make_step(
                "engine_event",
                frame,
                str(frame.get("summary") or "引擎事件"),
                engine_event=frame,
            )
            steps.append(step)
            continue
        if frame_type == "acp_send":
            data = frame.get("data") or {}
            obs_seq = data.get("obsSeq")
            current_obs_seq = current.get("obs_seq") if current is not None else None
            if current_obs_seq is None and current is not None:
                current_obs_seq = current.get("seq")
            if (
                current is not None
                and current.get("kind") == "db_change"
                and obs_seq is not None
                and current_obs_seq is not None
                and str(obs_seq) != str(current_obs_seq)
            ):
                current = None
            if current is None or current.get("kind") == "turn_end":
                current = make_step(
                    "standalone",
                    frame,
                    "DB 无新变化（定时/结束刷新）",
                )
                steps.append(current)
            current["sends"].append(frame)
            current["has_send"] = True
            if frame.get("is_diff"):
                current["is_anomaly"] = True
            for stream in frame.get("streams") or []:
                if stream not in current["streams"]:
                    current["streams"].append(stream)
            continue
        if frame_type == "turn_end":
            step = make_step("turn_end", frame, "回合结束")
            steps.append(step)
            current = None
            continue
    return steps


def analyze_trace(
    path: Path,
    trace_id: str | None = None,
    log_dir: Path | None = None,
    trace_dir: Path | None = None,
) -> dict[str, Any]:
    events, skipped = parse_trace_events(path)
    begin = next((ev for ev in events if ev.get("type") == "turn_begin"), None) or {}
    end_event = next((ev for ev in reversed(events) if ev.get("type") == "turn_end"), None)
    base_epoch = parse_iso_epoch(str(begin.get("ts") or (events[0].get("ts") if events else "")))
    frames: list[dict[str, Any]] = []
    observations: list[dict[str, Any]] = []
    diff_decisions: list[dict[str, Any]] = []
    acp_sends: list[dict[str, Any]] = []
    engine_events: list[dict[str, Any]] = []
    presenter_decisions: list[dict[str, Any]] = []
    prev_answer = ""
    prev_thoughts: list[str] = []
    prev_tool_count = 0
    prev_image_count = 0
    client_answer = ""
    client_thoughts = ""
    client_status = ""
    client_image_keys: list[str] = []
    client_tool_ids: list[str] = []
    tool_call_send_count = 0
    image_send_count = 0
    last_thought_message_id: str | None = None
    last_status_message_id: str | None = None
    client_thoughts_raw_len = 0
    client_status_raw_len = 0
    obs_ts_by_seq: dict[str, float | None] = {}
    last_obs_ts: float | None = None
    last_obs_event: dict[str, Any] = {}
    last_elapsed = 0
    prev_frame_elapsed: int | None = None
    turn_end_info: dict[str, Any] | None = None
    unreleased_held_tail = ""
    unreleased_held_tail_stream = ""

    def event_elapsed(ev: dict[str, Any], fallback: int) -> int:
        value = as_int(ev.get("elapsedMs"))
        if value is not None:
            return value
        ts_ms = parse_iso_epoch(str(ev.get("ts") or ""))
        if ts_ms is not None and base_epoch is not None:
            return max(0, int(round((ts_ms - base_epoch) * 1000)))
        return fallback

    def frame_common(ev: dict[str, Any], elapsed: int) -> dict[str, Any]:
        nonlocal prev_frame_elapsed
        gap = 0 if prev_frame_elapsed is None else max(0, elapsed - prev_frame_elapsed)
        prev_frame_elapsed = elapsed
        return {
            "index": len(frames),
            "ts": ensure_utc_iso(ev.get("ts") or ""),
            "elapsed_ms": elapsed,
            "gap_ms": gap,
        }

    for ev in events:
        ev_type = str(ev.get("type") or "")
        elapsed = event_elapsed(ev, last_elapsed)
        last_elapsed = max(last_elapsed, elapsed)
        if ev_type == "observation_change":
            answer = str(ev.get("answer") or "")
            thoughts_raw = ev.get("thoughts")
            if isinstance(thoughts_raw, list):
                thoughts = [str(item) for item in thoughts_raw]
            else:
                thoughts = []
            if not thoughts:
                thought_text = str(ev.get("thoughtText") or "")
                if thought_text:
                    thoughts = [line.strip() for line in thought_text.splitlines() if line.strip()]
            answer_diff = compute_text_tail_diff(prev_answer, answer)
            thoughts_diff = compute_thoughts_diff(prev_thoughts, thoughts)
            prev_answer = answer
            prev_thoughts = thoughts
            last_obs_event = ev
            seq = ev.get("seq")
            ts_ms = parse_iso_epoch(str(ev.get("ts") or ""))
            if seq is not None:
                obs_ts_by_seq[str(seq)] = ts_ms
            last_obs_ts = ts_ms
            answer_kind = str(ev.get("answerChangeKind") or answer_diff["kind"])
            thought_kind = str(
                ev.get("thoughtChangeKind")
                or (
                    "unchanged"
                    if not (
                        thoughts_diff["added"]
                        or thoughts_diff["removed"]
                        or thoughts_diff["changed"]
                    )
                    else "append"
                )
            )
            streams: list[str] = []
            if answer_kind != "unchanged" or answer_diff["kind"] != "unchanged":
                streams.append("answer")
            if (
                thought_kind != "unchanged"
                or thoughts_diff["added"]
                or thoughts_diff["removed"]
                or thoughts_diff["changed"]
            ):
                streams.append("thought")
            obs_tool_count = as_int(ev.get("toolCallCount"), 0) or 0
            if obs_tool_count > prev_tool_count:
                streams.append("toolCall")
            prev_tool_count = obs_tool_count
            obs_image_count = as_int(ev.get("generatedImageCount"), 0) or 0
            if obs_image_count > prev_image_count:
                streams.append("image")
            prev_image_count = obs_image_count
            if not streams:
                streams.append("control")
            is_diff = (
                answer_kind in ("rewrite", "shrink", "cleared")
                or thought_kind in ("rewrite", "shrink")
                or answer_diff["kind"] in ("shrink", "cleared")
            )
            parts = [
                f"DB 读取 #{seq if seq is not None else '-'}：来源 {src_cn(ev.get('source'))}",
                f"正文 {len(answer)} 字（{answer_kind}）",
                f"思考 {len(thoughts)} 行（{thought_kind}）",
            ]
            thought_field21_count = as_int(ev.get("thoughtField21Count"))
            if thought_field21_count and thought_field21_count > 0:
                parts.append(f"f21={thought_field21_count}")
            if ev.get("completionSignal") not in (None, ""):
                parts.append(f"完成信号 {ev.get('completionSignal')}")
            if ev.get("deliveryStatus") not in (None, ""):
                parts.append(f"投递 {ev.get('deliveryStatus')}")
            remy_count = _remy_status_count_from_obs(ev)
            if remy_count:
                parts.append(f"Remy 状态 {remy_count} 行")
            if ev.get("goalStatus") not in (None, ""):
                parts.append(f"目标 {ev.get('goalStatus')}")
            tool_call_count_obs = as_int(ev.get("toolCallCount"))
            if tool_call_count_obs:
                parts.append(f"工具调用 {tool_call_count_obs}")
            generated_image_count_obs = as_int(ev.get("generatedImageCount"))
            if generated_image_count_obs:
                parts.append(f"图片 {generated_image_count_obs}")
            if _as_bool(ev.get("hasElicitationsBlock")):
                parts.append("追问块")
            if _as_bool(ev.get("browserWaitingForUser")):
                parts.append("等待浏览器用户")
            if _as_bool(ev.get("remyTaskComplete")):
                parts.append("Remy 任务完成")
            frame = frame_common(ev, elapsed)
            frame.update(
                {
                    "type": "observation_change",
                    "seq": seq,
                    "obs_seq": ev.get("obsSeq"),
                    "data": ev,
                    "summary": "；".join(parts),
                    "answer_len": len(answer),
                    "answer_change_kind": answer_kind,
                    "thought_change_kind": thought_kind,
                    "thought_field21_count": thought_field21_count,
                    "tool_call_count": obs_tool_count,
                    "generated_image_count": obs_image_count,
                    "answer_diff": answer_diff,
                    "thoughts_diff": thoughts_diff,
                    "streams": streams,
                    "is_diff": is_diff,
                }
            )
            frames.append(frame)
            observations.append(
                {
                    "seq": seq,
                    "elapsed_ms": elapsed,
                    "ts": ensure_utc_iso(ev.get("ts") or ""),
                    "data": ev,
                    "answer_len": len(answer),
                    "answer_change_kind": answer_kind,
                    "thought_change_kind": thought_kind,
                    "thought_field21_count": thought_field21_count,
                    "tool_call_count": obs_tool_count,
                    "generated_image_count": obs_image_count,
                    "answer_diff": answer_diff,
                    "thoughts_diff": thoughts_diff,
                }
            )
            continue
        if ev_type == "diff_decision":
            stream = str(ev.get("stream") or "answer")
            kind = str(ev.get("kind") or "")
            label = DIFF_DECISION_CN.get(kind, kind or "未知")
            held_tail = str(ev.get("heldTail") or "")
            if held_tail:
                unreleased_held_tail = held_tail
                unreleased_held_tail_stream = stream
            elif kind in ("flush_tail", "reflow", "resync"):
                if stream == unreleased_held_tail_stream:
                    unreleased_held_tail = ""
                    unreleased_held_tail_stream = ""
            emitted_len = as_int(ev.get("emittedLen"))
            auth_len = as_int(ev.get("authoritativeLen"))
            delta = ev.get("delta")
            note = str(ev.get("note") or "")
            summary_parts: list[str] = []
            if held_tail:
                summary_parts.append(
                    f"扣留了「{trace_preview(held_tail, 80)}」（{len(held_tail)} 字）"
                )
            if emitted_len is not None or auth_len is not None:
                summary_parts.append(
                    f"已发 {emitted_len if emitted_len is not None else '-'} / "
                    f"权威 {auth_len if auth_len is not None else '-'} 字"
                )
            if delta not in (None, "", 0):
                summary_parts.append(f"delta={trace_preview(str(delta), 40)}")
            if note:
                summary_parts.append(f"说明：{note}")
            if not summary_parts:
                summary_parts.append(label)
            frame = frame_common(ev, elapsed)
            frame.update(
                {
                    "type": "diff_decision",
                    "stream": stream,
                    "kind": kind,
                    "diff_label": label,
                    "held_tail": held_tail,
                    "data": ev,
                    "summary": "；".join(summary_parts),
                    "streams": [stream if stream in ("answer", "thought") else "answer"],
                    "is_diff": True,
                }
            )
            frames.append(frame)
            diff_decisions.append(
                {
                    "index": frame["index"],
                    "elapsed_ms": elapsed,
                    "stream": stream,
                    "kind": kind,
                    "held_tail": held_tail,
                    "emitted_len": emitted_len,
                    "authoritative_len": auth_len,
                    "delta": delta,
                    "note": note,
                }
            )
            continue
        if ev_type == "engine_event":
            event_name = str(ev.get("event") or "")
            event_label = ENGINE_EVENT_CN.get(event_name, event_name or "未知")
            obs_seq = ev.get("obsSeq")
            parts = [f"引擎事件：{event_label}（{event_name or '-'}）"]
            from_phase = ev.get("fromPhase")
            to_phase = ev.get("toPhase")
            phase = ev.get("phase")
            if from_phase not in (None, "") or to_phase not in (None, ""):
                parts.append(f"阶段 {from_phase or '-'} → {to_phase or '-'}")
            if phase not in (None, ""):
                parts.append(f"当前阶段 {phase}")
            reason = ev.get("reason")
            if reason not in (None, ""):
                parts.append(f"原因 {because_cn(reason)}")
            emitted_len = as_int(ev.get("emittedLen"))
            auth_len = as_int(ev.get("authoritativeLen"))
            if emitted_len is not None or auth_len is not None:
                parts.append(
                    f"已发 {emitted_len if emitted_len is not None else '-'} / "
                    f"权威 {auth_len if auth_len is not None else '-'} 字"
                )
            held_chars = as_int(ev.get("heldChars"))
            if held_chars is not None:
                parts.append(f"暂留 {held_chars} 字")
            flushed_chars = as_int(ev.get("flushedChars"))
            if flushed_chars is not None:
                parts.append(f"释放 {flushed_chars} 字")
            if ev.get("reflowed") is not None:
                parts.append(f"重排={'是' if _as_bool(ev.get('reflowed')) else '否'}")
            summary_text = "；".join(parts)
            frame = frame_common(ev, elapsed)
            frame.update(
                {
                    "type": "engine_event",
                    "event": event_name,
                    "event_label": event_label,
                    "obs_seq": obs_seq,
                    "data": ev,
                    "summary": summary_text,
                    "streams": ["control"],
                    "is_diff": event_name == "fail",
                }
            )
            frames.append(frame)
            engine_events.append(
                {
                    "index": frame["index"],
                    "ts": frame["ts"],
                    "elapsed_ms": elapsed,
                    "event": event_name,
                    "event_label": event_label,
                    "obs_seq": obs_seq,
                    "from_phase": from_phase,
                    "to_phase": to_phase,
                    "phase": phase,
                    "reason": str(reason or ""),
                    "emitted_len": emitted_len,
                    "authoritative_len": auth_len,
                    "held_chars": held_chars,
                    "flushed_chars": flushed_chars,
                    "reflowed": (
                        _as_bool(ev.get("reflowed"))
                        if ev.get("reflowed") is not None
                        else None
                    ),
                }
            )
            continue
        if ev_type == "presenter_decision":
            seq = ev.get("seq")
            obs_seq = ev.get("obsSeq")
            client = str(ev.get("client") or "")
            stream = str(ev.get("stream") or "")
            action = str(ev.get("action") or "")
            reason = str(ev.get("reason") or "")
            source_raw = ev.get("source")
            source = (
                str(source_raw)
                if isinstance(source_raw, str) and source_raw
                else None
            )
            message_id_raw = ev.get("messageId")
            message_id = (
                message_id_raw
                if isinstance(message_id_raw, str) and message_id_raw
                else None
            )
            text = str(ev.get("text") or "")
            text_len = as_int(ev.get("textLen"), len(text))
            if text_len is None:
                text_len = len(text)
            cumulative_len = as_int(ev.get("cumulativeLen"))
            reflowed = _as_bool(ev.get("reflowed"))
            image_key_raw = ev.get("imageKey")
            image_key = (
                str(image_key_raw)
                if isinstance(image_key_raw, str) and image_key_raw
                else None
            )
            stream_cn = PRESENTER_STREAM_CN.get(stream, stream or "未知")
            reason_cn = PRESENTER_DROP_REASON_CN.get(reason, reason or "未知")
            expected_drop = action == "drop" and reason in EXPECTED_DROP_REASONS
            key_suffix = f"，imageKey={image_key}" if image_key else ""
            if expected_drop:
                summary_text = (
                    f"呈现器抑制{stream_cn}块（原因：{reason_cn}）："
                    f"{text_len} 字，来源 {source or '-'}，客户端 {client or '-'}，"
                    f"id={message_id or '-'}{key_suffix}（预期行为）"
                )
            elif action == "drop":
                summary_text = (
                    f"⚠️ 呈现器丢弃{stream_cn}块（原因：{reason_cn}）："
                    f"{text_len} 字，来源 {source or '-'}，客户端 {client or '-'}，"
                    f"id={message_id or '-'}{key_suffix}"
                )
            else:
                summary_text = (
                    f"呈现器发送{stream_cn} → {client or '-'}：{text_len} 字"
                    + (
                        f"（累计 {cumulative_len} 字）"
                        if cumulative_len is not None
                        else ""
                    )
                    + f"，id={message_id or '-'}，来源 {source or '-'}{key_suffix}"
                    + (f"，重排={'是' if reflowed else '否'}" if reflowed else "")
                )
            frame = frame_common(ev, elapsed)
            frame.update(
                {
                    "type": "presenter_decision",
                    "seq": seq,
                    "obs_seq": obs_seq,
                    "client": client,
                    "stream": stream,
                    "action": action,
                    "reason": reason,
                    "source": source,
                    "message_id": message_id,
                    "text": text,
                    "text_len": text_len,
                    "cumulative_len": cumulative_len,
                    "reflowed": reflowed,
                    "image_key": image_key,
                    "data": ev,
                    "summary": summary_text,
                    "streams": [
                        stream
                        if stream in ("answer", "thought", "status", "toolCall", "image")
                        else "control"
                    ],
                    "is_diff": action == "drop" and not expected_drop,
                    "expected_drop": expected_drop,
                }
            )
            frames.append(frame)
            presenter_decisions.append(
                {
                    "index": frame["index"],
                    "ts": frame["ts"],
                    "elapsed_ms": elapsed,
                    "seq": seq,
                    "obs_seq": obs_seq,
                    "client": client,
                    "stream": stream,
                    "action": action,
                    "reason": reason,
                    "source": source,
                    "message_id": message_id,
                    "text": text,
                    "text_len": text_len,
                    "cumulative_len": cumulative_len,
                    "reflowed": reflowed,
                    "image_key": image_key,
                    "expected_drop": expected_drop,
                }
            )
            continue
        if ev_type == "acp_send":
            seq = ev.get("seq")
            kind = str(ev.get("kind") or "")
            text = str(ev.get("text") or "")
            source_raw = ev.get("source")
            source = (
                str(source_raw)
                if isinstance(source_raw, str) and source_raw
                else None
            )
            is_status = kind == "agent_thought_chunk" and source == "f31"
            is_tool_send = kind in ("tool_call", "tool_call_update")
            is_image_send = kind == "agent_message_chunk" and source == "image"
            delta_len = as_int(ev.get("deltaLen"), len(text))
            if delta_len is None:
                delta_len = len(text)
            cumulative_len = as_int(ev.get("cumulativeLen"))
            reflowed = bool(ev.get("reflowed"))
            obs_seq = ev.get("obsSeq")
            message_id_raw = ev.get("messageId")
            message_id = (
                message_id_raw
                if isinstance(message_id_raw, str) and message_id_raw
                else None
            )
            ts_ms = parse_iso_epoch(str(ev.get("ts") or ""))
            obs_ts = obs_ts_by_seq.get(str(obs_seq)) if obs_seq is not None else None
            if obs_ts is None:
                obs_ts = last_obs_ts
            latency_ms = None
            if ts_ms is not None and obs_ts is not None:
                latency_ms = max(0, int(round((ts_ms - obs_ts) * 1000)))
            if is_image_send:
                image_key = str(ev.get("imageKey") or "")
                if image_key and image_key not in client_image_keys:
                    client_image_keys.append(image_key)
                image_send_count += 1
            elif is_tool_send:
                tool_call_id = str(ev.get("toolCallId") or "")
                if tool_call_id and tool_call_id not in client_tool_ids:
                    client_tool_ids.append(tool_call_id)
                tool_call_send_count += 1
            elif kind == "agent_message_chunk":
                client_answer += text
            elif kind == "agent_thought_chunk":
                if is_status:
                    client_status = append_client_chunk(
                        client_status,
                        text,
                        message_id,
                        last_status_message_id,
                    )
                    last_status_message_id = message_id
                    client_status_raw_len += len(text)
                else:
                    client_thoughts = append_client_chunk(
                        client_thoughts,
                        text,
                        message_id,
                        last_thought_message_id,
                    )
                    last_thought_message_id = message_id
                    client_thoughts_raw_len += len(text)
            cumulative_matches = None
            if cumulative_len is not None:
                if is_tool_send:
                    actual = cumulative_len
                elif is_image_send:
                    actual = 0
                elif kind == "agent_message_chunk":
                    actual = len(client_answer)
                elif kind == "agent_thought_chunk":
                    actual = (
                        client_status_raw_len
                        if is_status
                        else client_thoughts_raw_len
                    )
                else:
                    actual = cumulative_len
                cumulative_matches = actual == cumulative_len
            if is_status:
                streams = ["status"]
            elif is_tool_send:
                streams = ["toolCall"]
            elif is_image_send:
                streams = ["image"]
            elif kind == "agent_thought_chunk":
                streams = ["thought"]
            elif kind == "agent_message_chunk":
                streams = ["answer"]
            else:
                streams = ["control"]
            if is_tool_send:
                parts = [
                    f"发给 T3 #{seq if seq is not None else '-'} {kind}"
                    f"（source={source or '-'}）：id={ev.get('toolCallId') or '-'}，"
                    f"类型 {tool_kind_cn(ev.get('toolKind'))}（{ev.get('toolKind') or '-'}），"
                    f"状态 {tool_status_cn(ev.get('status'))}（{ev.get('status') or '-'}），"
                    f"累计发送 {ev.get('toolCallChunkCount', '-')} 次"
                ]
            elif is_image_send:
                parts = [
                    f"发给 T3 #{seq if seq is not None else '-'} 图片块"
                    f"（agent_message_chunk，source=image）：imageKey={ev.get('imageKey') or '-'}，"
                    f"mimeType={ev.get('mimeType') or '-'}，"
                    f"大小 {ev.get('byteSize', '-')} 字节，"
                    f"渲染模式 {image_render_mode_cn(ev.get('renderMode'))}"
                    f"（{ev.get('renderMode') or '-'}），"
                    f"累计图片 {ev.get('imageChunkCount', '-')} 张"
                ]
            elif is_status:
                parts = [
                    f"发给 T3 #{seq if seq is not None else '-'} 状态增量"
                    f"（agent_thought_chunk，source=f31）：增量 {delta_len} 字"
                ]
            else:
                parts = [
                    f"发给 T3 #{seq if seq is not None else '-'} {kind or '未知'}：增量 {delta_len} 字"
                ]
            if source and not is_status and not is_tool_send and not is_image_send:
                parts.append(f"source={source}")
            if cumulative_len is not None and not is_tool_send and not is_image_send:
                parts.append(f"累计 {cumulative_len} 字")
            if kind == "agent_message_chunk" and not is_image_send:
                parts.append(f"T3 拼接正文共 {len(client_answer)} 字")
            elif is_status:
                parts.append(f"T3 拼接状态共 {len(client_status)} 字")
            elif kind == "agent_thought_chunk":
                parts.append(f"T3 拼接思考共 {len(client_thoughts)} 字")
                if message_id:
                    parts.append(f"id={message_id}")
            if latency_ms is not None:
                parts.append(f"距 DB 读取延迟 {latency_ms}ms")
            if reflowed:
                parts.append("重排 reflow")
            if cumulative_matches is False:
                parts.append("⚠ 累计长度与 T3 拼接不一致")
            frame = frame_common(ev, elapsed)
            frame.update(
                {
                    "type": "acp_send",
                    "seq": seq,
                    "kind": kind,
                    "source": source,
                    "is_status": is_status,
                    "is_tool": is_tool_send,
                    "is_image": is_image_send,
                    "message_id": message_id,
                    "data": ev,
                    "summary": "；".join(parts),
                    "latency_ms": latency_ms,
                    "client_answer_len": len(client_answer),
                    "client_thoughts_len": len(client_thoughts),
                    "client_status_len": len(client_status),
                    "cumulative_matches": cumulative_matches,
                    "streams": streams,
                    "is_diff": bool(reflowed or cumulative_matches is False),
                }
            )
            frames.append(frame)
            send_entry = {
                "index": frame["index"],
                "ts": frame["ts"],
                "seq": seq,
                "elapsed_ms": elapsed,
                "kind": kind,
                "source": source,
                "is_status": is_status,
                "is_tool": is_tool_send,
                "is_image": is_image_send,
                "text": text,
                "delta_len": delta_len,
                "cumulative_len": cumulative_len,
                "reflowed": reflowed,
                "obs_seq": obs_seq,
                "message_id": message_id,
                "tool_call_id": ev.get("toolCallId"),
                "tool_kind": ev.get("toolKind"),
                "status": ev.get("status"),
                "tool_call_chunk_count": ev.get("toolCallChunkCount"),
                "mime_type": ev.get("mimeType"),
                "byte_size": ev.get("byteSize"),
                "image_key": ev.get("imageKey"),
                "render_mode": ev.get("renderMode"),
                "image_chunk_count": ev.get("imageChunkCount"),
                "latency_ms": latency_ms,
                "client_answer_len": len(client_answer),
                "client_thoughts_len": len(client_thoughts),
                "client_status_len": len(client_status),
                "client_answer_after": client_answer,
                "client_thoughts_after": client_thoughts,
                "client_status_after": client_status,
                "cumulative_matches": cumulative_matches,
            }
            acp_sends.append(send_entry)
            continue
        if ev_type == "turn_end":
            final_db_answer = str(ev.get("finalDbAnswer") or prev_answer)
            final_client_answer = str(ev.get("finalClientAnswer") or client_answer)
            db_thoughts_raw = ev.get("finalDbThoughts")
            final_db_thoughts = (
                [str(item) for item in db_thoughts_raw]
                if isinstance(db_thoughts_raw, list)
                else list(prev_thoughts)
            )
            client_thoughts_raw = ev.get("finalClientThoughts")
            if isinstance(client_thoughts_raw, list):
                final_client_thoughts_text = "\n\n".join(str(item) for item in client_thoughts_raw)
            elif client_thoughts_raw is None:
                final_client_thoughts_text = client_thoughts
            else:
                final_client_thoughts_text = str(client_thoughts_raw)
            exact_flag = ev.get("answerExactMatch")
            if isinstance(exact_flag, bool):
                answer_exact_match = exact_flag
            elif "finalDbAnswer" in ev and "finalClientAnswer" in ev:
                answer_exact_match = final_db_answer == final_client_answer
            else:
                answer_exact_match = None
            explicit_drift = ev.get("thoughtOrderDrift")
            explicit_drift_bool = (
                explicit_drift if isinstance(explicit_drift, bool) else None
            )
            db_thoughts_text = "\n\n".join(final_db_thoughts)
            has_source_meta_end = any(
                item.get("source")
                for item in acp_sends
                if item.get("kind") == "agent_thought_chunk"
            )
            computed_f21_thought_chunks = sum(
                1
                for item in acp_sends
                if item.get("kind") == "agent_thought_chunk"
                and item.get("source") != "f31"
            )
            thought_chunks_for_end = (
                computed_f21_thought_chunks
                if has_source_meta_end
                else (as_int(ev.get("thoughtChunkCount"), 0) or 0)
            )
            thought_consistency = analyze_thought_consistency(
                final_db_thoughts,
                final_client_thoughts_text,
                thought_chunks_for_end,
                explicit_drift_bool,
                excluded_lines=collect_t3_dropped_f21_thoughts(presenter_decisions),
            )
            thoughts_exact = thought_consistency["exact_match"]
            if thought_consistency["glued"]:
                thought_summary_text = "思考黏连无换行"
            elif (
                thought_consistency["order_drift"]
                and thought_consistency["thoughts_complete"]
            ):
                thought_summary_text = "思考顺序漂移（内容完整且已换行）"
            elif thoughts_exact:
                thought_summary_text = "思考一致"
            else:
                thought_summary_text = "思考不一致"
            stop_reason = str(ev.get("stopReason") or "")
            because = str(ev.get("because") or "")
            computed_status_chunks = sum(
                1
                for item in acp_sends
                if item.get("kind") == "agent_thought_chunk"
                and item.get("source") == "f31"
            )
            computed_drop_count = sum(
                1
                for item in presenter_decisions
                if item.get("action") == "drop"
                and item.get("reason") not in EXPECTED_DROP_REASONS
            )
            computed_suppressed_drop_count = sum(
                1
                for item in presenter_decisions
                if item.get("action") == "drop"
                and item.get("reason") in EXPECTED_DROP_REASONS
                and item.get("reason") != "duplicate_image_content"
            )
            computed_duplicate_image_drop_count = sum(
                1
                for item in presenter_decisions
                if item.get("action") == "drop"
                and item.get("reason") == "duplicate_image_content"
            )
            end_status_chunks = as_int(ev.get("statusChunkCount"))
            end_drop_count = as_int(ev.get("presenterDropCount"))
            if end_drop_count is not None:
                end_drop_count = max(
                    0,
                    end_drop_count
                    - computed_suppressed_drop_count
                    - computed_duplicate_image_drop_count,
                )
            final_client_status = str(ev.get("finalClientStatus") or client_status)
            final_remy_raw = ev.get("finalRemyStatusLines")
            if final_remy_raw is None:
                final_remy_raw = last_obs_event.get("remyStatusLines")
            final_remy_status_lines = _count_lines(final_remy_raw)
            if final_remy_status_lines == 0:
                final_remy_status_lines = _remy_status_count_from_obs(last_obs_event)
            final_remy_status_text = _lines_text(final_remy_raw)
            final_goal_status = str(
                ev.get("finalGoalStatus")
                or last_obs_event.get("goalStatus")
                or ""
            )
            final_has_elicitations_block = _as_bool(
                ev.get(
                    "finalHasElicitationsBlock",
                    last_obs_event.get("hasElicitationsBlock", False),
                )
            )
            final_browser_waiting_for_user = _as_bool(
                ev.get(
                    "finalBrowserWaitingForUser",
                    last_obs_event.get("browserWaitingForUser", False),
                )
            )
            final_remy_task_complete = _as_bool(
                ev.get(
                    "finalRemyTaskComplete",
                    last_obs_event.get("remyTaskComplete", False),
                )
            )
            summary_text = (
                f"回合结束：stopReason={stop_reason_cn(stop_reason)}（{stop_reason or '-'}），"
                f"原因 {because_cn(because)}，"
                f"正文{'一致' if answer_exact_match else '不一致'}"
                f"（DB {len(final_db_answer)} 字 vs T3 {len(final_client_answer)} 字），"
                f"{thought_summary_text}，状态块 "
                f"{end_status_chunks if end_status_chunks is not None else computed_status_chunks}，"
                f"呈现器丢弃 "
                f"{end_drop_count if end_drop_count is not None else computed_drop_count}"
                f"，f31 状态抑制 {computed_suppressed_drop_count}"
                f"，图片去重 {computed_duplicate_image_drop_count}"
            )
            frame = frame_common(ev, elapsed)
            frame.update(
                {
                    "type": "turn_end",
                    "data": ev,
                    "summary": summary_text,
                    "streams": ["answer", "thought", "toolCall", "image"],
                    "is_diff": answer_exact_match is False
                    or thought_consistency["glued"]
                    or (
                        not thoughts_exact
                        and not thought_consistency["order_drift"]
                    ),
                }
            )
            frames.append(frame)
            turn_end_info = {
                "elapsedMs": elapsed,
                "stopReason": stop_reason,
                "because": because,
                "finalDbAnswer": final_db_answer,
                "finalClientAnswer": final_client_answer,
                "finalDbThoughts": final_db_thoughts,
                "finalClientThoughts": final_client_thoughts_text,
                "answerExactMatch": answer_exact_match,
                "answerChunkCount": as_int(ev.get("answerChunkCount")),
                "thoughtChunkCount": as_int(ev.get("thoughtChunkCount")),
                "thoughtOrderDrift": explicit_drift_bool,
                "reflowCount": as_int(ev.get("reflowCount")),
                "finalCompletionSignal": str(ev.get("finalCompletionSignal") or ""),
                "finalDeliveryStatus": str(ev.get("finalDeliveryStatus") or ""),
                "finalWasStopped": ev.get("finalWasStopped"),
                "finalActivityBlockCount": ev.get("finalActivityBlockCount"),
                "finalOperationCount": ev.get("finalOperationCount"),
                "finalClientStatus": final_client_status,
                "statusChunkCount": (
                    end_status_chunks
                    if end_status_chunks is not None
                    else computed_status_chunks
                ),
                "presenterDropCount": (
                    end_drop_count
                    if end_drop_count is not None
                    else computed_drop_count
                ),
                "suppressedStatusDropCount": computed_suppressed_drop_count,
                "duplicateImageDropCount": computed_duplicate_image_drop_count,
                "toolCallCount": as_int(ev.get("toolCallCount")),
                "toolCallChunkCount": as_int(ev.get("toolCallChunkCount")),
                "dbImageCount": as_int(ev.get("dbImageCount")),
                "emittedImageCount": as_int(ev.get("emittedImageCount")),
                "imageChunkCount": as_int(ev.get("imageChunkCount")),
                "finalRemyStatusLines": final_remy_status_lines,
                "finalRemyStatusText": final_remy_status_text,
                "finalGoalStatus": final_goal_status,
                "finalHasElicitationsBlock": final_has_elicitations_block,
                "finalBrowserWaitingForUser": final_browser_waiting_for_user,
                "finalRemyTaskComplete": final_remy_task_complete,
                "data": ev,
            }
            continue

    computed_answer_chunks = sum(
        1
        for item in acp_sends
        if item.get("kind") == "agent_message_chunk" and not item.get("is_image")
    )
    computed_thought_chunks = sum(
        1
        for item in acp_sends
        if item.get("kind") == "agent_thought_chunk"
        and item.get("source") != "f31"
    )
    computed_status_chunks = sum(
        1
        for item in acp_sends
        if item.get("kind") == "agent_thought_chunk"
        and item.get("source") == "f31"
    )
    computed_reflows = sum(1 for item in acp_sends if item.get("reflowed"))
    if computed_reflows == 0:
        computed_reflows = sum(1 for item in diff_decisions if item.get("kind") == "reflow")
    computed_tool_call_chunks = sum(
        1 for item in acp_sends if item.get("is_tool")
    )
    computed_tool_call_count = len(client_tool_ids) or computed_tool_call_chunks
    computed_image_chunks = sum(1 for item in acp_sends if item.get("is_image"))
    computed_emitted_images = len(client_image_keys) or computed_image_chunks
    computed_db_images = max(
        [
            as_int(obs.get("generated_image_count"), 0) or 0
            for obs in observations
        ]
        or [0]
    )
    computed_suppressed_drops = sum(
        1
        for item in presenter_decisions
        if item.get("action") == "drop"
        and item.get("reason") in EXPECTED_DROP_REASONS
        and item.get("reason") != "duplicate_image_content"
    )
    computed_duplicate_image_drops = sum(
        1
        for item in presenter_decisions
        if item.get("action") == "drop"
        and item.get("reason") == "duplicate_image_content"
    )
    computed_unexpected_drops = sum(
        1
        for item in presenter_decisions
        if item.get("action") == "drop"
        and item.get("reason") not in EXPECTED_DROP_REASONS
    )

    if turn_end_info is not None:
        db_answer = turn_end_info["finalDbAnswer"]
        client_answer_final = turn_end_info["finalClientAnswer"]
        db_thoughts = turn_end_info["finalDbThoughts"]
        client_thoughts_final = turn_end_info["finalClientThoughts"]
        answer_exact_match = turn_end_info["answerExactMatch"]
        answer_chunks_count = (
            turn_end_info["answerChunkCount"]
            if turn_end_info["answerChunkCount"] is not None
            else computed_answer_chunks
        )
        thought_chunks_count = (
            turn_end_info["thoughtChunkCount"]
            if turn_end_info["thoughtChunkCount"] is not None
            else computed_thought_chunks
        )
        thought_chunks_for_consistency = computed_thought_chunks
        status_chunk_count = turn_end_info["statusChunkCount"]
        presenter_drop_count = turn_end_info["presenterDropCount"]
        suppressed_status_drop_count = computed_suppressed_drops
        client_status_final = turn_end_info["finalClientStatus"]
        final_remy_status_lines = turn_end_info["finalRemyStatusLines"]
        final_remy_status_text = turn_end_info["finalRemyStatusText"]
        final_goal_status = turn_end_info["finalGoalStatus"]
        final_has_elicitations_block = turn_end_info["finalHasElicitationsBlock"]
        final_browser_waiting_for_user = turn_end_info["finalBrowserWaitingForUser"]
        final_remy_task_complete = turn_end_info["finalRemyTaskComplete"]
        reflow_count = (
            turn_end_info["reflowCount"]
            if turn_end_info["reflowCount"] is not None
            else computed_reflows
        )
        stop_reason = turn_end_info["stopReason"]
        because = turn_end_info["because"]
        final_completion_signal = turn_end_info["finalCompletionSignal"] or str(
            last_obs_event.get("completionSignal") or ""
        )
        final_delivery_status = turn_end_info["finalDeliveryStatus"] or str(
            last_obs_event.get("deliveryStatus") or ""
        )
        final_was_stopped = (
            turn_end_info["finalWasStopped"]
            if turn_end_info["finalWasStopped"] is not None
            else last_obs_event.get("wasStopped")
        )
        final_act = (
            turn_end_info["finalActivityBlockCount"]
            if turn_end_info["finalActivityBlockCount"] is not None
            else last_obs_event.get("activityBlockCount")
        )
        final_op = (
            turn_end_info["finalOperationCount"]
            if turn_end_info["finalOperationCount"] is not None
            else last_obs_event.get("operationCount")
        )
        tool_call_count = max(
            turn_end_info["toolCallCount"] or 0,
            computed_tool_call_count,
        )
        tool_call_chunk_count = max(
            turn_end_info["toolCallChunkCount"] or 0,
            computed_tool_call_chunks,
        )
        db_image_count = max(
            turn_end_info["dbImageCount"] or 0,
            computed_db_images,
        )
        emitted_image_count = max(
            turn_end_info["emittedImageCount"] or 0,
            computed_emitted_images,
        )
        image_chunk_count = max(
            turn_end_info["imageChunkCount"] or 0,
            computed_image_chunks,
        )
        final = True
    else:
        db_answer = prev_answer
        client_answer_final = client_answer
        db_thoughts = list(prev_thoughts)
        client_thoughts_final = client_thoughts
        answer_exact_match = None
        answer_chunks_count = computed_answer_chunks
        thought_chunks_count = computed_thought_chunks
        thought_chunks_for_consistency = computed_thought_chunks
        status_chunk_count = computed_status_chunks
        presenter_drop_count = computed_unexpected_drops
        suppressed_status_drop_count = computed_suppressed_drops
        tool_call_count = computed_tool_call_count
        tool_call_chunk_count = computed_tool_call_chunks
        db_image_count = computed_db_images
        emitted_image_count = computed_emitted_images
        image_chunk_count = computed_image_chunks
        client_status_final = client_status
        final_remy_status_lines = _remy_status_count_from_obs(last_obs_event)
        final_remy_status_text = _lines_text(last_obs_event.get("remyStatusLines"))
        final_goal_status = str(last_obs_event.get("goalStatus") or "")
        final_has_elicitations_block = _as_bool(
            last_obs_event.get("hasElicitationsBlock")
        )
        final_browser_waiting_for_user = _as_bool(
            last_obs_event.get("browserWaitingForUser")
        )
        final_remy_task_complete = _as_bool(
            last_obs_event.get("remyTaskComplete")
        )
        reflow_count = computed_reflows
        stop_reason = ""
        because = ""
        final_completion_signal = str(last_obs_event.get("completionSignal") or "")
        final_delivery_status = str(last_obs_event.get("deliveryStatus") or "")
        final_was_stopped = last_obs_event.get("wasStopped")
        final_act = last_obs_event.get("activityBlockCount")
        final_op = last_obs_event.get("operationCount")
        final = False

    db_thoughts_text = "\n\n".join(str(item) for item in db_thoughts)
    explicit_order_drift = (
        turn_end_info.get("thoughtOrderDrift")
        if turn_end_info is not None
        else None
    )
    dropped_thought_lines = collect_t3_dropped_f21_thoughts(presenter_decisions)
    client_adapter = str(begin.get("clientAdapter") or "")
    thought_consistency = analyze_thought_consistency(
        db_thoughts,
        client_thoughts_final,
        thought_chunks_for_consistency,
        explicit_order_drift,
        excluded_lines=dropped_thought_lines,
    )
    thoughts_exact_match = thought_consistency["exact_match"]
    thoughts_complete = thought_consistency["thoughts_complete"]
    thoughts_glued = thought_consistency["glued"]
    thought_order_drift = thought_consistency["order_drift"]
    thought_field21_count = max(
        [int(obs.get("thought_field21_count") or 0) for obs in observations] or [0]
    )
    thoughts_compare_client = (
        db_thoughts_text if thoughts_exact_match else client_thoughts_final
    )
    answer_diff_ops = build_diff_ops(db_answer, client_answer_final)
    thoughts_diff_ops = build_diff_ops(db_thoughts_text, thoughts_compare_client)
    post_answer_sends = find_post_answer_thoughts(acp_sends)
    post_answer_thought = bool(post_answer_sends)
    thought_chunk_glue_pairs: list[dict[str, Any]] = []
    prev_thought_chunk_text = ""
    prev_thought_chunk_source: Any = None
    prev_thought_chunk_message_id: Any = None
    for item in acp_sends:
        if item.get("kind") != "agent_thought_chunk":
            continue
        chunk_text = str(item.get("text") or "")
        if not chunk_text:
            continue
        chunk_source = item.get("source")
        chunk_message_id = item.get("message_id")
        # T3 now uses a distinct messageId per independent step (joined with
        # "\n\n" by TurnTrace), and reuses one messageId only for incremental
        # streaming appends. Both are legitimate, so only legacy chunks without
        # any messageId keep the separator heuristic.
        if (
            chunk_source != "f31"
            and prev_thought_chunk_text
            and chunk_message_id is None
            and prev_thought_chunk_message_id is None
            and not prev_thought_chunk_text.endswith("\n")
            and not chunk_text.startswith("\n")
        ):
            thought_chunk_glue_pairs.append(
                {
                    "prev": prev_thought_chunk_text,
                    "cur": chunk_text,
                    "prev_source": prev_thought_chunk_source,
                    "cur_source": chunk_source,
                }
            )
        if chunk_source != "f31":
            prev_thought_chunk_text = chunk_text
            prev_thought_chunk_source = chunk_source
            prev_thought_chunk_message_id = chunk_message_id
    comparison = {
        "final": final,
        "answer_exact_match": answer_exact_match,
        "computed_answer_exact_match": db_answer == client_answer_final,
        "db_answer": db_answer,
        "client_answer": client_answer_final,
        "db_answer_len": len(db_answer),
        "client_answer_len": len(client_answer_final),
        "answer_diff_ops": answer_diff_ops,
        "final_db_answer": db_answer,
        "final_client_answer": client_answer_final,
        "final_db_thoughts": db_thoughts,
        "final_client_thoughts": client_thoughts_final,
        "db_thoughts_text": db_thoughts_text,
        "client_thoughts_text": client_thoughts_final,
        "thoughts_exact_match": thoughts_exact_match,
        "thoughts_complete": thoughts_complete,
        "thoughts_glued": thoughts_glued,
        "thoughts_glued_pairs": thought_consistency["glued_pairs"],
        "thought_missing_lines": thought_consistency["missing_lines"],
        "thought_order_drift": thought_order_drift,
        "thought_order_drift_auto": thought_consistency["order_drift_auto"],
        "thought_field21_count": thought_field21_count,
        "post_answer_thought": post_answer_thought,
        "post_answer_thought_count": len(post_answer_sends),
        "thought_chunks_glued": bool(thought_chunk_glue_pairs),
        "thought_chunks_glued_pairs": thought_chunk_glue_pairs,
        "thoughts_diff_ops": thoughts_diff_ops,
        "thoughts_comparison": {
            "exact_match": thoughts_exact_match,
            "complete": thoughts_complete,
            "glued": thoughts_glued,
            "order_drift": thought_order_drift,
            "db_text": db_thoughts_text,
            "client_text": client_thoughts_final,
            "diff_ops": thoughts_diff_ops,
        },
        "answer_chunk_count": answer_chunks_count,
        "thought_chunk_count": thought_chunks_count,
        "status_chunk_count": status_chunk_count,
        "statusChunkCount": status_chunk_count,
        "presenter_drop_count": presenter_drop_count,
        "presenterDrops": presenter_drop_count,
        "suppressed_status_drop_count": suppressed_status_drop_count,
        "duplicate_image_drop_count": computed_duplicate_image_drops,
        "tool_call_count": tool_call_count,
        "tool_call_chunk_count": tool_call_chunk_count,
        "db_image_count": db_image_count,
        "emitted_image_count": emitted_image_count,
        "image_chunk_count": image_chunk_count,
        "image_leaks": detect_base64_leaks(events),
        "client_status": client_status_final,
        "finalClientStatus": client_status_final,
        "final_remy_status_lines": final_remy_status_lines,
        "finalRemyStatusLines": final_remy_status_lines,
        "final_remy_status_text": final_remy_status_text,
        "final_goal_status": final_goal_status,
        "final_has_elicitations_block": final_has_elicitations_block,
        "final_browser_waiting_for_user": final_browser_waiting_for_user,
        "final_remy_task_complete": final_remy_task_complete,
        "engine_event_count": len(engine_events),
        "presenter_decision_count": len(presenter_decisions),
        "reflow_count": reflow_count,
        "stop_reason": stop_reason,
        "because": because,
        "final_completion_signal": final_completion_signal,
        "final_delivery_status": final_delivery_status,
        "final_was_stopped": final_was_stopped,
        "final_activity_block_count": final_act,
        "final_operation_count": final_op,
        "unreleased_held_tail": unreleased_held_tail,
        "unreleased_held_tail_stream": unreleased_held_tail_stream,
    }
    anomalies = detect_trace_anomalies(
        frames,
        comparison,
        observations,
        diff_decisions,
        acp_sends,
        turn_end_info,
        client_adapter=client_adapter,
        dropped_thought_lines=dropped_thought_lines,
        duplicate_image_drops=computed_duplicate_image_drops,
    )
    paired_steps = build_paired_steps(frames)
    turn_id = str(begin.get("turnId") or "")
    if not turn_id and trace_id and trace_id != "last-trace" and "-" in trace_id:
        turn_id = trace_id.rsplit("-", 1)[-1]
    elapsed_ms = as_int(end_event.get("elapsedMs")) if end_event else None
    if elapsed_ms is None:
        elapsed_ms = max([last_elapsed] + [int(f["elapsed_ms"]) for f in frames] or [0])
    summary = {
        "turn_id": turn_id,
        "session_id": str(begin.get("sessionId") or ""),
        "chat_uuid": str(begin.get("chatUUID") or ""),
        "prompt_len": as_int(begin.get("promptLen")),
        "prompt_preview": (
            str(begin.get("promptPreview")) if begin.get("promptPreview") is not None else None
        ),
        "trace_trigger": str(begin.get("traceTrigger") or ""),
        "client_adapter": str(begin.get("clientAdapter") or ""),
        "stop_reason": stop_reason,
        "stop_reason_cn": stop_reason_cn(stop_reason),
        "because": because,
        "because_cn": because_cn(because),
        "answer_exact_match": answer_exact_match,
        "answer_chunk_count": answer_chunks_count,
        "thought_chunk_count": thought_chunks_count,
        "status_chunk_count": status_chunk_count,
        "statusChunkCount": status_chunk_count,
        "presenter_drop_count": presenter_drop_count,
        "presenterDrops": presenter_drop_count,
        "suppressed_status_drop_count": suppressed_status_drop_count,
        "duplicate_image_drop_count": computed_duplicate_image_drops,
        "tool_call_count": tool_call_count,
        "tool_call_chunk_count": tool_call_chunk_count,
        "db_image_count": db_image_count,
        "emitted_image_count": emitted_image_count,
        "image_chunk_count": image_chunk_count,
        "image_leaks": detect_base64_leaks(events),
        "final_client_status": client_status_final,
        "finalClientStatus": client_status_final,
        "final_remy_status_lines": final_remy_status_lines,
        "finalRemyStatusLines": final_remy_status_lines,
        "final_remy_status_text": final_remy_status_text,
        "final_goal_status": final_goal_status,
        "final_has_elicitations_block": final_has_elicitations_block,
        "final_browser_waiting_for_user": final_browser_waiting_for_user,
        "final_remy_task_complete": final_remy_task_complete,
        "engine_event_count": len(engine_events),
        "engineEvents": engine_events,
        "presenter_decision_count": len(presenter_decisions),
        "presenterDecisions": presenter_decisions,
        "reflow_count": reflow_count,
        "db_answer_len": len(db_answer),
        "client_answer_len": len(client_answer_final),
        "db_thoughts_len": len(db_thoughts_text),
        "client_thoughts_len": len(client_thoughts_final),
        "thoughts_exact_match": thoughts_exact_match,
        "thoughts_glued": thoughts_glued,
        "thought_order_drift": thought_order_drift,
        "thought_field21_count": thought_field21_count,
        "post_answer_thought": post_answer_thought,
        "post_answer_thought_count": len(post_answer_sends),
        "final_completion_signal": final_completion_signal,
        "final_delivery_status": final_delivery_status,
        "final_was_stopped": final_was_stopped,
        "final_activity_block_count": final_act,
        "final_operation_count": final_op,
        "observation_count": len(observations),
        "diff_decision_count": len(diff_decisions),
        "acp_send_count": len(acp_sends),
        "frame_count": len(frames),
        "paired_step_count": len(paired_steps),
        "anomaly_count": len(anomalies),
    }
    started_at = ensure_utc_iso(
        (begin.get("ts") or (events[0].get("ts") if events else "")) or ""
    )
    if not started_at:
        started_at = parse_archive_stamp_utc(path.stem)
    if not started_at:
        try:
            started_at = ensure_utc_iso(
                datetime.fromtimestamp(path.stat().st_mtime, timezone.utc)
            )
        except OSError:
            started_at = ""
    ended_at = ensure_utc_iso(
        (end_event.get("ts") if end_event else (events[-1].get("ts") if events else ""))
        or ""
    )
    result: dict[str, Any] = {
        "id": trace_id or path.stem,
        "file_name": path.name,
        "turn_id": turn_id,
        "session_id": summary["session_id"],
        "chat_uuid": summary["chat_uuid"],
        "started_at": started_at,
        "ended_at": ended_at,
        "elapsed_ms": elapsed_ms,
        "event_count": len(events),
        "skipped_lines": skipped,
        "turn_begin": begin or None,
        "turn_end": turn_end_info,
        "frames": frames,
        "observations": observations,
        "diff_decisions": diff_decisions,
        "acp_sends": acp_sends,
        "engine_events": engine_events,
        "presenter_decisions": presenter_decisions,
        "paired_steps": paired_steps,
        "comparison": comparison,
        "anomalies": anomalies,
        "summary": summary,
    }
    if log_dir is not None:
        result["turn_log"] = find_matching_turn_log(log_dir, turn_id, path.name)
    return result


def _trace_turn_suffix(stem: str) -> str:
    return stem.rsplit("-", 1)[-1] if stem else ""


def trace_filename_matches(trace_file_name: str, turn_stem: str) -> bool:
    trace_stem = (
        trace_file_name[:-6] if trace_file_name.endswith(".jsonl") else trace_file_name
    )
    if not trace_stem or not turn_stem:
        return False
    if trace_stem == turn_stem:
        return True
    trace_suffix = _trace_turn_suffix(trace_stem)
    turn_suffix = _trace_turn_suffix(turn_stem)
    if len(trace_suffix) >= 6 and len(turn_suffix) >= 6 and trace_suffix == turn_suffix:
        return True
    return False


def find_trace_for_turn(
    entries: list[dict[str, Any]], turn: dict[str, Any]
) -> dict[str, Any] | None:
    turn_id = str(turn.get("turn_id") or "")
    turn_stem = str(turn.get("file_name") or "")
    if turn_stem.endswith(".log"):
        turn_stem = turn_stem[:-4]
    if turn_id:
        for entry in entries:
            meta_turn_id = str((entry.get("meta") or {}).get("turn_id") or "")
            if meta_turn_id and meta_turn_id == turn_id:
                return entry
    for entry in entries:
        if trace_filename_matches(str(entry.get("file_name") or ""), turn_stem):
            return entry
    return None


def find_matching_turn_log(
    log_dir: Path, trace_turn_id: str, trace_file_name: str
) -> dict[str, Any] | None:
    for candidate_id, path in discover_turn_paths(log_dir):
        quick = quick_turn_id(path)
        if trace_turn_id and quick and quick == trace_turn_id:
            return {"id": candidate_id, "file_name": path.name}
        if trace_filename_matches(trace_file_name, path.stem):
            return {"id": candidate_id, "file_name": path.name}
    return None


def summarize_trace_only(entry: dict[str, Any]) -> dict[str, Any]:
    meta = entry.get("meta") or {}
    stop_reason = str(meta.get("stop_reason") or "")
    in_progress = not meta.get("has_turn_end")
    status = (
        "进行中"
        if in_progress
        else (
            "失败"
            if stop_reason == "failure"
            else ("已取消" if stop_reason == "cancelled" else "已完成")
        )
    )
    elapsed = int(meta.get("elapsed_ms") or 0)
    return {
        "id": entry["id"],
        "file_name": entry["file_name"],
        "started_at": ensure_utc_iso(meta.get("started_at") or ""),
        "ended_at": ensure_utc_iso(meta.get("ended_at") or ""),
        "elapsed_ms": elapsed,
        "duration_cn": fmt_duration(elapsed),
        "turn_id": meta.get("turn_id") or entry["id"],
        "session_id": meta.get("session_id") or "",
        "chat_uuid": meta.get("chat_uuid") or "",
        "prompt_len": meta.get("prompt_len"),
        "db_answer_len": int(meta.get("db_answer_len") or 0),
        "client_answer_len": int(meta.get("client_answer_len") or 0),
        "trace_in_progress": in_progress,
        "isTestTraffic": False,
        "testReasons": [],
        "in_progress": in_progress,
        "src": "",
        "src_cn": "仅内容抓包",
        "stop_reason": stop_reason,
        "stop_reason_cn": stop_reason_cn(stop_reason),
        "status": status,
        "answer_chunks": int(meta.get("answer_chunk_count") or 0),
        "thought_chunks": int(meta.get("thought_chunk_count") or 0),
        "status_chunks": int(meta.get("status_chunk_count") or 0),
        "presenter_drops": int(meta.get("unexpected_drop_count") or 0),
        "suppressed_status_drops": int(
            meta.get("suppressed_status_drop_count") or 0
        ),
        "duplicate_image_drops": int(
            meta.get("duplicate_image_drop_count") or 0
        ),
        "tool_calls": int(meta.get("tool_call_count") or 0),
        "tool_call_chunks": int(meta.get("tool_call_chunk_count") or 0),
        "db_images": int(meta.get("db_image_count") or 0),
        "emitted_images": int(meta.get("emitted_image_count") or 0),
        "image_chunks": int(meta.get("image_chunk_count") or 0),
        "remy_lines": int(meta.get("final_remy_status_lines") or 0),
        "client_adapter": meta.get("client_adapter") or "",
        "has_layers": False,
        "answer_chars": int(meta.get("client_answer_len") or 0),
        "thought_chars": int(meta.get("client_thoughts_len") or 0),
        "send_ms": None,
        "maxSilentGapMs": 0,
        "maxSilentGapActIncreased": False,
        "diagnostic_counts": {"error": 0, "warn": 0, "info": 1, "ok": 0},
        "summary_line": (
            f"{status} · {fmt_duration(elapsed)} · 仅内容抓包 · "
            f"正文 {int(meta.get('client_answer_len') or 0)} 字 / "
            f"思考 {int(meta.get('client_thoughts_len') or 0)} 字"
        ),
        "has_trace": True,
        "trace_id": entry["id"],
        "answer_exact_match": meta.get("answer_exact_match"),
        "thoughts_glued": meta.get("thoughts_glued"),
        "thought_order_drift": meta.get("thought_order_drift"),
        "post_answer_thought": bool(meta.get("post_answer_thought")),
        "prompt_preview": meta.get("prompt_preview"),
        "trace_only": True,
    }


def attach_trace_to_turn(
    turn: dict[str, Any], log_dir: Path, trace_dir: Path | None = None
) -> dict[str, Any]:
    entries = list_trace_entries(log_dir, trace_dir)
    entry = find_trace_for_turn(entries, turn)
    if entry is None:
        turn["has_trace"] = False
        turn["trace_id"] = None
        turn["answer_exact_match"] = None
        turn["thoughts_glued"] = None
        turn["thought_order_drift"] = None
        turn["post_answer_thought"] = None
        turn["prompt_preview"] = None
        return turn
    trace = analyze_trace(
        entry["path"],
        trace_id=entry["id"],
        log_dir=log_dir,
        trace_dir=trace_dir,
    )
    turn["has_trace"] = True
    turn["trace_id"] = entry["id"]
    turn["answer_exact_match"] = trace["comparison"].get("answer_exact_match")
    turn["thoughts_glued"] = trace["comparison"].get("thoughts_glued")
    turn["thought_order_drift"] = trace["comparison"].get("thought_order_drift")
    turn["post_answer_thought"] = bool(
        trace["comparison"].get("post_answer_thought")
    )
    turn["status_chunks"] = int(
        trace["comparison"].get("status_chunk_count") or 0
    )
    turn["presenter_drops"] = int(
        trace["comparison"].get("presenter_drop_count") or 0
    )
    turn["suppressed_status_drops"] = int(
        trace["comparison"].get("suppressed_status_drop_count") or 0
    )
    turn["duplicate_image_drops"] = int(
        trace["comparison"].get("duplicate_image_drop_count") or 0
    )
    turn["tool_calls"] = int(
        trace["comparison"].get("tool_call_count") or 0
    )
    turn["tool_call_chunks"] = int(
        trace["comparison"].get("tool_call_chunk_count") or 0
    )
    turn["db_images"] = int(
        trace["comparison"].get("db_image_count") or 0
    )
    turn["emitted_images"] = int(
        trace["comparison"].get("emitted_image_count") or 0
    )
    turn["image_chunks"] = int(
        trace["comparison"].get("image_chunk_count") or 0
    )
    turn["remy_lines"] = int(
        trace["comparison"].get("final_remy_status_lines") or 0
    )
    turn["client_adapter"] = trace["summary"].get("client_adapter") or ""
    turn["prompt_preview"] = trace["summary"].get("prompt_preview")
    turn["trace"] = trace
    return turn


def build_trace_only_turn(
    trace_id: str,
    entry: dict[str, Any],
    log_dir: Path,
    trace_dir: Path | None = None,
    show_titles: bool = False,
) -> dict[str, Any]:
    trace = analyze_trace(
        entry["path"], trace_id=entry["id"], log_dir=log_dir, trace_dir=trace_dir
    )
    summary = trace["summary"]
    comparison = trace["comparison"]
    meta = entry.get("meta") or {}
    stop_reason = str(summary.get("stop_reason") or "")
    in_progress = not comparison.get("final")
    status = (
        "进行中"
        if in_progress
        else (
            "失败"
            if stop_reason == "failure"
            else ("已取消" if stop_reason == "cancelled" else "已完成")
        )
    )
    elapsed = int(trace.get("elapsed_ms") or 0)
    db_answer = str(comparison.get("db_answer") or "")
    client_answer = str(comparison.get("client_answer") or "")
    client_thoughts = str(comparison.get("client_thoughts_text") or "")
    return {
        "id": trace_id,
        "file_name": trace["file_name"],
        "started_at": trace.get("started_at") or "",
        "ended_at": trace.get("ended_at") or "",
        "elapsed_ms": elapsed,
        "duration_cn": fmt_duration(elapsed),
        "turn_id": trace.get("turn_id") or trace_id,
        "session_id": trace.get("session_id") or "",
        "chat_uuid": trace.get("chat_uuid") or "",
        "prompt_len": summary.get("prompt_len"),
        "isTestTraffic": False,
        "testReasons": [],
        "in_progress": in_progress,
        "src": "",
        "src_cn": "仅内容抓包",
        "stop_reason": stop_reason,
        "stop_reason_cn": stop_reason_cn(stop_reason),
        "because": summary.get("because") or "",
        "because_cn": because_cn(summary.get("because") or ""),
        "status": status,
        "event_count": trace.get("event_count", 0),
        "obs_count": summary.get("observation_count", 0),
        "send_ms": None,
        "send_end_ms": None,
        "thought_chunks": int(summary.get("thought_chunk_count") or 0),
        "thought_chars": len(client_thoughts),
        "answer_chunks": int(summary.get("answer_chunk_count") or 0),
        "answer_chars": len(client_answer),
        "status_chunks": int(summary.get("status_chunk_count") or 0),
        "status_chars": len(str(comparison.get("final_client_status") or "")),
        "presenter_drops": int(summary.get("presenter_drop_count") or 0),
        "suppressed_status_drops": int(
            summary.get("suppressed_status_drop_count") or 0
        ),
        "duplicate_image_drops": int(
            summary.get("duplicate_image_drop_count") or 0
        ),
        "tool_calls": int(summary.get("tool_call_count") or 0),
        "tool_call_chunks": int(summary.get("tool_call_chunk_count") or 0),
        "db_images": int(summary.get("db_image_count") or 0),
        "emitted_images": int(summary.get("emitted_image_count") or 0),
        "image_chunks": int(summary.get("image_chunk_count") or 0),
        "remy_lines": int(summary.get("final_remy_status_lines") or 0),
        "client_adapter": summary.get("client_adapter") or "",
        "has_layers": False,
        "engine_events": trace.get("engine_events", []),
        "presenter_decisions": trace.get("presenter_decisions", []),
        "phase_changes": [],
        "reflows": int(summary.get("reflow_count") or 0),
        "final_emitted_len": len(client_answer),
        "final_auth_len": len(db_answer),
        "phases": [],
        "read": {
            "mode": "仅内容抓包",
            "session_id": trace.get("session_id") or "",
            "chat_uuid": trace.get("chat_uuid") or "",
            "pk": "-",
            "opt_range": "-",
            "rows": "-",
            "observations": summary.get("observation_count", 0),
            "act_progression": "-",
            "comp": "-",
            "goal": "-",
            "deliv": summary.get("final_delivery_status") or "-",
            "remy_lines": int(summary.get("final_remy_status_lines") or 0),
            "wait": "否",
            "card": "-",
            "action_cards": "0",
            "pending_card": "否",
            "consent": "0",
            "elicit": "0",
            "proto_decoded": [],
            "proto_text": "",
            "undecoded_fields": [],
            "summary": "仅保留内容抓包；对应 TurnLog 已被清理或尚未归档。",
        },
        "sent": {
            "agent_thought_chunks": int(summary.get("thought_chunk_count") or 0),
            "agent_thought_chars": len(client_thoughts),
            "agent_message_chunks": int(summary.get("answer_chunk_count") or 0),
            "agent_message_chars": len(client_answer),
            "status_chunks": int(summary.get("status_chunk_count") or 0),
            "status_chars": len(str(comparison.get("final_client_status") or "")),
            "presenter_drops": int(summary.get("presenter_drop_count") or 0),
            "suppressed_status_drops": int(
                summary.get("suppressed_status_drop_count") or 0
            ),
            "duplicate_image_drops": int(
                summary.get("duplicate_image_drop_count") or 0
            ),
            "tool_calls": int(summary.get("tool_call_count") or 0),
            "tool_call_chunks": int(summary.get("tool_call_chunk_count") or 0),
            "db_images": int(summary.get("db_image_count") or 0),
            "emitted_images": int(summary.get("emitted_image_count") or 0),
            "image_chunks": int(summary.get("image_chunk_count") or 0),
            "holdback_flush_count": 0,
            "holdback_flush_chars": 0,
            "session_request_permission_count": 0,
            "permission_response_count": 0,
            "stop_reason": stop_reason,
            "stop_reason_cn": stop_reason_cn(stop_reason),
            "summary": "来自内容抓包汇总。",
        },
        "dropped": [],
        "timeline": [],
        "raw_lines": [],
        "show_titles": show_titles,
        "maxSilentGapMs": 0,
        "maxSilentGapStartMs": None,
        "maxSilentGapEndMs": None,
        "maxSilentGapActIncreased": False,
        "maxSilentGapActFrom": None,
        "maxSilentGapActTo": None,
        "diagnostics": [
            {
                "severity": "info",
                "title": "仅保留内容抓包",
                "detail": "对应的 TurnLog 已被清理或尚未归档，仅展示内容抓包对照数据。",
            }
        ],
        "t3_rpcs": [],
        "trace_only": True,
        "has_trace": True,
        "trace_id": entry["id"],
        "answer_exact_match": comparison.get("answer_exact_match"),
        "thoughts_glued": comparison.get("thoughts_glued"),
        "thought_order_drift": comparison.get("thought_order_drift"),
        "post_answer_thought": bool(comparison.get("post_answer_thought")),
        "prompt_preview": summary.get("prompt_preview"),
        "trace": trace,
    }


def log_signature(
    log_dir: Path, trace_dir: Path | None = None
) -> tuple[Any, ...]:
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
    target_trace_dir = resolve_trace_dir(log_dir, trace_dir)
    if target_trace_dir.is_dir():
        try:
            candidates.extend(target_trace_dir.glob("*.jsonl"))
        except OSError:
            pass
    for extra in (
        log_dir / TRACE_LAST_NAME,
        target_trace_dir / TRACE_LAST_NAME,
        trace_toggle_path(log_dir),
    ):
        try:
            if extra.exists() or extra.is_symlink():
                candidates.append(extra)
        except OSError:
            continue
    for path in sorted(candidates, key=lambda item: str(item)):
        key = str(path)
        if any(item[0] == key for item in items):
            continue
        try:
            st = path.stat()
            items.append((key, st.st_mtime_ns, st.st_size))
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
    print(f"时间       : {fmt_local_datetime(turn.get('started_at'))}")
    print(f"回合       : {turn.get('turn_id', '-')}  会话: {turn.get('session_id', '-') or '-'}")
    print(
        f"类型       : {'测试/合成流量' if turn.get('isTestTraffic') else '真实 T3 会话'}"
        f"    来源: {turn.get('src_cn', '-')}"
    )
    print(
        f"状态       : {turn.get('status', '-')}    总耗时: {turn.get('duration_cn', '-')}"
        f"    停止原因: {turn.get('stop_reason_cn', '-')}（{because_cn(turn.get('because'))}）"
    )
    layers = turn.get("layers") or []
    if layers:
        print(f"分层日志   : {'、'.join(f'[{layer}]' for layer in layers)}")
    print("因果链     : [db] → [engine] → [presenter] → [acp]（[ax] 控制动作）")
    if turn.get("has_trace"):
        exact = turn.get("answer_exact_match")
        exact_text = "✅ 一致" if exact is True else ("❌ 不一致" if exact is False else "⏳ 进行中")
        print(f"正文一致性 : {exact_text}")
    print()
    print("阶段瀑布")
    for phase in turn.get("phases", []):
        print(
            f"  - {phase['label']}: {fmt_duration(phase['duration_ms'])}"
            f"（+{phase['start_ms']}ms → +{phase['end_ms']}ms）"
        )
    if turn.get("phase_changes"):
        print("  阶段切换:")
        for change in turn.get("phase_changes", []):
            print(
                f"    - +{change.get('elapsed_ms', 0)}ms "
                f"{change.get('from', '-') or '-'} → {change.get('to', '-') or '-'}"
                + (
                    f"（原因 {because_cn(change.get('reason'))}）"
                    if change.get("reason")
                    else ""
                )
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
        prefix = ""
        if entry.get("layer"):
            prefix += f"[{entry.get('layer')}] "
        if entry.get("obs_seq") is not None:
            prefix += f"obs#{entry.get('obs_seq')} "
        if entry.get("type") == "heartbeat":
            if entry.get("count", 0) < 2:
                continue
            print(
                f"  {fmt_elapsed(entry.get('elapsed_ms'))}  {prefix}{entry.get('summary')}"
            )
        else:
            print(
                f"  {fmt_elapsed(entry.get('elapsed_ms'))}  {prefix}{entry.get('summary')}"
            )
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
                prefix = event_layer_prefix(event)
                if event["kind"] in OBSERVATION_KINDS:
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
                            f"{prefix}{translate_event(event, show_titles)}"
                        )
                else:
                    flush_pending()
                    print(
                        f"{fmt_elapsed(event.get('elapsed_ms'))} "
                        f"{prefix}{translate_event(event, show_titles)}"
                    )
        time.sleep(0.2)


def print_exact_text_block(text: str) -> None:
    lines = str(text or "").split("\n")
    print("    原文 ┌" + "─" * 24)
    for line in lines:
        print(f"         │ {line}")
    print("         └" + "─" * 24)


def unified_text_diff(
    left: str,
    right: str,
    left_label: str = "DB 最终读到",
    right_label: str = "T3 实际拼出",
) -> list[str]:
    left = str(left or "")
    right = str(right or "")
    if left == right:
        return [f"  （完全一致，{len(left)} 字）"]
    left_lines = left.splitlines(keepends=True) or [left]
    right_lines = right.splitlines(keepends=True) or [right]
    return list(
        difflib.unified_diff(
            left_lines, right_lines, fromfile=left_label, tofile=right_label, n=3
        )
    )


def print_trace_report(trace: dict[str, Any]) -> None:
    summary = trace.get("summary", {})
    comparison = trace.get("comparison", {})
    print("ACP 内容抓包报告（DB 读取 vs T3 收到）")
    print("=" * 64)
    print(f"抓包文件   : {trace.get('file_name', '-')}  (id={trace.get('id', '-')})")
    print(
        f"回合/会话  : {trace.get('turn_id', '-') or '-'} / "
        f"{trace.get('session_id', '-') or '-'}"
    )
    print(f"开始时间   : {fmt_local_datetime(trace.get('started_at'))}")
    print(
        f"触发方式   : {summary.get('trace_trigger', '-') or '-'}    "
        "因果链: [db] → [engine] → [presenter] → [acp]（[ax] 控制动作）"
    )
    print(
        f"客户端适配 : {summary.get('client_adapter', '-') or '-'}    "
        f"引擎事件: {comparison.get('engine_event_count', 0)} 个 / "
        f"呈现器决策: {comparison.get('presenter_decision_count', 0)} 个"
    )
    print(
        f"提示词     : {summary.get('prompt_len', '-')} 字    "
        f"预览: {trace_preview(str(summary.get('prompt_preview') or ''), 80)}"
    )
    print(
        f"事件数     : {trace.get('event_count', 0)}"
        f"（跳过损坏行 {trace.get('skipped_lines', 0)}）"
    )
    print()
    print("最终结果对照")
    print("-" * 64)
    exact = comparison.get("answer_exact_match")
    if exact is True:
        badge = "✅ 一致"
    elif exact is False:
        badge = "❌ 不一致"
    else:
        badge = "⏳ 进行中（尚无 turn_end）"
    print(f"正文一致性 : {badge}")
    print(
        f"正文长度   : DB {comparison.get('db_answer_len', 0)} 字 vs "
        f"T3 拼接 {comparison.get('client_answer_len', 0)} 字"
    )
    if comparison.get("post_answer_thought"):
        thought_status = "❌ 思考拆段（正文发出后又推送了思考块）"
    elif comparison.get("thoughts_glued"):
        thought_status = "❌ 黏连无换行"
    elif (
        comparison.get("thought_order_drift")
        and comparison.get("thoughts_complete")
    ):
        thought_status = "⚠️ 顺序漂移（内容完整且已换行）"
    elif comparison.get("thoughts_exact_match"):
        thought_status = "一致"
    else:
        thought_status = "不一致"
    print(
        f"思考长度   : DB {summary.get('db_thoughts_len', 0)} 字 vs "
        f"T3 收到 {summary.get('client_thoughts_len', 0)} 字"
        f"（{thought_status}）"
    )
    print(
        f"发送包数   : 正文 {comparison.get('answer_chunk_count', 0)} / "
        f"思考 {comparison.get('thought_chunk_count', 0)} / "
        f"状态 {comparison.get('status_chunk_count', 0)} / "
        f"工具 {comparison.get('tool_call_count', 0)}（{comparison.get('tool_call_chunk_count', 0)} 次） / "
        f"图片 {comparison.get('emitted_image_count', 0)}/{comparison.get('db_image_count', 0)} 张，"
        f"重排 {comparison.get('reflow_count', 0)} 次，"
        f"呈现器丢弃 {comparison.get('presenter_drop_count', 0)} 次，"
        f"f31 状态抑制 {comparison.get('suppressed_status_drop_count', 0)} 条，"
        f"图片去重 {comparison.get('duplicate_image_drop_count', 0)} 张"
    )
    reflow_n = int(comparison.get("reflow_count") or 0)
    print(
        f"零重排校验 : {'✅ 零重排' if reflow_n == 0 else f'❌ 发生 {reflow_n} 次重排'}"
    )
    print(
        f"状态/Remy  : Remy 状态 {comparison.get('final_remy_status_lines', 0)} 行，"
        f"目标 {comparison.get('final_goal_status', '-') or '-'}，"
        f"追问块={comparison.get('final_has_elicitations_block')}，"
        f"等待浏览器用户={comparison.get('final_browser_waiting_for_user')}，"
        f"Remy 完成={comparison.get('final_remy_task_complete')}"
    )
    print(
        f"最终状态   : stopReason={summary.get('stop_reason_cn', '-')}"
        f"（{summary.get('stop_reason', '-') or '-'}），原因 {summary.get('because_cn', '-')}"
    )
    print(
        f"完成/投递  : completionSignal={comparison.get('final_completion_signal', '-') or '-'}，"
        f"deliveryStatus={comparison.get('final_delivery_status', '-') or '-'}，"
        f"wasStopped={comparison.get('final_was_stopped')}"
    )
    print(
        f"活动/操作  : act={comparison.get('final_activity_block_count')}，"
        f"opt={comparison.get('final_operation_count')}"
    )
    print()
    print("自动异常检测")
    if trace.get("anomalies"):
        for item in trace["anomalies"]:
            print(
                f"  [{item.get('severity', 'warn')}] {item.get('title', '')}: "
                f"{item.get('detail', '')}"
            )
    else:
        print("  未发现同步异常")
    print()
    print("逐帧时间轴（DB 读取 / Diff 决策 / ACP 增量 / 回合结束）")
    print("-" * 64)
    for frame in trace.get("frames", []):
        elapsed = frame.get("elapsed_ms", 0)
        gap = frame.get("gap_ms", 0)
        wall = fmt_local_time(frame.get("ts"))
        frame_type = frame.get("type")
        if frame_type == "observation_change":
            data = frame.get("data") or {}
            answer_diff = frame.get("answer_diff") or {}
            thoughts_diff = frame.get("thoughts_diff") or {}
            print(
                f"+{elapsed}ms（本机 {wall}，间隔 +{gap}ms）🟦 DB 读取变化 #{frame.get('seq')}："
                f"来源 {src_cn(data.get('source'))}，answerLen={data.get('answerLen')}"
                f"（{frame.get('answer_change_kind')}），"
                f"thoughtChangeKind={frame.get('thought_change_kind')}，"
                f"completionSignal={data.get('completionSignal')}，"
                f"stopVisible={data.get('stopVisible')}，"
                f"act={data.get('activityBlockCount')}，"
                f"opt={data.get('operationCount')}，rows={data.get('rowCount')}"
                f"，obsSeq={data.get('obsSeq')}"
                + (
                    f"，f21={data.get('thoughtField21Count')}"
                    if as_int(data.get("thoughtField21Count")) not in (None, 0)
                    else ""
                )
                + (
                    f"，工具调用 {data.get('toolCallCount')}"
                    if as_int(data.get("toolCallCount")) not in (None, 0)
                    else ""
                )
                + (
                    f"，图片 {data.get('generatedImageCount')}"
                    if as_int(data.get("generatedImageCount")) not in (None, 0)
                    else ""
                )
                + (
                    f"，Remy 状态 {_remy_status_count_from_obs(data)} 行"
                    if _remy_status_count_from_obs(data)
                    else ""
                )
                + (
                    f"，目标 {data.get('goalStatus')}"
                    if data.get("goalStatus") not in (None, "")
                    else ""
                )
                + (
                    "，追问块"
                    if _as_bool(data.get("hasElicitationsBlock"))
                    else ""
                )
                + (
                    "，等待浏览器用户"
                    if _as_bool(data.get("browserWaitingForUser"))
                    else ""
                )
            )
            if (
                thoughts_diff.get("added")
                or thoughts_diff.get("removed")
                or thoughts_diff.get("changed")
            ):
                for item in thoughts_diff.get("added") or []:
                    print(f"    思考 + [{item.get('index')}] {item.get('text')}")
                for item in thoughts_diff.get("removed") or []:
                    print(f"    思考 - [{item.get('index')}] {item.get('text')}")
                for item in thoughts_diff.get("changed") or []:
                    print(
                        f"    思考 ~ [{item.get('index')}] {item.get('before')} → "
                        f"{item.get('after')}"
                    )
            elif data.get("thoughts"):
                print(
                    f"    思考（{len(data.get('thoughts') or [])} 行）："
                    + " / ".join(str(x) for x in data.get("thoughts") or [])
                )
            if answer_diff.get("kind") and answer_diff.get("kind") != "unchanged":
                if answer_diff.get("removed"):
                    print(
                        "    正文删除："
                        + json.dumps(answer_diff.get("removed"), ensure_ascii=False)
                    )
                if answer_diff.get("added"):
                    print(
                        "    正文新增："
                        + json.dumps(answer_diff.get("added"), ensure_ascii=False)
                    )
            if data.get("answer"):
                print(
                    f"    当前正文（{len(str(data.get('answer')))} 字）："
                    + json.dumps(str(data.get("answer")), ensure_ascii=False)
                )
            else:
                print("    当前正文：（空）")
        elif frame_type == "diff_decision":
            print(
                f"+{elapsed}ms（本机 {wall}，间隔 +{gap}ms）🟨 Diff 决策[{frame.get('stream')}] "
                f"{frame.get('diff_label')}：{frame.get('summary')}"
            )
            if frame.get("held_tail"):
                print(
                    "    扣留尾部原文："
                    + json.dumps(frame.get("held_tail"), ensure_ascii=False)
                )
        elif frame_type == "engine_event":
            print(
                f"+{elapsed}ms（本机 {wall}，间隔 +{gap}ms）⚙️ 引擎事件 "
                f"{frame.get('event_label') or frame.get('event')}：{frame.get('summary')}"
            )
        elif frame_type == "presenter_decision":
            action = str(frame.get("action") or "")
            expected_drop = (
                action == "drop"
                and str(frame.get("reason") or "") in EXPECTED_DROP_REASONS
            )
            if expected_drop:
                icon = "ℹ️ 呈现器抑制"
            elif action == "drop":
                icon = "⛔ 呈现器丢弃"
            else:
                icon = "🎯 呈现器发送"
            print(
                f"+{elapsed}ms（本机 {wall}，间隔 +{gap}ms）{icon} "
                f"stream={frame.get('stream') or '-'} client={frame.get('client') or '-'} "
                f"reason={frame.get('reason') or '-'}：{frame.get('summary')}"
            )
            if frame.get("text"):
                print_exact_text_block(str(frame.get("text") or ""))
        elif frame_type == "acp_send":
            data = frame.get("data") or {}
            message_id = data.get("messageId")
            message_suffix = (
                f"，id={message_id}"
                if isinstance(message_id, str) and message_id
                and frame.get("kind") == "agent_thought_chunk"
                else ""
            )
            source = data.get("source")
            source_suffix = (
                "（f31 状态进度）"
                if frame.get("is_status")
                else (f"，source={source}" if source else "")
            )
            print(
                f"+{elapsed}ms（本机 {wall}，间隔 +{gap}ms）🟩 发给 T3 #{frame.get('seq')} "
                f"{frame.get('kind')}：deltaLen={data.get('deltaLen')}，"
                f"cumulativeLen={data.get('cumulativeLen')}，"
                f"reflowed={data.get('reflowed')}，obsSeq={data.get('obsSeq')}，"
                f"延迟={frame.get('latency_ms')}ms{message_suffix}{source_suffix}"
            )
            if frame.get("is_tool"):
                print(
                    f"    toolCallId={data.get('toolCallId')}，"
                    f"toolKind={data.get('toolKind')}，"
                    f"status={data.get('status')}，"
                    f"toolCallChunkCount={data.get('toolCallChunkCount')}"
                )
            elif frame.get("is_image"):
                print(
                    f"    imageKey={data.get('imageKey')}，"
                    f"mimeType={data.get('mimeType')}，"
                    f"byteSize={data.get('byteSize')}，"
                    f"renderMode={data.get('renderMode')}，"
                    f"imageChunkCount={data.get('imageChunkCount')}"
                )
            else:
                print_exact_text_block(str(data.get("text") or ""))
        elif frame_type == "turn_end":
            print(f"+{elapsed}ms（本机 {wall}，间隔 +{gap}ms）🏁 {frame.get('summary')}")
            data = frame.get("data") or {}
            if (
                data.get("finalClientStatus")
                or data.get("finalRemyStatusLines")
                or data.get("toolCallCount") is not None
                or data.get("dbImageCount") is not None
            ):
                print(
                    f"    最终状态块={data.get('statusChunkCount', '-')}，"
                    f"呈现器丢弃={data.get('presenterDropCount', '-')}，"
                    f"工具调用={data.get('toolCallCount', '-')}，"
                    f"图片={data.get('emittedImageCount', '-')}/{data.get('dbImageCount', '-')}，"
                    f"最终状态 {len(str(data.get('finalClientStatus') or ''))} 字，"
                    f"Remy 状态 {_count_lines(data.get('finalRemyStatusLines'))} 行"
                )
        else:
            print(f"+{elapsed}ms（本机 {wall}，间隔 +{gap}ms）{frame.get('summary')}")
    print()
    print("最终结果并排对比")
    print("-" * 64)
    print(f"【DB 最终读到的正文】（{len(str(comparison.get('db_answer') or ''))} 字）")
    print(str(comparison.get("db_answer") or "（空）"))
    print()
    print(
        f"【T3 Code 实际拼出的正文】（{len(str(comparison.get('client_answer') or ''))} 字）"
    )
    print(str(comparison.get("client_answer") or "（空）"))
    print()
    print("【正文统一 Diff】")
    for line in unified_text_diff(
        str(comparison.get("db_answer") or ""),
        str(comparison.get("client_answer") or ""),
    ):
        print(line.rstrip("\n"))
    print()
    print("【思考摘要统一 Diff】")
    for line in unified_text_diff(
        str(comparison.get("db_thoughts_text") or ""),
        str(comparison.get("client_thoughts_text") or ""),
        left_label="DB 思考摘要",
        right_label="T3 收到思考",
    ):
        print(line.rstrip("\n"))


def follow_trace(path: Path, show_titles: bool = False) -> None:
    print(f"实时跟踪内容抓包：{path}（Ctrl-C 退出）")
    offset = 0
    file_id: tuple[int, int] | None = None
    partial = ""
    prev_answer = ""
    prev_thoughts: list[str] = []
    obs_ts: dict[str, float | None] = {}
    last_obs_ts: float | None = None
    client_answer = ""
    client_thoughts = ""
    client_status = ""
    last_thought_message_id: str | None = None
    last_status_message_id: str | None = None

    def handle_line(raw: str) -> None:
        nonlocal prev_answer, prev_thoughts, last_obs_ts, client_answer, client_thoughts, client_status, last_thought_message_id, last_status_message_id
        raw = raw.strip()
        if not raw:
            return
        try:
            event = json.loads(raw)
        except Exception:
            return
        if not isinstance(event, dict):
            return
        ev_type = str(event.get("type") or "")
        elapsed = as_int(event.get("elapsedMs"), 0) or 0
        if ev_type == "turn_begin":
            prev_answer = ""
            prev_thoughts = []
            obs_ts.clear()
            last_obs_ts = None
            client_answer = ""
            client_thoughts = ""
            client_status = ""
            last_thought_message_id = None
            last_status_message_id = None
            print(
                f"\n── 新回合 turnId={event.get('turnId', '-')} "
                f"本机 {fmt_local_time(event.get('ts'))} "
                f"提示词 {event.get('promptLen', '-')} 字 "
                f"触发={event.get('traceTrigger', '-')} "
                f"适配器={event.get('clientAdapter', '-') or '-'} ──"
            )
            print(f"   预览：{trace_preview(str(event.get('promptPreview') or ''), 80)}")
            return
        if ev_type == "observation_change":
            answer = str(event.get("answer") or "")
            thoughts = event.get("thoughts") if isinstance(event.get("thoughts"), list) else []
            thoughts = [str(item) for item in thoughts]
            answer_diff = compute_text_tail_diff(prev_answer, answer)
            thoughts_diff = compute_thoughts_diff(prev_thoughts, thoughts)
            prev_answer = answer
            prev_thoughts = thoughts
            seq = event.get("seq")
            ts_ms = parse_iso_epoch(str(event.get("ts") or ""))
            if seq is not None:
                obs_ts[str(seq)] = ts_ms
            last_obs_ts = ts_ms
            print(
                f"+{elapsed}ms（本机 {fmt_local_time(event.get('ts'))}）"
                f"🟦 DB 读取变化 #{seq}：来源 {src_cn(event.get('source'))}，"
                f"正文 {len(answer)} 字（{event.get('answerChangeKind') or answer_diff['kind']}），"
                f"思考 {len(thoughts)} 行（{event.get('thoughtChangeKind') or '-'}），"
                f"completionSignal={event.get('completionSignal')}，"
                f"stopVisible={event.get('stopVisible')}，"
                f"act={event.get('activityBlockCount')}，"
                f"opt={event.get('operationCount')}，rows={event.get('rowCount')}，"
                f"obsSeq={event.get('obsSeq')}"
                + (
                    f"，f21={event.get('thoughtField21Count')}"
                    if as_int(event.get("thoughtField21Count")) not in (None, 0)
                    else ""
                )
                + (
                    f"，Remy 状态 {_remy_status_count_from_obs(event)} 行"
                    if _remy_status_count_from_obs(event)
                    else ""
                )
                + (
                    f"，目标 {event.get('goalStatus')}"
                    if event.get("goalStatus") not in (None, "")
                    else ""
                )
            )
            for item in thoughts_diff.get("added") or []:
                print(f"    思考 + [{item.get('index')}] {item.get('text')}")
            for item in thoughts_diff.get("removed") or []:
                print(f"    思考 - [{item.get('index')}] {item.get('text')}")
            for item in thoughts_diff.get("changed") or []:
                print(
                    f"    思考 ~ [{item.get('index')}] {item.get('before')} → "
                    f"{item.get('after')}"
                )
            if answer_diff.get("removed"):
                print(
                    "    正文删除："
                    + json.dumps(answer_diff.get("removed"), ensure_ascii=False)
                )
            if answer_diff.get("added"):
                print(
                    "    正文新增："
                    + json.dumps(answer_diff.get("added"), ensure_ascii=False)
                )
            if answer:
                print("    当前正文：" + json.dumps(answer, ensure_ascii=False))
            return
        if ev_type == "diff_decision":
            label = DIFF_DECISION_CN.get(
                str(event.get("kind") or ""), str(event.get("kind") or "未知")
            )
            print(
                f"+{elapsed}ms（本机 {fmt_local_time(event.get('ts'))}）"
                f"🟨 Diff 决策[{event.get('stream')}] {label}："
                f"已发 {event.get('emittedLen')} / 权威 {event.get('authoritativeLen')}，"
                f"delta={event.get('delta')!r}，note={event.get('note')}"
            )
            if event.get("heldTail"):
                print(
                    "    扣留尾部原文："
                    + json.dumps(str(event.get("heldTail")), ensure_ascii=False)
                )
            return
        if ev_type == "engine_event":
            event_name = str(event.get("event") or "")
            label = ENGINE_EVENT_CN.get(event_name, event_name or "未知")
            details: list[str] = []
            if event.get("fromPhase") not in (None, "") or event.get("toPhase") not in (None, ""):
                details.append(
                    f"阶段 {event.get('fromPhase') or '-'} → {event.get('toPhase') or '-'}"
                )
            if event.get("phase") not in (None, ""):
                details.append(f"当前阶段 {event.get('phase')}")
            if event.get("reason") not in (None, ""):
                details.append(f"原因 {because_cn(event.get('reason'))}")
            if event.get("emittedLen") is not None or event.get("authoritativeLen") is not None:
                details.append(
                    f"已发 {event.get('emittedLen', '-')} / 权威 {event.get('authoritativeLen', '-')} 字"
                )
            if event.get("heldChars") is not None:
                details.append(f"暂留 {event.get('heldChars')} 字")
            if event.get("flushedChars") is not None:
                details.append(f"释放 {event.get('flushedChars')} 字")
            if event.get("reflowed") is not None:
                details.append(f"重排={'是' if _as_bool(event.get('reflowed')) else '否'}")
            print(
                f"+{elapsed}ms（本机 {fmt_local_time(event.get('ts'))}）"
                f"⚙️ 引擎事件 {label}（{event_name or '-'}）obsSeq={event.get('obsSeq')}"
                + (f"：{'；'.join(details)}" if details else "")
            )
            return
        if ev_type == "presenter_decision":
            action = str(event.get("action") or "")
            stream = str(event.get("stream") or "")
            stream_cn = PRESENTER_STREAM_CN.get(stream, stream or "未知")
            reason = str(event.get("reason") or "")
            source = event.get("source")
            text = str(event.get("text") or "")
            event_image_key = str(event.get("imageKey") or "")
            image_key_note = (
                f" imageKey={event_image_key}" if event_image_key else ""
            )
            if action == "drop" and reason in EXPECTED_DROP_REASONS:
                reason_cn = PRESENTER_DROP_REASON_CN.get(reason, reason or "未知")
                print(
                    f"+{elapsed}ms（本机 {fmt_local_time(event.get('ts'))}）"
                    f"ℹ️ 呈现器抑制{stream_cn}块 seq={event.get('seq')} "
                    f"obsSeq={event.get('obsSeq')} client={event.get('client')} "
                    f"reason={reason}（{reason_cn}）textLen={event.get('textLen')} "
                    f"source={source or '-'} id={event.get('messageId') or '-'}"
                    f"{image_key_note}"
                )
            elif action == "drop":
                reason_cn = PRESENTER_DROP_REASON_CN.get(reason, reason or "未知")
                print(
                    f"+{elapsed}ms（本机 {fmt_local_time(event.get('ts'))}）"
                    f"⛔ 呈现器丢弃{stream_cn}块 seq={event.get('seq')} "
                    f"obsSeq={event.get('obsSeq')} client={event.get('client')} "
                    f"reason={reason}（{reason_cn}）textLen={event.get('textLen')} "
                    f"source={source or '-'} id={event.get('messageId') or '-'}"
                    f"{image_key_note}"
                )
            else:
                print(
                    f"+{elapsed}ms（本机 {fmt_local_time(event.get('ts'))}）"
                    f"🎯 呈现器发送{stream_cn}块 seq={event.get('seq')} "
                    f"obsSeq={event.get('obsSeq')} client={event.get('client')} "
                    f"source={source or '-'} id={event.get('messageId') or '-'} "
                    f"textLen={event.get('textLen')} cumulativeLen={event.get('cumulativeLen')} "
                    f"reflowed={event.get('reflowed')}"
                )
                if text:
                    print_exact_text_block(text)
            return
        if ev_type == "acp_send":
            kind = str(event.get("kind") or "")
            text = str(event.get("text") or "")
            source = event.get("source")
            is_status = kind == "agent_thought_chunk" and source == "f31"
            is_tool = kind in ("tool_call", "tool_call_update")
            is_image = kind == "agent_message_chunk" and source == "image"
            obs_seq = event.get("obsSeq")
            ts_ms = parse_iso_epoch(str(event.get("ts") or ""))
            base_ts = obs_ts.get(str(obs_seq)) if obs_seq is not None else None
            if base_ts is None:
                base_ts = last_obs_ts
            latency = None
            if ts_ms is not None and base_ts is not None:
                latency = max(0, int(round((ts_ms - base_ts) * 1000)))
            if is_image:
                pass
            elif is_tool:
                pass
            elif kind == "agent_message_chunk":
                client_answer += text
            elif kind == "agent_thought_chunk":
                if is_status:
                    client_status = append_client_chunk(
                        client_status,
                        text,
                        event.get("messageId"),
                        last_status_message_id,
                    )
                    last_status_message_id = event.get("messageId")
                else:
                    client_thoughts = append_client_chunk(
                        client_thoughts,
                        text,
                        event.get("messageId"),
                        last_thought_message_id,
                    )
                    last_thought_message_id = event.get("messageId")
            message_id = event.get("messageId")
            id_suffix = (
                f"，id={message_id}"
                if isinstance(message_id, str)
                and message_id
                and kind == "agent_thought_chunk"
                else ""
            )
            source_suffix = (
                "，source=f31（状态进度）"
                if is_status
                else (f"，source={source}" if source else "")
            )
            print(
                f"+{elapsed}ms（本机 {fmt_local_time(event.get('ts'))}）"
                f"🟩 发给 T3 #{event.get('seq')} {kind}："
                f"deltaLen={event.get('deltaLen')}，"
                f"cumulativeLen={event.get('cumulativeLen')}，"
                f"reflowed={event.get('reflowed')}，obsSeq={obs_seq}，延迟={latency}ms"
                f"{id_suffix}{source_suffix}"
            )
            if is_tool:
                print(
                    f"    toolCallId={event.get('toolCallId')}，"
                    f"toolKind={event.get('toolKind')}，"
                    f"status={event.get('status')}，"
                    f"toolCallChunkCount={event.get('toolCallChunkCount')}"
                )
            elif is_image:
                print(
                    f"    imageKey={event.get('imageKey')}，"
                    f"mimeType={event.get('mimeType')}，"
                    f"byteSize={event.get('byteSize')}，"
                    f"renderMode={event.get('renderMode')}，"
                    f"imageChunkCount={event.get('imageChunkCount')}"
                )
            else:
                print_exact_text_block(text)
            return
        if ev_type == "turn_end":
            db_answer = str(event.get("finalDbAnswer") or prev_answer)
            client_answer_final = str(event.get("finalClientAnswer") or client_answer)
            exact = event.get("answerExactMatch")
            if not isinstance(exact, bool):
                exact = db_answer == client_answer_final
            print(
                f"+{elapsed}ms（本机 {fmt_local_time(event.get('ts'))}）"
                f"🏁 回合结束：stopReason={stop_reason_cn(event.get('stopReason'))}，"
                f"原因 {because_cn(event.get('because'))}，"
                f"正文一致性={'✅ 一致' if exact else '❌ 不一致'}"
                f"（DB {len(db_answer)} 字 vs T3 {len(client_answer_final)} 字）"
            )
            print(
                f"    发送包数：正文 {event.get('answerChunkCount')} / "
                f"思考 {event.get('thoughtChunkCount')} / "
                f"状态 {event.get('statusChunkCount', '-')} / "
                f"工具 {event.get('toolCallCount', '-')} / "
                f"图片 {event.get('emittedImageCount', '-')}/{event.get('dbImageCount', '-')}，"
                f"重排 {event.get('reflowCount')} 次，"
                f"呈现器丢弃 {event.get('presenterDropCount', '-')} 次，"
                f"completionSignal={event.get('finalCompletionSignal')}，"
                f"deliveryStatus={event.get('finalDeliveryStatus')}"
            )
            print(
                f"    最终状态：state={len(str(event.get('finalClientStatus') or client_status))} 字，"
                f"Remy 状态 {_count_lines(event.get('finalRemyStatusLines'))} 行，"
                f"目标 {event.get('finalGoalStatus', '-') or '-'}，"
                f"追问块={event.get('finalHasElicitationsBlock')}，"
                f"等待浏览器用户={event.get('finalBrowserWaitingForUser')}，"
                f"Remy 完成={event.get('finalRemyTaskComplete')}"
            )
            print("    【正文统一 Diff】")
            for line in unified_text_diff(db_answer, client_answer_final):
                print("      " + line.rstrip("\n"))
            db_thoughts = event.get("finalDbThoughts")
            db_thoughts_text = (
                "\n\n".join(str(item) for item in db_thoughts)
                if isinstance(db_thoughts, list)
                else ""
            )
            client_thoughts_raw = event.get("finalClientThoughts")
            client_thoughts_text = (
                "\n\n".join(str(item) for item in client_thoughts_raw)
                if isinstance(client_thoughts_raw, list)
                else str(client_thoughts_raw or "")
            )
            print("    【思考摘要统一 Diff】")
            for line in unified_text_diff(
                db_thoughts_text,
                client_thoughts_text,
                left_label="DB 思考摘要",
                right_label="T3 收到思考",
            ):
                print("      " + line.rstrip("\n"))
            return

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
                print("检测到内容抓包文件轮换，开始跟踪新文件…")
                offset = 0
                partial = ""
            elif size < offset:
                print("检测到内容抓包文件被截断，开始跟踪新回合…")
                offset = 0
                partial = ""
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
            partial += chunk
            lines = partial.split("\n")
            partial = lines.pop()
            for line in lines:
                handle_line(line)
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
.diag-item.warn{border-left-color:var(--amber)}.diag-item.error{border-left-color:var(--red)}.diag-item.ok{border-left-color:var(--green)}.diag-item.info{border-left-color:var(--cyan);background:rgba(6,182,212,.06)}.diag-title{font-weight:700}.diag-detail{color:var(--muted);font-size:13px;margin-top:2px}
.rpc{width:100%;border-collapse:collapse}.rpc td,.rpc th{text-align:left;padding:7px 8px;border-bottom:1px solid var(--line)}.rpc th{color:var(--muted);font-weight:600}
details.timeline-item{margin:6px 0;border:1px solid var(--line);border-radius:10px;background:rgba(18,26,49,.78)}details.timeline-item summary{cursor:pointer;padding:9px 12px;display:flex;gap:10px;align-items:baseline}.timeline-item .t{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;color:var(--cyan);font-size:12px;flex:0 0 auto}.badge{font-size:11px;padding:1px 7px;border-radius:999px;background:#223052;color:#b9c9e8;flex:0 0 auto}
pre.raw{margin:0;padding:10px 12px;border-top:1px solid var(--line);overflow:auto;white-space:pre-wrap;word-break:break-word;color:#b8c7e4;font:12px/1.55 ui-monospace,SFMono-Regular,Menlo,monospace;background:#0a1122;border-radius:0 0 10px 10px}
.trace-grid{display:grid;grid-template-columns:1fr 1fr;gap:12px}.trace-pane{min-width:0}.trace-text{margin:0;white-space:pre-wrap;word-break:break-word;color:#c9d6f0;font:12.5px/1.6 ui-monospace,SFMono-Regular,Menlo,monospace;background:#0a1122;border:1px solid var(--line);border-radius:9px;padding:10px 12px;min-height:48px}.diff-add{background:rgba(34,197,94,.28);color:#c9f9da;border-radius:3px;padding:0 1px}.diff-del{background:rgba(239,68,68,.28);color:#ffd0d5;border-radius:3px;padding:0 1px;text-decoration:line-through;text-decoration-color:rgba(255,140,140,.55)}.diff-eq{color:#c9d6f0}
.trace-frame{border:1px solid var(--line);border-radius:10px;background:rgba(18,26,49,.78);padding:9px 11px;margin:8px 0}.trace-frame-head{display:flex;flex-wrap:wrap;gap:8px;align-items:baseline;font-size:13px}.trace-frame-body{margin-top:7px;color:#c9d6f0;font-size:12.5px}.trace-frame pre{margin:6px 0 0;white-space:pre-wrap;word-break:break-word;color:#c9d6f0;font:12px/1.55 ui-monospace,SFMono-Regular,Menlo,monospace;background:#0a1122;border:1px solid var(--line);border-radius:8px;padding:8px 10px}.exact-text{background:#0b1a16!important;border-color:#1f4a3a!important}.held-tail{color:#ffd18a;white-space:pre-wrap;word-break:break-word}.trace-tag{display:inline-block;font-size:11px;padding:1px 7px;border-radius:999px;background:#26345b;color:#c5d4f1}.trace-tag.ok{background:#163a2a;color:#9df3c4}.trace-tag.bad{background:#3d1d24;color:#ffb3bd}.thought-line{white-space:pre-wrap;word-break:break-word;font:12px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace;padding:1px 0}.thought-added{color:#9df3c4}.thought-removed{color:#ffb3bd;text-decoration:line-through}.thought-changed{color:#ffd18a}
@media(max-width:820px){.cols{grid-template-columns:1fr}}
"""


def _esc_html(value: Any) -> str:
    return html.escape("" if value is None else str(value), quote=True)


def _render_diff_ops_html(ops: list[dict[str, Any]], side: str) -> str:
    parts: list[str] = []
    for op in ops or []:
        tag = op.get("op")
        if side == "left":
            if tag == "insert":
                continue
            text = str(op.get("left_text") or "")
            cls = "diff-del" if tag in ("delete", "replace") else "diff-eq"
        else:
            if tag == "delete":
                continue
            text = str(op.get("right_text") or "")
            cls = "diff-add" if tag in ("insert", "replace") else "diff-eq"
        if not text:
            continue
        parts.append(f'<span class="{cls}">{_esc_html(text)}</span>')
    return "".join(parts) or '<span class="muted">（空）</span>'


def render_trace_report_html(trace: dict[str, Any]) -> str:
    esc = _esc_html
    comparison = trace.get("comparison") or {}
    summary = trace.get("summary") or {}
    exact = comparison.get("answer_exact_match")
    if exact is True:
        exact_html = '<span class="trace-tag ok">✅ 一致</span>'
    elif exact is False:
        exact_html = '<span class="trace-tag bad">❌ 不一致</span>'
    else:
        exact_html = '<span class="trace-tag">⏳ 进行中</span>'
    overview = (
        '<div class="kpis">'
        f'<div class="card kpi"><div class="label">正文一致性</div><div class="value">{exact_html}</div></div>'
        f'<div class="card kpi"><div class="label">DB 最终字数 / T3 收到字数</div><div class="value">{esc(comparison.get("db_answer_len", 0))} / {esc(comparison.get("client_answer_len", 0))} 字</div></div>'
        f'<div class="card kpi"><div class="label">发送正文包 / 思考包 / 状态块</div><div class="value">{esc(comparison.get("answer_chunk_count", 0))} / {esc(comparison.get("thought_chunk_count", 0))} / {esc(comparison.get("status_chunk_count", 0))}</div></div>'
        f'<div class="card kpi"><div class="label">工具调用 / 图片（DB→已发）</div><div class="value">{esc(comparison.get("tool_call_count", 0))}（{esc(comparison.get("tool_call_chunk_count", 0))} 次） / {esc(comparison.get("db_image_count", 0))} → {esc(comparison.get("emitted_image_count", 0))}</div></div>'
        f'<div class="card kpi"><div class="label">重排次数 / 呈现器丢弃 / f31 抑制 / 图片去重</div><div class="value">{esc(comparison.get("reflow_count", 0))} / {esc(comparison.get("presenter_drop_count", 0))} / {esc(comparison.get("suppressed_status_drop_count", 0))} / {esc(comparison.get("duplicate_image_drop_count", 0))}</div></div>'
        f'<div class="card kpi"><div class="label">客户端适配器</div><div class="value">{esc(summary.get("client_adapter") or "-")}</div></div>'
        f'<div class="card kpi"><div class="label">最终状态块 / Remy 状态行</div><div class="value">{esc(len(str(comparison.get("final_client_status") or "")))} 字 / {esc(comparison.get("final_remy_status_lines", 0))} 行</div></div>'
        f'<div class="card kpi"><div class="label">目标 / 追问块 / 等待用户</div><div class="value">{esc(comparison.get("final_goal_status") or "-")} / {esc(comparison.get("final_has_elicitations_block"))} / {esc(comparison.get("final_browser_waiting_for_user"))}</div></div>'
        f'<div class="card kpi"><div class="label">引擎事件 / 呈现器决策</div><div class="value">{esc(comparison.get("engine_event_count", 0))} / {esc(comparison.get("presenter_decision_count", 0))}</div></div>'
        f'<div class="card kpi"><div class="label">最终完成信号</div><div class="value">{esc(comparison.get("final_completion_signal") or "-")}</div></div>'
        f'<div class="card kpi"><div class="label">最终投递状态</div><div class="value">{esc(comparison.get("final_delivery_status") or "-")}</div></div>'
        "</div>"
    )
    anomalies = trace.get("anomalies") or []
    if anomalies:
        anomaly_html = '<div class="diag">' + "".join(
            f'<div class="diag-item {esc(item.get("severity", "info"))}">'
            f'<div class="diag-title">{esc(item.get("title"))}</div>'
            f'<div class="diag-detail">{esc(item.get("detail"))}</div></div>'
            for item in anomalies
        ) + "</div>"
    else:
        anomaly_html = (
            '<div class="diag"><div class="diag-item ok">'
            '<div class="diag-title">未发现同步异常</div>'
            '<div class="diag-detail">正文、思考与扣留释放均未检测到异常。</div></div></div>'
        )
    compare_html = (
        '<div class="trace-grid">'
        f'<div class="card trace-pane"><h3>DB 最终读到的正文（{esc(comparison.get("db_answer_len", 0))} 字）</h3>'
        f'<pre class="trace-text">{_render_diff_ops_html(comparison.get("answer_diff_ops") or [], "left")}</pre></div>'
        f'<div class="card trace-pane"><h3>T3 Code 拼接出的最终正文（{esc(comparison.get("client_answer_len", 0))} 字）</h3>'
        f'<pre class="trace-text">{_render_diff_ops_html(comparison.get("answer_diff_ops") or [], "right")}</pre></div>'
        "</div>"
        '<div class="trace-grid" style="margin-top:12px">'
        f'<div class="card trace-pane"><h3>DB 思考摘要（{esc(len(str(comparison.get("db_thoughts_text") or "")))} 字）</h3>'
        f'<pre class="trace-text">{_render_diff_ops_html(comparison.get("thoughts_diff_ops") or [], "left")}</pre></div>'
        f'<div class="card trace-pane"><h3>T3 收到思考全文（{esc(len(str(comparison.get("client_thoughts_text") or "")))} 字）</h3>'
        f'<pre class="trace-text">{_render_diff_ops_html(comparison.get("thoughts_diff_ops") or [], "right")}</pre></div>'
        "</div>"
    )
    frames_html_parts: list[str] = []
    for frame in trace.get("frames") or []:
        frame_type = frame.get("type")
        data = frame.get("data") or {}
        time_html = (
            f'<span class="t">{esc(fmt_local_time(frame.get("ts")))} · +{esc(frame.get("elapsed_ms", 0))}ms</span>'
            f'<span class="muted">间隔 +{esc(frame.get("gap_ms", 0))}ms</span>'
        )
        if frame_type == "observation_change":
            answer_diff = frame.get("answer_diff") or {}
            thoughts_diff = frame.get("thoughts_diff") or {}
            answer_body = ""
            if (
                answer_diff.get("kind")
                and answer_diff.get("kind") != "unchanged"
                and (answer_diff.get("removed") or answer_diff.get("added"))
            ):
                if answer_diff.get("removed"):
                    answer_body += (
                        f'<span class="diff-del">{esc(answer_diff.get("removed"))}</span>'
                    )
                if answer_diff.get("added"):
                    answer_body += (
                        f'<span class="diff-add">{esc(answer_diff.get("added"))}</span>'
                    )
            else:
                answer_body = esc(data.get("answer") or "（空）")
            thought_lines: list[str] = []
            added_indices = {item.get("index") for item in thoughts_diff.get("added") or []}
            changed_indices = {
                item.get("index") for item in thoughts_diff.get("changed") or []
            }
            for index, line in enumerate(data.get("thoughts") or []):
                cls = (
                    "thought-added"
                    if index in added_indices
                    else ("thought-changed" if index in changed_indices else "")
                )
                prefix = "+ " if index in added_indices else ("~ " if index in changed_indices else "  ")
                thought_lines.append(
                    f'<div class="thought-line {cls}">{esc(prefix + str(line))}</div>'
                )
            for item in thoughts_diff.get("removed") or []:
                thought_lines.append(
                    f'<div class="thought-line thought-removed">- {esc(item.get("text"))}</div>'
                )
            thought_html = "".join(thought_lines) or '<span class="muted">（无思考摘要）</span>'
            f21 = as_int(data.get("thoughtField21Count")) or 0
            f21_tag = (
                f'<span class="trace-tag">f21={esc(f21)}</span>' if f21 > 0 else ""
            )
            obs_seq = data.get("obsSeq")
            obs_seq_tag = (
                f'<span class="trace-tag">obsSeq={esc(obs_seq)}</span>'
                if obs_seq is not None
                else ""
            )
            remy_count = _remy_status_count_from_obs(data)
            status_tags = ""
            if remy_count:
                status_tags += (
                    f'<span class="trace-tag">Remy 状态 {esc(remy_count)} 行</span>'
                )
            if data.get("goalStatus") not in (None, ""):
                status_tags += (
                    f'<span class="trace-tag">目标 {esc(data.get("goalStatus"))}</span>'
                )
            if _as_bool(data.get("hasElicitationsBlock")):
                status_tags += '<span class="trace-tag">追问块</span>'
            if _as_bool(data.get("browserWaitingForUser")):
                status_tags += '<span class="trace-tag">等待浏览器用户</span>'
            if _as_bool(data.get("remyTaskComplete")):
                status_tags += '<span class="trace-tag">Remy 完成</span>'
            obs_tools = as_int(data.get("toolCallCount")) or 0
            if obs_tools:
                status_tags += f'<span class="trace-tag">工具调用 {esc(obs_tools)}</span>'
            obs_images = as_int(data.get("generatedImageCount")) or 0
            if obs_images:
                status_tags += f'<span class="trace-tag">图片 {esc(obs_images)}</span>'
            frames_html_parts.append(
                f'<div class="trace-frame"><div class="trace-frame-head">{time_html}'
                f'<span class="trace-tag">🟦 DB 读取变化 #{esc(frame.get("seq"))}</span>'
                f'<span class="trace-tag">来源 {esc(data.get("source") or "-")}</span>'
                f'{f21_tag}{obs_seq_tag}{status_tags}'
                f'<span class="trace-tag">completionSignal {esc(data.get("completionSignal") or "-")}</span>'
                f'<span class="trace-tag">stopVisible={esc(data.get("stopVisible"))}</span>'
                f'<span class="trace-tag">act={esc(data.get("activityBlockCount"))}</span>'
                f'<span class="trace-tag">opt={esc(data.get("operationCount"))}</span>'
                f'<span class="trace-tag">rows={esc(data.get("rowCount"))}</span>'
                f'<span class="muted">{esc(frame.get("summary"))}</span></div>'
                f'<div class="trace-frame-body"><b>思考摘要：</b>{thought_html}'
                f'<pre class="trace-text">{answer_body or "（空）"}</pre></div></div>'
            )
        elif frame_type == "diff_decision":
            held_html = (
                f'<div class="held-tail"><b>扣留了：</b><code>{esc(frame.get("held_tail"))}</code></div>'
                if frame.get("held_tail")
                else ""
            )
            frames_html_parts.append(
                f'<div class="trace-frame"><div class="trace-frame-head">{time_html}'
                f'<span class="trace-tag">🟨 Diff 引擎决策</span>'
                f'<span class="trace-tag">{esc(frame.get("diff_label") or frame.get("kind"))}</span>'
                f'<span class="muted">{esc(frame.get("summary"))}</span></div>'
                f'<div class="trace-frame-body">{held_html}</div></div>'
            )
        elif frame_type == "engine_event":
            engine_data = frame.get("data") or {}
            detail_tags = ""
            if engine_data.get("fromPhase") not in (None, "") or engine_data.get("toPhase") not in (None, ""):
                detail_tags += (
                    f'<span class="trace-tag">阶段 {esc(engine_data.get("fromPhase") or "-")} → '
                    f'{esc(engine_data.get("toPhase") or "-")}</span>'
                )
            if engine_data.get("phase") not in (None, ""):
                detail_tags += (
                    f'<span class="trace-tag">当前阶段 {esc(engine_data.get("phase"))}</span>'
                )
            if engine_data.get("reason") not in (None, ""):
                detail_tags += (
                    f'<span class="trace-tag">原因 {esc(engine_data.get("reason"))}</span>'
                )
            if engine_data.get("emittedLen") is not None or engine_data.get("authoritativeLen") is not None:
                detail_tags += (
                    f'<span class="trace-tag">已发 {esc(engine_data.get("emittedLen"))} / '
                    f'权威 {esc(engine_data.get("authoritativeLen"))}</span>'
                )
            if engine_data.get("heldChars") is not None:
                detail_tags += (
                    f'<span class="trace-tag">暂留 {esc(engine_data.get("heldChars"))} 字</span>'
                )
            if engine_data.get("flushedChars") is not None:
                detail_tags += (
                    f'<span class="trace-tag">释放 {esc(engine_data.get("flushedChars"))} 字</span>'
                )
            if engine_data.get("reflowed") is not None:
                detail_tags += (
                    f'<span class="trace-tag">重排={esc("是" if _as_bool(engine_data.get("reflowed")) else "否")}</span>'
                )
            frames_html_parts.append(
                f'<div class="trace-frame"><div class="trace-frame-head">{time_html}'
                f'<span class="trace-tag">⚙️ 引擎事件</span>'
                f'<span class="trace-tag">{esc(frame.get("event_label") or frame.get("event") or "-")}</span>'
                f'<span class="trace-tag">{esc(frame.get("event") or "-")}</span>'
                f'<span class="trace-tag">obsSeq={esc(frame.get("obs_seq"))}</span>'
                f'{detail_tags}'
                f'<span class="muted">{esc(frame.get("summary"))}</span></div></div>'
            )
        elif frame_type == "presenter_decision":
            is_drop = str(frame.get("action") or "") == "drop"
            expected_drop = is_drop and (
                str(frame.get("reason") or "") in EXPECTED_DROP_REASONS
            )
            if expected_drop:
                action_tag = '<span class="trace-tag">ℹ️ 抑制（预期）</span>'
                frame_style = ""
            elif is_drop:
                action_tag = '<span class="trace-tag bad">⛔ 丢弃</span>'
                frame_style = (
                    ' style="border-color:#7f2a35;background:rgba(61,29,36,.35)"'
                )
            else:
                action_tag = '<span class="trace-tag ok">🎯 发送</span>'
                frame_style = ""
            reason_raw = str(frame.get("reason") or "-")
            reason_cn = PRESENTER_DROP_REASON_CN.get(reason_raw, reason_raw)
            image_key_tag = (
                f'<span class="trace-tag">imageKey {esc(frame.get("image_key"))}</span>'
                if frame.get("image_key")
                else ""
            )
            decision_tags = (
                f'<span class="trace-tag">stream {esc(frame.get("stream") or "-")}</span>'
                f'<span class="trace-tag">client {esc(frame.get("client") or "-")}</span>'
                f'<span class="trace-tag">reason {esc(reason_raw)}（{esc(reason_cn)}）</span>'
                f'<span class="trace-tag">source {esc(frame.get("source") or "-")}</span>'
                f'<span class="trace-tag">id:{esc(frame.get("message_id") or "-")}</span>'
                f'{image_key_tag}'
                f'<span class="trace-tag">增量 {esc(frame.get("text_len"))} 字</span>'
                f'<span class="trace-tag">累计 {esc(frame.get("cumulative_len"))} 字</span>'
            )
            if frame.get("reflowed"):
                decision_tags += '<span class="trace-tag bad">reflow</span>'
            text_preview = (
                f'<pre class="trace-text exact-text">{esc(frame.get("text") or "")}</pre>'
                if frame.get("text")
                else ""
            )
            frames_html_parts.append(
                f'<div class="trace-frame"{frame_style}><div class="trace-frame-head">{time_html}'
                f'{action_tag}'
                f'<span class="trace-tag">呈现器决策 seq={esc(frame.get("seq"))} obsSeq={esc(frame.get("obs_seq"))}</span>'
                f'{decision_tags}'
                f'<span class="muted">{esc(frame.get("summary"))}</span></div>'
                f'<div class="trace-frame-body">{text_preview}</div></div>'
            )
        elif frame_type == "acp_send":
            message_id = data.get("messageId")
            id_tag = (
                f'<span class="trace-tag">id:{esc(message_id)}</span>'
                if isinstance(message_id, str)
                and message_id
                and frame.get("kind") == "agent_thought_chunk"
                else ""
            )
            source_tag = ""
            if frame.get("is_status"):
                source_tag = '<span class="trace-tag ok">f31 状态进度</span>'
            elif data.get("source"):
                source_tag = f'<span class="trace-tag">source {esc(data.get("source"))}</span>'
            if frame.get("is_tool"):
                body_html = (
                    f'<div class="trace-frame-body">'
                    f'<span class="trace-tag">toolCallId {esc(data.get("toolCallId") or "-")}</span>'
                    f'<span class="trace-tag">toolKind {esc(data.get("toolKind") or "-")}</span>'
                    f'<span class="trace-tag">status {esc(data.get("status") or "-")}</span>'
                    f'<span class="trace-tag">toolCallChunkCount {esc(data.get("toolCallChunkCount") if data.get("toolCallChunkCount") is not None else "-")}</span>'
                    f'</div>'
                )
                extra_tags = (
                    f'<span class="trace-tag">toolCallId {esc(data.get("toolCallId") or "-")}</span>'
                    f'<span class="trace-tag">toolKind {esc(data.get("toolKind") or "-")}</span>'
                    f'<span class="trace-tag">status {esc(data.get("status") or "-")}</span>'
                )
            elif frame.get("is_image"):
                body_html = (
                    f'<div class="trace-frame-body">'
                    f'<span class="trace-tag">imageKey {esc(data.get("imageKey") or "-")}</span>'
                    f'<span class="trace-tag">mimeType {esc(data.get("mimeType") or "-")}</span>'
                    f'<span class="trace-tag">byteSize {esc(data.get("byteSize") if data.get("byteSize") is not None else "-")}</span>'
                    f'<span class="trace-tag">renderMode {esc(data.get("renderMode") or "-")}</span>'
                    f'<span class="trace-tag">imageChunkCount {esc(data.get("imageChunkCount") if data.get("imageChunkCount") is not None else "-")}</span>'
                    f'</div>'
                )
                extra_tags = (
                    f'<span class="trace-tag">imageKey {esc(data.get("imageKey") or "-")}</span>'
                    f'<span class="trace-tag">renderMode {esc(data.get("renderMode") or "-")}</span>'
                )
            else:
                body_html = (
                    f'<div class="trace-frame-body"><b>本次发出去的确切增量原文：</b>'
                    f'<pre class="trace-text exact-text">{esc(data.get("text") or "")}</pre></div>'
                )
                extra_tags = ""
            frames_html_parts.append(
                f'<div class="trace-frame"><div class="trace-frame-head">{time_html}'
                f'<span class="trace-tag">🟩 发给 T3 #{esc(frame.get("seq"))}</span>'
                f'<span class="trace-tag">{esc(frame.get("kind"))}</span>'
                f'{id_tag}{source_tag}{extra_tags}'
                f'<span class="trace-tag">增量 {esc(data.get("deltaLen"))} 字</span>'
                f'<span class="trace-tag">累计 {esc(data.get("cumulativeLen"))} 字</span>'
                f'<span class="trace-tag">延迟 {esc(frame.get("latency_ms"))}ms</span>'
                f'<span class="muted">{esc(frame.get("summary"))}</span></div>'
                f'{body_html}</div>'
            )
        elif frame_type == "turn_end":
            end_data = frame.get("data") or {}
            end_tags = ""
            if end_data.get("statusChunkCount") is not None:
                end_tags += (
                    f'<span class="trace-tag">状态块 {esc(end_data.get("statusChunkCount"))}</span>'
                )
            if end_data.get("presenterDropCount") is not None:
                end_tags += (
                    f'<span class="trace-tag">呈现器丢弃 {esc(end_data.get("presenterDropCount"))}</span>'
                )
            if end_data.get("toolCallCount") is not None:
                end_tags += (
                    f'<span class="trace-tag">工具调用 {esc(end_data.get("toolCallCount"))}</span>'
                )
            if end_data.get("dbImageCount") is not None:
                end_tags += (
                    f'<span class="trace-tag">图片 {esc(end_data.get("emittedImageCount"))}/{esc(end_data.get("dbImageCount"))}</span>'
                )
            if end_data.get("finalRemyStatusLines") is not None:
                end_tags += (
                    f'<span class="trace-tag">Remy 状态 {esc(_count_lines(end_data.get("finalRemyStatusLines")))} 行</span>'
                )
            if end_data.get("finalGoalStatus") not in (None, ""):
                end_tags += (
                    f'<span class="trace-tag">目标 {esc(end_data.get("finalGoalStatus"))}</span>'
                )
            if end_data.get("finalClientStatus"):
                end_tags += (
                    f'<span class="trace-tag">最终状态 {esc(len(str(end_data.get("finalClientStatus") or "")))} 字</span>'
                )
            if _as_bool(end_data.get("finalHasElicitationsBlock")):
                end_tags += '<span class="trace-tag">追问块</span>'
            if _as_bool(end_data.get("finalBrowserWaitingForUser")):
                end_tags += '<span class="trace-tag">等待浏览器用户</span>'
            if _as_bool(end_data.get("finalRemyTaskComplete")):
                end_tags += '<span class="trace-tag">Remy 完成</span>'
            frames_html_parts.append(
                f'<div class="trace-frame"><div class="trace-frame-head">{time_html}'
                f'<span class="trace-tag">🏁 回合结束</span>'
                f'{end_tags}'
                f'<span class="muted">{esc(frame.get("summary"))}</span></div></div>'
            )
    meta = (
        f"抓包文件 {esc(trace.get('file_name'))} · 开始 {esc(fmt_local_datetime(trace.get('started_at')))} · "
        f"回合 {esc(trace.get('turn_id'))} · "
        "因果链 [db] → [engine] → [presenter] → [acp]（+ [ax] 控制动作） · "
        f"客户端适配器 {esc(summary.get('client_adapter') or '-')} · "
        f"触发 {esc(summary.get('trace_trigger') or '-')} · "
        f"事件 {esc(trace.get('event_count', 0))} · 跳过损坏行 {esc(trace.get('skipped_lines', 0))}"
    )
    return (
        f'<h2>内容抓包对照（DB 读取 vs T3 收到）</h2><div class="meta">{meta}</div>'
        + overview
        + '<h2>自动异常检测</h2>'
        + anomaly_html
        + '<h2>最终结果并排对比</h2>'
        + compare_html
        + '<h2>逐帧时间轴</h2>'
        + "".join(frames_html_parts)
    )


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
        ("Remy 状态行", read.get("remy_lines")),
        ("等待输入", read.get("wait")),
        ("审批卡", read.get("card")),
        ("动作卡", read.get("action_cards", "0")),
        ("待审批卡片", "⚠️ 是" if read.get("pending_card") == "是" else "否"),
        ("未解码字段", "、".join(read.get("undecoded_fields", [])) or "无"),
    ]
    read_html = "".join(f"<li><b>{esc(k)}：</b>{esc(v)}</li>" for k, v in read_items)
    sent = turn.get("sent", {})
    buffer_label = "尾部暂留释放"
    sent_items = [
        ("agent_thought_chunk", f"{sent.get('agent_thought_chunks', 0)} 块 / {sent.get('agent_thought_chars', 0)} 字"),
        ("agent_message_chunk", f"{sent.get('agent_message_chunks', 0)} 块 / {sent.get('agent_message_chars', 0)} 字"),
        ("tool_call / tool_call_update", f"{sent.get('tool_calls', 0)} 个 / {sent.get('tool_call_chunks', 0)} 次"),
        ("生成图片", f"DB {sent.get('db_images', 0)} 张 / 已发 {sent.get('emitted_images', 0)} 张 / {sent.get('image_chunks', 0)} 块"),
        ("状态进度块 (f31)", f"{sent.get('status_chunks', 0)} 块 / {sent.get('status_chars', 0)} 字"),
        ("f31 状态抑制", f"{sent.get('suppressed_status_drops', 0)} 条"),
        ("同回合重复图片去重", f"{sent.get('duplicate_image_drops', 0)} 张"),
        ("呈现器丢弃（非预期）", f"{sent.get('presenter_drops', 0)} 次"),
        (buffer_label, f"{sent.get('holdback_flush_count', 0)} 次 / {sent.get('holdback_flush_chars', 0)} 字"),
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
            f"<td>{esc(fmt_local_datetime(rpc.get('started_at')))}</td></tr>"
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
        if entry.get("layer"):
            badge = f'<span class="badge">[{esc(entry.get("layer"))}]</span>' + badge
        if entry.get("obs_seq") is not None:
            badge += f'<span class="badge">obs#{esc(entry.get("obs_seq"))}</span>'
        timeline_html_parts.append(
            f'<details class="timeline-item"><summary><span class="t">'
            f'{esc(fmt_local_time(entry.get("iso")))} · {esc(fmt_elapsed(entry.get("elapsed_ms")))}</span>{badge}'
            f'<span>{esc(entry.get("summary"))}</span></summary>'
            f'<pre class="raw">{esc(chr(10).join(raw_lines))}</pre></details>'
        )
    timeline_html = "".join(timeline_html_parts)
    title_note = "标题已脱敏" if not turn.get("show_titles") else "标题已按请求显示"
    meta = (
        f"文件 {esc(turn.get('file_name'))} · 开始 {esc(fmt_local_datetime(turn.get('started_at')))} · "
        f"回合 {esc(turn.get('turn_id'))} · 会话 {esc(turn.get('session_id'))} · "
        "因果链 [db] → [engine] → [presenter] → [acp]（+ [ax] 控制动作） · "
        f"{'测试/合成流量' if turn.get('isTestTraffic') else '真实 T3 会话'} · {title_note}"
    )
    trace_html = (
        render_trace_report_html(turn.get("trace"))
        if turn.get("trace")
        else ""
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
<div class="card kpi"><div class="label">状态块 / 呈现器丢弃</div><div class="value">{esc(turn.get('status_chunks', 0))} / {esc(turn.get('presenter_drops', 0))}</div></div>
<div class="card kpi"><div class="label">工具调用 / 图片（DB→已发）</div><div class="value">{esc(turn.get('tool_calls', 0))} / {esc(turn.get('db_images', 0))} → {esc(turn.get('emitted_images', 0))}</div></div>
<div class="card kpi"><div class="label">f31 状态抑制</div><div class="value">{esc(turn.get('suppressed_status_drops', 0))}</div></div>
<div class="card kpi"><div class="label">同回合重复图片去重</div><div class="value">{esc(turn.get('duplicate_image_drops', 0))}</div></div>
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
{trace_html}
<h2>中文时间线</h2>{timeline_html}
</div></body></html>"""


INDEX_HTML = r"""<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>ACP 调试观测面板</title>
<style>
:root{--bg:#080d1b;--panel:#121a31;--panel2:#18213d;--line:#263252;--text:#e8eefc;--muted:#9fb0d0;--indigo:#6366f1;--cyan:#06b6d4;--purple:#a855f7;--green:#22c55e;--amber:#f59e0b;--red:#ef4444}
*{box-sizing:border-box}body{margin:0;background:radial-gradient(1200px 700px at 10% -10%,#1b2550 0,transparent 55%),linear-gradient(135deg,#080d1b,#0d1428);color:var(--text);font:14px/1.55 -apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Hiragino Sans GB",sans-serif;min-height:100vh}
button{font:inherit;color:inherit;cursor:pointer}.top{display:flex;flex-wrap:wrap;align-items:center;gap:14px;padding:14px 20px;border-bottom:1px solid var(--line);background:rgba(8,13,27,.86);backdrop-filter:blur(10px);position:sticky;top:0;z-index:10}
.brand{font-size:18px;font-weight:800;letter-spacing:.2px}.brand small{font-size:11px;color:var(--muted);font-weight:500;margin-left:8px}.grow{flex:1}.pill{display:inline-flex;align-items:center;gap:6px;border:1px solid var(--line);background:#10192f;border-radius:999px;padding:5px 10px;font-size:12px;color:var(--muted)}
.live-dot{width:8px;height:8px;border-radius:50%;background:#64748b}.live-dot.on{background:var(--green);box-shadow:0 0 0 4px rgba(34,197,94,.16)}.live-dot.off{background:var(--red)}
.btn{border:1px solid var(--line);background:#17223f;border-radius:9px;padding:7px 11px;color:#dce7ff}.btn:hover{background:#1e2c50}.btn.primary{background:linear-gradient(135deg,#4f46e5,#0891b2);border-color:#4f46e5}.btn.warn{background:#3a2a16;border-color:#6b4a1f;color:#ffd18a}.btn.small{padding:4px 9px;font-size:12px}.btn.big{padding:13px 22px;font-size:15px;font-weight:700;border-radius:12px}
.trace-bar{display:flex;flex-wrap:wrap;align-items:center;gap:10px;width:100%;padding-top:10px;margin-top:10px;border-top:1px solid var(--line);font-size:12px}.trace-pill{font-weight:700}.trace-pill.on{border-color:#1f6b45;background:#123324;color:#9df3c4}.trace-pill.off{border-color:var(--line);background:#10192f;color:var(--muted)}.trace-hint{color:var(--muted);font-size:12px}
.layout{display:grid;grid-template-columns:300px 1fr;min-height:calc(100vh - 57px)}.sidebar{border-right:1px solid var(--line);background:rgba(12,19,38,.7);padding:14px;overflow:auto;max-height:calc(100vh - 57px);position:sticky;top:57px}
.side-tabs{display:flex;gap:6px;background:#0d152a;border:1px solid var(--line);border-radius:11px;padding:4px;margin-bottom:10px}.side-tab{flex:1;border:0;background:transparent;border-radius:8px;padding:7px 6px;font-size:12.5px;font-weight:700;color:var(--muted)}.side-tab.active{background:#23315a;color:#fff;box-shadow:0 0 0 1px rgba(6,182,212,.35)}
.history-controls{display:none}.filter-row{display:flex;gap:7px;margin-bottom:8px}.filter-btn{flex:1;border:1px solid var(--line);background:#111a31;border-radius:8px;padding:6px;font-size:12px;color:var(--muted)}.filter-btn.active{background:#23315a;color:#fff;border-color:#4c63a8}
.clear-row{display:flex;justify-content:flex-end;margin-bottom:6px}
.turn-card{border:1px solid var(--line);background:linear-gradient(180deg,#121a31,#0f172c);border-radius:11px;padding:10px 11px;margin:8px 0;cursor:pointer}.turn-card:hover{border-color:#3c4f82}.turn-card.active{border-color:var(--cyan);box-shadow:0 0 0 1px rgba(6,182,212,.35)}
.turn-head{display:flex;align-items:baseline;gap:7px;flex-wrap:wrap}.turn-title{font-weight:800;font-size:13px}.turn-time{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px;color:var(--cyan)}
.turn-meta{display:flex;gap:6px;align-items:center;margin-top:3px;font-size:11px}.turn-prompt{font-size:12.5px;margin:5px 0;color:#cdd9f2;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;word-break:break-word}.turn-badges{display:flex;flex-wrap:wrap;gap:4px;margin-top:4px}
.tag{display:inline-block;font-size:10px;padding:1px 6px;border-radius:999px;background:#26345b;color:#c5d4f1}.tag.test{background:#3b2a16;color:#ffd18a}.tag.ok{background:#163a2a;color:#9df3c4}.tag.bad{background:#3d1d24;color:#ffb3bd}.tag.blue{background:#1a2f55;color:#a9c9ff}.tag.warn{background:#3a2c10;color:#ffd98f}.tag.trace{background:#1d2b4d;color:#a9c4ff}
.main{padding:18px 22px 48px;min-width:0}
.empty-state{max-width:640px;margin:70px auto;text-align:center;padding:36px 28px;border:1px solid var(--line);border-radius:18px;background:linear-gradient(180deg,rgba(18,26,49,.85),rgba(13,20,40,.85));box-shadow:0 18px 50px rgba(0,0,0,.25)}.empty-icon{font-size:42px;margin-bottom:6px}.empty-state h2{font-size:18px;margin:8px 0}.empty-desc{color:var(--muted);margin:6px 0 20px;font-size:14px}
.wait-on{display:inline-flex;align-items:center;gap:10px;background:#0f2d21;border:1px solid #1f6b45;color:#9df3c4;border-radius:12px;padding:13px 18px;font-weight:700;font-size:14px}.pulse-dot{width:10px;height:10px;border-radius:50%;background:var(--green);box-shadow:0 0 0 0 rgba(34,197,94,.55);animation:pulse 1.6s infinite}
@keyframes pulse{0%{box-shadow:0 0 0 0 rgba(34,197,94,.55)}70%{box-shadow:0 0 0 10px rgba(34,197,94,0)}100%{box-shadow:0 0 0 0 rgba(34,197,94,0)}}
.empty-hint{color:var(--muted);font-size:13px;margin-top:10px}.link-btn{border:0;background:transparent;color:#8fb7ff;text-decoration:underline;font-size:13px;margin-top:18px;padding:4px 8px}
.summary-bar{display:flex;flex-wrap:wrap;align-items:center;gap:10px 14px;margin:4px 0 10px}.turn-heading{font-size:15px;font-weight:800}.verdict{display:inline-flex;align-items:center;border-radius:999px;padding:5px 12px;font-weight:800;font-size:13px;border:1px solid var(--line)}.verdict.ok{background:#123324;border-color:#1f6b45;color:#9df3c4}.verdict.bad{background:#3d1d24;border-color:#7f2a35;color:#ffb3bd}.verdict.warn{background:#3a2c10;border-color:#7a5a1f;color:#ffd98f}.verdict.pending{background:#1a2f55;border-color:#2f4c85;color:#a9c9ff}
.mode-tabs{display:flex;flex-wrap:wrap;align-items:center;gap:8px;margin:10px 0 14px;border-bottom:1px solid var(--line);padding-bottom:10px}.mode-tab{border:1px solid var(--line);background:#111a31;border-radius:10px;padding:7px 12px;color:var(--muted);font-weight:650;font-size:12.5px}.mode-tab.active{background:#23315a;color:#fff;border-color:var(--cyan);box-shadow:0 0 0 1px rgba(6,182,212,.25)}.check-toggle{display:inline-flex;align-items:center;gap:6px;font-size:12.5px;color:var(--muted);cursor:pointer;margin-left:4px}.small{font-size:12px}
.split-pane{display:grid;grid-template-columns:1fr 1fr;gap:12px;margin-bottom:18px}.pane{border:1px solid var(--line);border-radius:14px;background:linear-gradient(180deg,var(--panel),var(--panel2));padding:13px 14px;min-width:0}.pane-db{border-top:3px solid var(--cyan)}.pane-t3{border-top:3px solid var(--green)}
.pane-head{display:flex;flex-wrap:wrap;align-items:center;gap:8px;margin-bottom:10px}.pane-title{font-weight:800;font-size:14px}.pane-pills{display:flex;flex-wrap:wrap;gap:6px;align-items:center}.status-pill{display:inline-flex;align-items:center;border-radius:999px;padding:3px 9px;font-size:11.5px;font-weight:700;border:1px solid var(--line);background:#10192f;color:var(--muted)}.status-pill.ok{background:#123324;border-color:#1f6b45;color:#9df3c4}.status-pill.pending{background:#1a2f55;border-color:#2f4c85;color:#a9c9ff}.status-pill.stop,.status-pill.warn{background:#3a2a16;border-color:#6b4a1f;color:#ffd18a}.status-pill.error{background:#3d1d24;border-color:#7f2a35;color:#ffb3bd}.status-pill.info{background:#1d2b4d;color:#a9c4ff}.raw-signal{font-size:10.5px;color:var(--muted);font-family:ui-monospace,SFMono-Regular,Menlo,monospace}.id-badge{display:inline-block;font-size:10px;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;color:#8fa6d6;background:#1a2747;border-radius:5px;padding:1px 5px}
.pane-sub{margin-top:12px}.sub-title{font-size:12.5px;font-weight:700;color:#cfe0ff;margin-bottom:6px}.thought-list{margin:0;padding-left:22px}.thought-list li{margin:3px 0;white-space:pre-wrap;word-break:break-word;font-size:13px}
.trace-text{margin:0;white-space:pre-wrap;word-break:break-word;color:#c9d6f0;font:12.5px/1.6 ui-monospace,SFMono-Regular,Menlo,monospace;background:#0a1122;border:1px solid var(--line);border-radius:9px;padding:10px 12px;min-height:40px;max-height:420px;overflow:auto}.trace-text.mini{font-size:12px;padding:7px 9px;min-height:0;max-height:220px}
.diff-add{background:rgba(34,197,94,.28);color:#c9f9da;border-radius:3px;padding:0 1px}.diff-miss,.diff-del{background:rgba(239,68,68,.28);color:#ffd0d5;border-radius:3px;padding:0 1px}.diff-eq{color:#c9d6f0}
.held-callout{margin-top:9px;background:#3a2c10;border:1px solid #7a5a1f;color:#ffd98f;border-radius:10px;padding:9px 11px;font-size:12.5px;white-space:pre-wrap;word-break:break-word}
.section-title{font-size:14.5px;margin:22px 0 8px;color:#dbe7ff}.filter-pills{display:flex;flex-wrap:wrap;gap:7px;align-items:center;margin:10px 0}.filter-pill{border:1px solid var(--line);background:#111a31;border-radius:999px;padding:5px 11px;font-size:12px;color:var(--muted)}.filter-pill.active{background:#23315a;color:#fff;border-color:var(--cyan)}
.steps-table{border:1px solid var(--line);border-radius:13px;overflow:hidden;background:rgba(10,17,34,.55)}.step-row{display:grid;grid-template-columns:96px minmax(0,1fr) minmax(0,1fr);border-top:1px solid var(--line)}.step-row.step-header{border-top:0;background:#101a33;font-size:12px;color:var(--muted);font-weight:700}.step-row.step-header>div{padding:8px 10px}
.step-time{padding:10px;border-right:1px solid var(--line);font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:11.5px;color:var(--cyan)}.step-time .muted{font-size:10.5px}.step-col{padding:10px 11px;min-width:0;border-right:1px solid var(--line);display:flex;flex-direction:column;gap:6px}.step-col.right{border-right:0}
.step-tag{display:inline-block;align-self:flex-start;font-size:11px;padding:2px 7px;border-radius:999px;background:#223052;color:#b9c9e8;font-weight:700}.step-tag.db{background:#14344a;color:#9fe3ff}.step-tag.end{background:#2a2350;color:#d6c6ff}.step-tag.standalone{background:#2b2a3f;color:#cfcbe8}.step-tag.warn{background:#3a2c10;color:#ffd98f}.step-tag.bad{background:#3d1d24;color:#ffb3bd}.step-tag.ok{background:#123324;color:#9df3c4}
.change-block{margin-top:2px}.change-label{font-size:11.5px;font-weight:700;color:#cfe0ff;margin-bottom:3px}.thought-line{white-space:pre-wrap;word-break:break-word;font:11.5px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace;padding:1px 0}.thought-added{color:#9df3c4}.thought-removed{color:#ffb3bd;text-decoration:line-through}.thought-changed{color:#ffd18a}.ctx{color:#7f90b3}
.snap{margin-top:4px}.snap summary{cursor:pointer;font-size:11.5px;color:#8fb7ff}.send-item{border:1px solid #1f4a3a;background:#0b1a16;border-radius:9px;padding:7px 9px}.send-head{display:flex;flex-wrap:wrap;gap:6px;align-items:center;margin-bottom:5px;font-size:11.5px}.send-badge{font-weight:800;color:#9df3c4}.exact-text{margin:0;white-space:pre-wrap;word-break:break-word;color:#d7ffe9;font:12px/1.55 ui-monospace,SFMono-Regular,Menlo,monospace}
.hold-tag{align-self:flex-start;background:#3a2c10;border:1px solid #7a5a1f;color:#ffd98f;border-radius:9px;padding:6px 9px;font-size:12px;white-space:pre-wrap;word-break:break-word}.no-send{align-self:flex-start;background:#2a2f3d;border:1px dashed #4b566f;color:#b9c3d8;border-radius:9px;padding:5px 9px;font-size:12px}
.anomaly-details{margin-top:16px;border:1px solid var(--line);border-radius:11px;background:rgba(18,26,49,.7);padding:9px 12px}.anomaly-details summary{cursor:pointer;font-weight:700;color:#ffd98f}.footer-meta{margin-top:14px;line-height:1.8;word-break:break-word}
.empty{color:var(--muted);padding:50px;text-align:center}.side-empty{padding:18px 6px;text-align:center;font-size:12.5px}.kpis{display:grid;grid-template-columns:repeat(auto-fit,minmax(145px,1fr));gap:10px}.card{background:linear-gradient(180deg,var(--panel),var(--panel2));border:1px solid var(--line);border-radius:13px;padding:13px 15px;box-shadow:0 10px 28px rgba(0,0,0,.16)}.kpi .label{color:var(--muted);font-size:12px}.kpi .value{font-size:20px;font-weight:800;margin-top:2px;word-break:break-word}
h2{font-size:15px;margin:20px 0 9px;color:#dbe7ff}h3{font-size:13px;margin:0 0 8px;color:#dbe7ff}.muted{color:var(--muted)}
.phases{display:flex;height:32px;border-radius:9px;overflow:hidden;border:1px solid var(--line);background:#0b1224}.phase{display:flex;align-items:center;justify-content:center;min-width:2px;font-size:11px;color:#07101d;font-weight:800;overflow:hidden;white-space:nowrap}.legend{display:flex;flex-wrap:wrap;gap:7px 14px;margin-top:9px;font-size:12px;color:var(--muted)}.dot{display:inline-block;width:8px;height:8px;border-radius:50%;margin-right:5px}
.cols{display:grid;grid-template-columns:repeat(3,1fr);gap:11px}.col ul{margin:0;padding-left:17px}.col li{margin:4px 0}.col.read{border-top:3px solid var(--cyan)}.col.sent{border-top:3px solid var(--green)}.col.drop{border-top:3px solid var(--amber)}
.diag{display:grid;grid-template-columns:repeat(auto-fit,minmax(260px,1fr));gap:9px;margin-top:8px}.diag-item{border-left:4px solid var(--muted);padding:9px 11px;border-radius:9px;background:var(--panel);border-top:1px solid var(--line);border-right:1px solid var(--line);border-bottom:1px solid var(--line)}.diag-item.warn{border-left-color:var(--amber)}.diag-item.error{border-left-color:var(--red)}.diag-item.ok{border-left-color:var(--green)}.diag-item.info{border-left-color:var(--cyan);background:rgba(6,182,212,.06)}.diag-title{font-weight:700}.diag-detail{color:var(--muted);font-size:12.5px}
.toolbar{display:flex;gap:8px;align-items:center;margin:9px 0}.timeline details{margin:5px 0;border:1px solid var(--line);border-radius:9px;background:rgba(18,26,49,.75)}.timeline summary{cursor:pointer;padding:8px 11px;display:flex;gap:9px;align-items:baseline}.timeline .t{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;color:var(--cyan);font-size:12px;flex:0 0 auto}.badge{font-size:10px;padding:1px 6px;border-radius:999px;background:#223052;color:#b9c9e8;flex:0 0 auto}
pre.raw{margin:0;padding:9px 11px;border-top:1px solid var(--line);overflow:auto;white-space:pre-wrap;word-break:break-word;color:#b8c7e4;font:12px/1.55 ui-monospace,SFMono-Regular,Menlo,monospace;background:#0a1122;border-radius:0 0 9px 9px}.timeline:not(.show-raw) details:not([open]) pre.raw{display:none}
.rpc{width:100%;border-collapse:collapse}.rpc td,.rpc th{text-align:left;padding:6px 8px;border-bottom:1px solid var(--line)}.rpc th{color:var(--muted);font-weight:600}
.trace-empty{padding:24px;text-align:center}.trace-empty h3{font-size:16px;margin-bottom:10px}.inline-enable{margin:10px 0}
@media(max-width:980px){.layout{grid-template-columns:1fr}.sidebar{position:static;max-height:none;border-right:0;border-bottom:1px solid var(--line)}.cols{grid-template-columns:1fr}.split-pane{grid-template-columns:1fr}.step-row{grid-template-columns:1fr}.step-time{border-right:0;border-bottom:1px solid var(--line)}.step-col{border-right:0;border-bottom:1px solid var(--line)}}
</style></head>
<body>
<header class="top">
  <div class="brand">ACP 调试观测面板<small>只读 · 本地 127.0.0.1</small></div>
  <div class="grow"></div>
  <span class="pill"><span id="liveDot" class="live-dot"></span><span id="liveText">连接中…</span></span>
  <button id="titleBtn" class="btn warn" type="button">显示标题</button>
  <button id="refreshBtn" class="btn" type="button">刷新</button>
  <button id="exportBtn" class="btn primary" type="button">导出 HTML 报告</button>
  <div class="trace-bar">
    <span id="tracePill" class="pill trace-pill off">内容抓包：未开启（零明文模式）</span>
    <button id="traceToggleBtn" class="btn" type="button">开启内容抓包</button>
    <button id="traceClearBtn" class="btn" type="button">清空抓包记录</button>
    <span class="trace-hint">无需重启 T3 Code；开启后直接在 T3 Code 发消息即可实时看到每次 DB 读取与 ACP 增量</span>
  </div>
</header>
<div class="layout">
  <aside class="sidebar">
    <div class="side-tabs">
      <button id="tabNew" class="side-tab active" type="button">本次新增 (0)</button>
      <button id="tabHistory" class="side-tab" type="button">历史记录 (0)</button>
    </div>
    <div id="historyControls" class="history-controls">
      <div class="filter-row">
        <button id="filterTrace" class="filter-btn active" type="button">仅看有抓包</button>
        <button id="filterAll" class="filter-btn" type="button">全部</button>
      </div>
    </div>
    <div id="clearNewRow" class="clear-row"><button id="clearNewBtn" class="btn small" type="button">清空本次视图</button></div>
    <div id="turnList" class="muted">加载中…</div>
  </aside>
  <main id="main" class="main"></main>
</div>
<script>
const esc = (v) => String(v ?? '').replace(/[&<>"']/g, (c) => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const pageOpenedAt = Date.now();
const state = {
  pageOpenedAt: pageOpenedAt,
  turns: [], baselineIds: null, baselineReady: false, lastNewTopId: null,
  sideTab: 'new', historyFilter: 'trace',
  selected: null, detail: null, trace: null,
  showTitles: false, rawOpen: false, streamOk: false, view: 'compare',
  stepFilter: 'all', showHidden: false,
  traceStatus: { enabled: false, env_enabled: false, file_enabled: false, trace_count: 0 }
};
const $ = (id) => document.getElementById(id);
const dtfTime = new Intl.DateTimeFormat('zh-CN', { hourCycle: 'h23', hour: '2-digit', minute: '2-digit', second: '2-digit' });
const dtfDateTime = new Intl.DateTimeFormat('zh-CN', { hourCycle: 'h23', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', second: '2-digit' });
function localDate(iso) { if (!iso) return null; const d = new Date(iso); return isNaN(d.getTime()) ? null : d; }
function fmtLocalTime(iso) { const d = localDate(iso); if (!d) return '-'; try { return dtfTime.format(d); } catch (_) { return '-'; } }
function fmtLocalDateTime(iso) { const d = localDate(iso); if (!d) return '-'; try { return dtfDateTime.format(d); } catch (_) { return '-'; } }
function fmtLocalTimeMs(iso) { const d = localDate(iso); if (!d) return '-'; const t = fmtLocalTime(iso); return t === '-' ? '-' : t + '.' + Math.floor(d.getMilliseconds() / 100); }
const fmtMs = (ms) => { const n = Math.max(0, Math.round(Number(ms) || 0)); return n < 1000 ? n + 'ms' : (n / 1000).toFixed(1) + ' 秒'; };
const fmtElapsed = (ms) => '+' + (Math.max(0, Math.round(Number(ms) || 0)) / 1000).toFixed(1) + 's';
const visText = (text) => {
  const s = String(text ?? '');
  if (!state.showHidden) return s;
  return s.replace(/ /g, '·').replace(/\t/g, '→\t').replace(/\n/g, '↵\n');
};
function findTurn(id) { return state.turns.find(t => t.id === id) || null; }
function newTurns() { if (!state.baselineReady) return []; return state.turns.filter(t => !state.baselineIds.has(t.id)); }
function oldTurns() { if (!state.baselineReady) return []; return state.turns.filter(t => state.baselineIds.has(t.id)); }
function historyTurns() {
  let list = oldTurns();
  if (state.historyFilter === 'trace') list = list.filter(t => t.has_trace);
  return list;
}
function activeList() { return state.sideTab === 'new' ? newTurns() : historyTurns(); }
function renderTraceControls() {
  const s = state.traceStatus || {};
  const pill = $('tracePill');
  if (s.enabled) {
    pill.className = 'pill trace-pill on';
    pill.textContent = s.env_enabled && !s.file_enabled ? '内容抓包：已开启（环境变量）' : '内容抓包：已开启';
  } else {
    pill.className = 'pill trace-pill off';
    pill.textContent = '内容抓包：未开启（零明文模式）';
  }
  $('traceToggleBtn').textContent = s.enabled ? '关闭内容抓包' : '开启内容抓包';
  $('traceClearBtn').textContent = '清空抓包记录' + (s.trace_count ? '（' + s.trace_count + '）' : '');
}
function sessionShort(t) {
  const raw = t.session_id || t.chat_uuid || '';
  if (!raw) return '';
  const cleaned = String(raw).replace(/[^A-Za-z0-9]/g, '');
  return cleaned.length > 4 ? cleaned.slice(-4) : cleaned;
}
function renderTurnCard(t) {
  const no = t.round_no ? ('第 ' + t.round_no + ' 轮问答') : '问答';
  const time = fmtLocalTime(t.started_at);
  const sess = sessionShort(t);
  const sessionBadge = sess ? '<span class="tag">会话 #' + esc(sess) + '</span>' : '';
  const prompt = t.prompt_preview ? ('“' + esc(t.prompt_preview) + '”') : '未开启内容抓包（仅时间与字数日志）';
  let badges;
  if (t.has_trace) {
    const dbLen = (t.db_answer_len === null || t.db_answer_len === undefined) ? 0 : t.db_answer_len;
    const t3Len = (t.client_answer_len === null || t.client_answer_len === undefined) ? 0 : t.client_answer_len;
    let verdict;
    if (t.post_answer_thought === true) verdict = '<span class="tag bad">❌ 思考拆段</span>';
    else if (t.thoughts_glued === true) verdict = '<span class="tag bad">❌ 思考黏连</span>';
    else if (t.answer_exact_match === true && t.thought_order_drift === true) verdict = '<span class="tag warn">⚠️ 顺序漂移</span>';
    else if (t.answer_exact_match === true) verdict = '<span class="tag ok">✅ 一致</span>';
    else if (t.answer_exact_match === false) verdict = '<span class="tag bad">❌ 不一致</span>';
    else if (t.trace_in_progress) verdict = '<span class="tag blue">⏳ 生成中</span>';
    else verdict = '<span class="tag">⏳ 待结束</span>';
    badges = '<span class="tag trace">DB ' + esc(dbLen) + '字 → T3 ' + esc(t3Len) + '字</span>' + verdict;
  } else {
    badges = '<span class="tag">仅元数据日志</span>';
  }
  const testTag = t.isTestTraffic ? '<span class="tag test">测试</span>' : '';
  const layerTag = t.has_layers ? '<span class="tag blue">分层日志</span>' : '';
  const statusTag = t.status_chunks ? '<span class="tag blue">状态 ' + esc(t.status_chunks) + '</span>' : '';
  const toolTag = t.tool_calls ? '<span class="tag blue">工具 ' + esc(t.tool_calls) + '</span>' : '';
  const imageTag = t.emitted_images || t.db_images ? '<span class="tag blue">图片 ' + esc(t.emitted_images || 0) + '/' + esc(t.db_images || 0) + '</span>' : '';
  const suppressedTag = t.suppressed_status_drops ? '<span class="tag">f31 抑制 ' + esc(t.suppressed_status_drops) + '</span>' : '';
  const duplicateImageTag = t.duplicate_image_drops ? '<span class="tag">图片去重 ' + esc(t.duplicate_image_drops) + '</span>' : '';
  const dropTag = t.presenter_drops ? '<span class="tag warn">丢弃 ' + esc(t.presenter_drops) + '</span>' : '';
  return '<div class="turn-card ' + (t.id === state.selected ? 'active' : '') + '" data-id="' + esc(t.id) + '">'
    + '<div class="turn-head"><span class="turn-title">' + esc(no) + '</span><span class="turn-time">' + esc(time) + '</span>' + testTag + layerTag + '</div>'
    + '<div class="turn-meta">' + sessionBadge + (t.duration_cn ? '<span class="muted">耗时 ' + esc(t.duration_cn) + '</span>' : '') + '</div>'
    + '<div class="turn-prompt">' + prompt + '</div>'
    + '<div class="turn-badges">' + badges + statusTag + toolTag + imageTag + suppressedTag + duplicateImageTag + dropTag + '</div>'
    + '</div>';
}
function renderSidebar() {
  const newList = newTurns();
  const histList = historyTurns();
  $('tabNew').textContent = '本次新增 (' + newList.length + ')';
  $('tabHistory').textContent = '历史记录 (' + oldTurns().length + ')';
  $('tabNew').classList.toggle('active', state.sideTab === 'new');
  $('tabHistory').classList.toggle('active', state.sideTab === 'history');
  $('historyControls').style.display = state.sideTab === 'history' ? 'block' : 'none';
  $('clearNewRow').style.display = state.sideTab === 'new' ? 'flex' : 'none';
  $('filterTrace').classList.toggle('active', state.historyFilter === 'trace');
  $('filterAll').classList.toggle('active', state.historyFilter === 'all');
  const list = activeList();
  if (!list.length) {
    $('turnList').innerHTML = '<div class="side-empty muted">' + (state.sideTab === 'new' ? '暂无新增回合' : '没有符合条件的记录') + '</div>';
    return;
  }
  $('turnList').innerHTML = list.map(renderTurnCard).join('');
}
function renderKpis(d) {
  return '<div class="kpis">'
    + '<div class="card kpi"><div class="label">总耗时</div><div class="value">' + esc(d.duration_cn) + '</div></div>'
    + '<div class="card kpi"><div class="label">发送提示词</div><div class="value">' + esc(fmtMs(d.send_ms)) + '</div></div>'
    + '<div class="card kpi"><div class="label">最长静默</div><div class="value">' + esc(fmtMs(d.maxSilentGapMs)) + (d.maxSilentGapActIncreased ? ' ↑' : '') + '</div></div>'
    + '<div class="card kpi"><div class="label">正文 / 思考</div><div class="value">' + esc(d.answer_chars) + ' / ' + esc(d.thought_chars) + ' 字</div></div>'
    + '<div class="card kpi"><div class="label">状态块 / 呈现器丢弃</div><div class="value">' + esc(d.status_chunks || 0) + ' / ' + esc(d.presenter_drops || 0) + '</div></div>'
    + '<div class="card kpi"><div class="label">工具调用 / 图片（DB→已发）</div><div class="value">' + esc(d.tool_calls || 0) + ' / ' + esc(d.db_images || 0) + ' → ' + esc(d.emitted_images || 0) + '</div></div>'
    + '<div class="card kpi"><div class="label">f31 状态抑制</div><div class="value">' + esc(d.suppressed_status_drops || 0) + '</div></div>'
    + '<div class="card kpi"><div class="label">同回合重复图片去重</div><div class="value">' + esc(d.duplicate_image_drops || 0) + '</div></div>'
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
  const transitions = (d.phase_changes || []).map(c =>
    '<span class="badge">' + esc(c.from || '-') + ' → ' + esc(c.to || '-')
      + (c.reason ? '（' + esc(c.reason) + '）' : '')
      + (c.elapsed_ms !== undefined && c.elapsed_ms !== null ? ' @+' + esc(c.elapsed_ms) + 'ms' : '') + '</span>'
  ).join(' ');
  const transitionHtml = transitions ? '<div class="legend"><b>阶段切换：</b>' + transitions + '</div>' : '';
  return '<div class="card"><div class="phases">' + bars + '</div><div class="legend">' + legend + '</div>' + transitionHtml + '</div>';
}
function renderColumns(d) {
  const r = d.read || {}, s = d.sent || {};
  const readRows = [
    ['读取来源', r.mode], ['pk', r.pk], ['opt 范围', r.opt_range], ['rows', r.rows],
    ['act 进度', r.act_progression], ['完整度', r.comp], ['目标', r.goal], ['投递', r.deliv],
    ['Remy 状态行', r.remy_lines], ['等待输入', r.wait], ['审批卡', r.card],
    ['未解码字段', (r.undecoded_fields || []).join('、') || '无']
  ];
  const sentRows = [
    ['agent_thought_chunk', s.agent_thought_chunks + ' 块 / ' + s.agent_thought_chars + ' 字'],
    ['agent_message_chunk', s.agent_message_chunks + ' 块 / ' + s.agent_message_chars + ' 字'],
    ['tool_call / tool_call_update', (s.tool_calls || 0) + ' 个 / ' + (s.tool_call_chunks || 0) + ' 次'],
    ['生成图片', 'DB ' + (s.db_images || 0) + ' 张 / 已发 ' + (s.emitted_images || 0) + ' 张 / ' + (s.image_chunks || 0) + ' 块'],
    ['状态进度块 (f31)', (s.status_chunks || 0) + ' 块 / ' + (s.status_chars || 0) + ' 字'],
    ['f31 状态抑制', (s.suppressed_status_drops || 0) + ' 条'],
    ['同回合重复图片去重', (s.duplicate_image_drops || 0) + ' 张'],
    ['呈现器丢弃（非预期）', (s.presenter_drops || 0) + ' 次'],
    ['尾部暂留释放', (s.holdback_flush_count || 0) + ' 次 / ' + (s.holdback_flush_chars || 0) + ' 字'],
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
function renderLayerChain() {
  return '<div class="card" style="margin-bottom:12px"><b>4 层因果链：</b>'
    + '[db] → [engine] → [presenter] → [acp]'
    + '<span class="muted">（+ [ax] 控制动作）· 通过 obsSeq 关联 DB 读取、阶段切换、呈现器发送/丢弃决策与 ACP 增量</span></div>';
}
function renderRpc(d) {
  if (!d.t3_rpcs || !d.t3_rpcs.length) return '';
  const rows = d.t3_rpcs.map(r => '<tr><td>' + esc(r.method) + '（' + esc(r.method_cn) + '）</td><td>' + esc(r.status_cn) + '</td><td>' + esc(r.duration_cn) + '</td><td>' + esc(fmtLocalDateTime(r.started_at)) + '</td></tr>').join('');
  return '<h2>T3 侧 ACP RPC 生命周期</h2><div class="card"><table class="rpc"><tr><th>方法</th><th>状态</th><th>耗时</th><th>开始时间</th></tr>' + rows + '</table></div>';
}
function renderTimeline(d) {
  const items = (d.timeline || []).map(e => {
    const raw = (e.raw_lines || [e.raw || '']).join('\n');
    const badge = e.type === 'heartbeat' ? '<span class="badge">' + esc(e.count) + ' 次心跳</span>' : '<span class="badge">' + esc(e.kind || 'event') + '</span>';
    const layer = e.layer ? '<span class="badge">[' + esc(e.layer) + ']</span>' : '';
    const obsBadge = (e.obs_seq !== null && e.obs_seq !== undefined) ? '<span class="badge">obs#' + esc(e.obs_seq) + '</span>' : '';
    const dropStyle = e.kind === 'presenter_drop' && e.expected_drop !== true ? ' style="border-color:#7f2a35;background:rgba(61,29,36,.45)"' : '';
    const wall = e.iso ? ('<span class="t">' + esc(fmtLocalTime(e.iso)) + '</span>') : '';
    return '<details class="timeline-item" ' + (state.rawOpen ? 'open' : '') + dropStyle + '><summary>' + wall + '<span class="t">' + esc(fmtElapsed(e.elapsed_ms)) + '</span>' + layer + obsBadge + badge + '<span>' + esc(e.summary) + '</span></summary><pre class="raw">' + esc(raw) + '</pre></details>';
  }).join('');
  return '<div class="toolbar"><button id="rawToggle" class="btn" type="button">' + (state.rawOpen ? '收起原始日志' : '展开原始日志') + '</button><span class="muted">共 ' + (d.timeline || []).length + ' 个折叠项</span></div><div class="timeline ' + (state.rawOpen ? 'show-raw' : '') + '">' + items + '</div>';
}
function renderTraceAnomalies(t) {
  const list = t.anomalies || [];
  if (!list.length) {
    return '<div class="diag"><div class="diag-item ok"><div class="diag-title">未发现同步异常</div><div class="diag-detail">正文、思考与扣留释放均未检测到异常。</div></div></div>';
  }
  return '<div class="diag">' + list.map(a => {
    const sev = ['warn','info','ok','error'].includes(a.severity) ? a.severity : 'info';
    return '<div class="diag-item ' + sev + '"><div class="diag-title">' + esc(a.title) + '</div><div class="diag-detail">' + esc(a.detail) + '</div></div>';
  }).join('') + '</div>';
}
function renderClientDiff(ops) {
  const html = (ops || []).map(op => {
    const tag = op.op;
    if (tag === 'equal') {
      const txt = visText(op.right_text || '');
      return txt ? '<span class="diff-eq">' + esc(txt) + '</span>' : '';
    }
    if (tag === 'insert') {
      const txt = visText(op.right_text || '');
      return txt ? '<span class="diff-add">' + esc(txt) + '</span>' : '';
    }
    if (tag === 'delete') {
      const txt = visText(op.left_text || '');
      return txt ? '<span class="diff-miss">［缺少］' + esc(txt) + '</span>' : '';
    }
    if (tag === 'replace') {
      let out = '';
      if (op.left_text) out += '<span class="diff-miss">［缺少］' + esc(visText(op.left_text)) + '</span>';
      if (op.right_text) out += '<span class="diff-add">' + esc(visText(op.right_text)) + '</span>';
      return out;
    }
    return '';
  }).join('');
  return html || '<span class="muted">（空）</span>';
}
function signalChangeText(change) {
  if (!change) return '';
  const from = change.from || '';
  const to = change.to || '';
  if (from === to) return '';
  if (!from && (to === 'streaming' || !to)) return '';
  const label = (v) => v === 'complete' ? '✅ 已完成' : (v === 'streaming' ? '生成中' : (v === 'partial' ? '部分完成' : (v || '无')));
  return '状态 ' + label(from) + ' → ' + label(to);
}
function dbStatusPill(c) {
  let text;
  if (c.final_was_stopped === true) text = '⏹ 已停止';
  else if (!c.final) text = '⏳ 生成中';
  else if (c.stop_reason === 'cancelled' || c.stop_reason === 'failure') text = '⏹ 已停止';
  else text = '✅ 已完成';
  const cls = text.indexOf('✅') >= 0 ? 'ok' : (text.indexOf('⏹') >= 0 ? 'stop' : 'pending');
  const raw = c.final_completion_signal || '-';
  const f21 = Number(c.thought_field21_count || 0);
  const f21Pill = f21 > 0 ? '<span class="status-pill info" title="thoughtField21Count">f21=' + esc(f21) + '</span>' : '';
  return '<span class="status-pill ' + cls + '" title="completionSignal=' + esc(raw) + '">状态：' + text + '</span>'
    + f21Pill
    + '<span class="raw-signal">completionSignal=' + esc(raw) + '</span>';
}
function renderSectionA(t) {
  const c = t.comparison || {};
  const dbThoughtItems = c.final_db_thoughts || [];
  const thoughtsHtml = dbThoughtItems.length
    ? '<ol class="thought-list">' + dbThoughtItems.map(x => '<li>' + esc(visText(x)) + '</li>').join('') + '</ol>'
    : '<div class="muted">（DB 未读到思考摘要）</div>';
  const dbAnswer = String(c.db_answer || '');
  const dbAnswerHtml = dbAnswer ? esc(visText(dbAnswer)) : '<span class="muted">（空）</span>';
  const glued = c.thoughts_glued === true;
  const orderDrift = c.thought_order_drift === true && c.thoughts_complete !== false && !glued;
  const postAnswer = c.post_answer_thought === true || (t.anomalies || []).some(a => a.code === 'post_answer_thought');
  const thoughtsExact = (c.thoughts_exact_match !== false || orderDrift) && !glued;
  const rightThoughts = thoughtsExact
    ? (esc(visText(c.client_thoughts_text || '')) || '<span class="muted">（空）</span>')
    : renderClientDiff(c.thoughts_diff_ops || []);
  const rightAnswer = renderClientDiff(c.answer_diff_ops || []);
  const held = c.unreleased_held_tail || '';
  const heldHtml = held ? '<div class="held-callout">🟡 当前被暂存扣留未发的尾部：『' + esc(visText(held)) + '』（' + esc(held.length) + ' 字）</div>' : '';
  const gluedHtml = glued ? '<div class="held-callout" style="background:#3d1d24;border-color:#7f2a35;color:#ffb3bd">❌ 思考条目黏连无换行（缺少分隔符）</div>' : '';
  const driftHtml = orderDrift ? '<div class="held-callout">⚠️ 思考顺序漂移（DB 后来在前排插入了新思考，ACP 按先到先发追加，内容完整且已换行）</div>' : '';
  const thoughtFlagPill = postAnswer
    ? '<span class="status-pill error">❌ 思考拆段</span>'
    : (glued
      ? '<span class="status-pill error">❌ 思考黏连无换行</span>'
      : (orderDrift ? '<span class="status-pill warn">⚠️ 思考顺序漂移</span>' : ''));
  const dropCount = Number(c.presenter_drop_count || 0);
  const statusCount = Number(c.status_chunk_count || 0);
  const toolCount = Number(c.tool_call_count || 0);
  const dbImageCount = Number(c.db_image_count || 0);
  const emittedImageCount = Number(c.emitted_image_count || 0);
  const suppressedDropCount = Number(c.suppressed_status_drop_count || 0);
  const duplicateImageDropCount = Number(c.duplicate_image_drop_count || 0);
  const dropPill = dropCount > 0 ? '<span class="status-pill warn">呈现器丢弃 ' + esc(dropCount) + ' 次</span>' : '';
  const statusPill = statusCount > 0 ? '<span class="status-pill info">状态块 ' + esc(statusCount) + ' 个</span>' : '';
  const toolPill = toolCount > 0 ? '<span class="status-pill info">工具调用 ' + esc(toolCount) + ' 个</span>' : '';
  const imagePill = (dbImageCount > 0 || emittedImageCount > 0) ? '<span class="status-pill info">图片 ' + esc(emittedImageCount) + '/' + esc(dbImageCount) + ' 张</span>' : '';
  const suppressedPill = suppressedDropCount > 0 ? '<span class="status-pill info">f31 抑制 ' + esc(suppressedDropCount) + ' 条</span>' : '';
  const duplicateImagePill = duplicateImageDropCount > 0 ? '<span class="status-pill info">图片去重 ' + esc(duplicateImageDropCount) + ' 张</span>' : '';
  const adapter = t.summary && t.summary.client_adapter ? '<span class="status-pill">适配器 ' + esc(t.summary.client_adapter) + '</span>' : '';
  return '<div class="split-pane">'
    + '<section class="pane pane-db"><div class="pane-head"><div class="pane-title">📥 从 Gemini 数据库 (DB) 抓取的数据</div><div class="pane-pills">' + dbStatusPill(c) + adapter + '</div></div>'
    + '<div class="pane-sub"><div class="sub-title">思考摘要（DB 读到 ' + esc(dbThoughtItems.length) + ' 条）</div>' + thoughtsHtml + '</div>'
    + '<div class="pane-sub"><div class="sub-title">回复正文（DB 读到 ' + esc(dbAnswer.length) + ' 字）</div><pre class="trace-text">' + dbAnswerHtml + '</pre></div>'
    + '</section>'
    + '<section class="pane pane-t3"><div class="pane-head"><div class="pane-title">📤 T3 Code 实际收到的数据</div><div class="pane-pills">' + thoughtFlagPill + '<span class="status-pill info">共发出 ' + esc(c.thought_chunk_count || 0) + ' 个思考增量 / ' + esc(c.answer_chunk_count || 0) + ' 个正文增量</span>' + statusPill + toolPill + imagePill + suppressedPill + duplicateImagePill + dropPill + '</div></div>'
    + '<div class="pane-sub"><div class="sub-title">T3 收到的思考内容（拼接结果）</div>' + gluedHtml + driftHtml + '<pre class="trace-text">' + rightThoughts + '</pre></div>'
    + '<div class="pane-sub"><div class="sub-title">T3 收到的回复正文（拼接结果）</div><pre class="trace-text">' + rightAnswer + '</pre>' + heldHtml + '</div>'
    + '</section>'
    + '</div>';
}
function stepMatchesFilter(step, filter) {
  if (filter === 'all') return true;
  if (filter === 'answer') return (step.streams || []).indexOf('answer') >= 0;
  if (filter === 'thought') return (step.streams || []).indexOf('thought') >= 0;
  if (filter === 'tool') return (step.streams || []).indexOf('toolCall') >= 0;
  if (filter === 'image') return (step.streams || []).indexOf('image') >= 0;
  if (filter === 'anomaly') return !!step.is_anomaly || !!step.has_holdback || !!step.has_diff
    || !!step.has_drop || step.kind === 'engine_event'
    || (step.presenter_decisions || []).some(x => x.action === 'drop' && x.expected_drop !== true)
    || (step.decisions || []).some(x => ['holdback','candidate_hold','glitch_ignored','reflow'].indexOf(x.kind) >= 0)
    || (step.sends || []).some(x => (x.data && x.data.reflowed) || x.is_diff);
  return true;
}
function renderStepRow(step) {
  const time = '<div class="step-time"><div class="wall">' + esc(fmtLocalTimeMs(step.ts)) + '</div><div class="muted">+' + esc((Number(step.elapsed_ms || 0) / 1000).toFixed(1)) + 's</div></div>';
  const leftParts = [];
  const obs = step.observation;
  if (step.kind === 'turn_end') {
    const frame = step.turn_end || {};
    leftParts.push('<span class="step-tag end">🏁 回合结束</span>');
    leftParts.push('<div class="muted">' + esc(frame.summary || '') + '</div>');
  } else if (step.kind === 'engine_event') {
    const ev = step.engine_event || {};
    leftParts.push('<span class="step-tag">⚙️ 引擎事件 ' + esc(ev.event_label || ev.event || '') + '</span>');
    leftParts.push('<div class="muted">' + esc(ev.summary || '') + '</div>');
  } else if (obs) {
    leftParts.push('<span class="step-tag db">📥 DB 读取 #' + esc(step.seq === null || step.seq === undefined ? '-' : step.seq) + '</span>');
    const obsF21 = Number((obs.data || {}).thoughtField21Count || 0);
    if (obsF21 > 0) leftParts.push('<span class="step-tag">f21=' + esc(obsF21) + '</span>');
    const sig = signalChangeText(step.signal_change);
    if (sig) leftParts.push('<span class="step-tag">' + esc(sig) + '</span>');
    if (step.activity_change && step.activity_change.from !== null && step.activity_change.from !== undefined) {
      leftParts.push('<span class="step-tag">活动块 ' + esc(step.activity_change.from) + '→' + esc(step.activity_change.to) + '</span>');
    }
    if (step.stop_change && step.stop_change.from !== null && step.stop_change.from !== undefined) {
      leftParts.push('<span class="step-tag">stopVisible ' + esc(step.stop_change.from ? 1 : 0) + '→' + esc(step.stop_change.to ? 1 : 0) + '</span>');
    }
    const td = obs.thoughts_diff || {};
    const added = td.added || [];
    const changed = td.changed || [];
    const removed = td.removed || [];
    if (added.length || changed.length || removed.length) {
      let lines = '';
      added.forEach(x => { lines += '<div class="thought-line thought-added">+ [' + esc(x.index) + '] ' + esc(visText(x.text)) + '</div>'; });
      changed.forEach(x => { lines += '<div class="thought-line thought-changed">~ [' + esc(x.index) + '] ' + esc(visText(x.before)) + ' → ' + esc(visText(x.after)) + '</div>'; });
      removed.forEach(x => { lines += '<div class="thought-line thought-removed">- [' + esc(x.index) + '] ' + esc(visText(x.text)) + '</div>'; });
      const label = changed.length ? '思考改写 ⚠️' : (added.length ? '思考新增' : '思考删除');
      leftParts.push('<div class="change-block"><div class="change-label">' + label + '</div>' + lines + '</div>');
    }
    const thoughtsNow = (obs.data || {}).thoughts || [];
    if (thoughtsNow.length) {
      leftParts.push('<details class="snap"><summary>展开本帧思考全文（' + esc(thoughtsNow.length) + ' 条）</summary><pre class="trace-text mini">' + esc(visText(thoughtsNow.join('\n'))) + '</pre></details>');
    }
    const ad = obs.answer_diff || {};
    const kind = ad.kind || 'unchanged';
    const data = obs.data || {};
    const answerText = String(data.answer || '');
    if (kind !== 'unchanged' && (ad.added || ad.removed)) {
      let html = '';
      if (kind === 'append') {
        const prefixLen = Number(ad.prefix_len || 0);
        const ctxStart = Math.max(0, prefixLen - 24);
        const ctx = answerText.slice(ctxStart, prefixLen);
        html = (ctx ? '<span class="ctx">…' + esc(visText(ctx)) + '</span>' : '') + '<span class="diff-add">' + esc(visText(ad.added)) + '</span>';
        leftParts.push('<div class="change-block"><div class="change-label">正文新增：</div><pre class="trace-text mini">' + html + '</pre></div>');
      } else if (kind === 'shrink') {
        html = '<span class="diff-del">' + esc(visText(ad.removed)) + '</span>';
        leftParts.push('<div class="change-block"><div class="change-label">正文缩短/删除：</div><pre class="trace-text mini">' + html + '</pre></div>');
      } else if (kind === 'cleared') {
        html = '<span class="diff-del">' + esc(visText(ad.removed)) + '</span>';
        leftParts.push('<div class="change-block"><div class="change-label">正文被清空：</div><pre class="trace-text mini">' + html + '</pre></div>');
      } else {
        html = (ad.removed ? '<span class="diff-del">' + esc(visText(ad.removed)) + '</span>' : '') + (ad.added ? '<span class="diff-add">' + esc(visText(ad.added)) + '</span>' : '');
        leftParts.push('<div class="change-block"><div class="change-label">正文改写 ⚠️：</div><pre class="trace-text mini">' + html + '</pre></div>');
      }
    }
    if (!leftParts.some(x => x.indexOf('change-block') >= 0) && !sig && !(step.activity_change && step.activity_change.from !== null && step.activity_change.from !== undefined)) {
      leftParts.push('<div class="muted">（无正文/思考变化）</div>');
    }
    if (answerText) {
      leftParts.push('<details class="snap"><summary>展开本帧 DB 全文（' + esc(answerText.length) + ' 字）</summary><pre class="trace-text mini">' + esc(visText(answerText)) + '</pre></details>');
    }
  } else {
    leftParts.push('<span class="step-tag standalone">DB 无新变化（定时/结束刷新）</span>');
    leftParts.push('<div class="muted">这一行没有新的 DB 读取</div>');
  }
  const rightParts = [];
  (step.decisions || []).forEach(dec => {
    const kind = dec.kind || '';
    const held = dec.held_tail || '';
    if (kind === 'holdback' || kind === 'candidate_hold') {
      rightParts.push('<div class="hold-tag">⏸️ 暂存尾部未发（扣留 ' + esc(held.length) + ' 字）' + (held ? '：『' + esc(visText(held)) + '』' : '') + '</div>');
    } else if (kind === 'glitch_ignored') {
      rightParts.push('<span class="step-tag warn">🚫 忽略抖动</span>');
    } else if (kind === 'reflow') {
      rightParts.push('<span class="step-tag bad">⚠️ 触发整段重发 (reflow)</span>');
    } else if (kind === 'flush_tail') {
      const delta = dec.data && dec.data.delta ? String(dec.data.delta) : '';
      rightParts.push('<span class="step-tag ok">▶️ 释放尾部' + (delta ? '（' + esc(delta.length) + ' 字）' : '') + '</span>');
    } else {
      rightParts.push('<span class="step-tag">' + esc(dec.diff_label || kind || 'Diff 决策') + '</span>');
    }
  });
  (step.presenter_decisions || []).forEach(pd => {
    const isDrop = pd.action === 'drop';
    const expectedDrop = isDrop && pd.expected_drop === true;
    const streamLabel = {thought:'思考', status:'状态', answer:'正文', toolCall:'工具调用', image:'图片'}[pd.stream] || pd.stream || '-';
    const reasonLabel = {
      late_thought_after_answer:'正文已发后才到达的思考',
      late_status_after_answer:'正文已发后才到达的状态',
      duplicate_cross_source:'与另一来源（f21/f31）步骤文案重复',
      duplicate_status:'重复状态',
      empty_status:'空状态',
      duplicate_thought:'重复思考',
      suppressed_f31_status:'f31 状态进度已抑制（仅保留 f21 思考）',
      duplicate_image_content:'同回合已发送相同图片内容（按内容哈希去重）',
      undeliverable_image:'图片无法投递',
      unsupported_image:'客户端不支持图片'
    }[pd.reason] || pd.reason || '-';
    let head = '<span class="' + (expectedDrop ? 'step-tag' : (isDrop ? 'step-tag bad' : 'step-tag ok')) + '">'
      + (expectedDrop ? 'ℹ️ 呈现器抑制 ' : (isDrop ? '⛔ 呈现器丢弃 ' : '🎯 呈现器发送 ')) + esc(streamLabel) + '块</span>'
      + '<span class="muted">client=' + esc(pd.client || '-') + ' source=' + esc(pd.source || '-') + '</span>'
      + '<span class="muted">id=' + esc(pd.message_id || '-') + '</span>'
      + (pd.image_key ? '<span class="muted">imageKey=' + esc(pd.image_key) + '</span>' : '');
    if (isDrop) head += '<span class="muted">原因：' + esc(reasonLabel) + '</span>';
    else if (pd.cumulative_len !== null && pd.cumulative_len !== undefined) head += '<span class="muted">累计 ' + esc(pd.cumulative_len) + ' 字</span>';
    if (pd.reflowed) head += '<span class="step-tag bad">reflow</span>';
    const text = String(pd.text || '');
    const body = text ? '<pre class="exact-text">' + esc(visText(text)) + '</pre>' : '';
    rightParts.push('<div class="send-item"' + (isDrop && !expectedDrop ? ' style="border-color:#7f2a35;background:#2a1318"' : '') + '><div class="send-head">' + head + '</div>' + body + '</div>');
  });
  (step.sends || []).forEach((send, idx) => {
    const data = send.data || {};
    const kind = send.kind || data.kind || '';
    const text = String(data.text || '');
    const num = (data.seq === null || data.seq === undefined) ? (idx + 1) : data.seq;
    const isStatus = kind === 'agent_thought_chunk' && data.source === 'f31';
    const isTool = kind === 'tool_call' || kind === 'tool_call_update';
    const isImage = kind === 'agent_message_chunk' && data.source === 'image';
    const label = isTool ? ('工具调用 ' + kind) : (isImage ? '图片块' : (kind === 'agent_thought_chunk' ? (isStatus ? '状态增量 (f31)' : '思考增量') : (kind === 'agent_message_chunk' ? '正文增量' : (kind || '增量'))));
    let head = '<span class="send-badge">【' + esc(label) + ' #' + esc(num) + '】</span>';
    const msgId = data.messageId || send.message_id || '';
    if (kind === 'agent_thought_chunk' && msgId) head += '<span class="id-badge">id:' + esc(msgId) + '</span>';
    if (data.source && !isStatus) head += '<span class="step-tag">' + esc(data.source) + '</span>';
    if (isTool) {
      head += '<span class="id-badge">id:' + esc(data.toolCallId || '-') + '</span>';
      head += '<span class="muted">kind=' + esc(data.toolKind || '-') + ' status=' + esc(data.status || '-') + ' chunks=' + esc(data.toolCallChunkCount ?? '-') + '</span>';
    }
    if (isImage) {
      head += '<span class="muted">key=' + esc(data.imageKey || '-') + ' mime=' + esc(data.mimeType || '-') + ' bytes=' + esc(data.byteSize ?? '-') + ' mode=' + esc(data.renderMode || '-') + ' chunks=' + esc(data.imageChunkCount ?? '-') + '</span>';
    }
    if (send.latency_ms !== null && send.latency_ms !== undefined) head += '<span class="muted">+' + esc(send.latency_ms) + 'ms</span>';
    if (data.cumulativeLen !== null && data.cumulativeLen !== undefined) head += '<span class="muted">累计 ' + esc(data.cumulativeLen) + ' 字</span>';
    if (data.reflowed) head += '<span class="step-tag bad">⚠️ 触发整段重发 (reflow)</span>';
    if (send.cumulative_matches === false) head += '<span class="step-tag bad">⚠️ 累计长度不一致</span>';
    const sendBody = (isTool || isImage) ? '' : ('<pre class="exact-text">' + esc(visText(text)) + '</pre>');
    rightParts.push('<div class="send-item"><div class="send-head">' + head + '</div>' + sendBody + '</div>');
  });
  const changedDb = obs && (
    (obs.answer_diff && obs.answer_diff.kind && obs.answer_diff.kind !== 'unchanged') ||
    (obs.thoughts_diff && ((obs.thoughts_diff.added || []).length || (obs.thoughts_diff.removed || []).length || (obs.thoughts_diff.changed || []).length)) ||
    !!(step.activity_change && step.activity_change.from !== null && step.activity_change.from !== undefined)
  );
  const hasHoldback = (step.decisions || []).some(d => d.kind === 'holdback' || d.kind === 'candidate_hold');
  if (step.kind === 'db_change' && changedDb && !(step.sends || []).length && !hasHoldback) {
    rightParts.push('<div class="no-send">（本次未向 T3 发送任何增量）</div>');
  }
  if (step.kind === 'turn_end') {
    rightParts.push('<span class="step-tag end">🏁 回合结束</span>');
  }
  if (!rightParts.length) rightParts.push('<div class="muted">（无）</div>');
  return '<div class="step-row">' + time
    + '<div class="step-col left">' + leftParts.join('') + '</div>'
    + '<div class="step-col right">' + rightParts.join('') + '</div>'
    + '</div>';
}
function renderSectionB(t) {
  const steps = t.paired_steps || [];
  const filters = [['all','全部步骤'],['answer','只看正文增量'],['thought','只看思考增量'],['tool','只看工具调用'],['image','只看图片'],['anomaly','只看异常与暂存']];
  const buttons = filters.map(([key, label]) => '<button class="filter-pill ' + (state.stepFilter === key ? 'active' : '') + '" data-step-filter="' + key + '" type="button">' + label + '</button>').join('');
  const shown = steps.filter(s => stepMatchesFilter(s, state.stepFilter));
  const rows = shown.length ? shown.map(renderStepRow).join('') : '<div class="muted" style="padding:14px">当前筛选条件下没有步骤</div>';
  return '<h2 class="section-title">⏱️ 每次增量过程对照（从上到下，每行左边是 DB 新抓到的，右边是这一刻发给 T3 的增量）</h2>'
    + '<div class="filter-pills">' + buttons + '<span class="muted">共 ' + esc(steps.length) + ' 步，当前显示 ' + esc(shown.length) + ' 步</span></div>'
    + '<div class="steps-table">'
    + '<div class="step-row step-header"><div class="step-time">时间</div><div class="step-col">📥 DB 抓取变化</div><div class="step-col">📤 发给 T3 的增量</div></div>'
    + rows + '</div>';
}
function renderCompareView(d) {
  const t = d.trace;
  if (!t) {
    const enabled = state.traceStatus.enabled;
    return '<div class="card trace-empty"><h3>这个回合没有内容抓包记录</h3>'
      + '<p class="muted">开启内容抓包后，在 T3 Code 中发一条新消息，这里会显示「左 DB / 右 T3」的实时对照。</p>'
      + '<button id="traceEnableBtn" class="btn primary inline-enable" type="button">' + (enabled ? '内容抓包已开启（刷新）' : '开启内容抓包') + '</button>'
      + '<p class="muted">当前状态：' + (enabled ? '已开启' : '未开启（零明文模式）') + '</p></div>';
  }
  const anomalies = t.anomalies || [];
  const errorCount = anomalies.filter(a => a.severity === 'error').length;
  const anomalyBlock = anomalies.length
    ? '<details class="anomaly-details"' + (errorCount ? ' open' : '') + '><summary>' + (errorCount ? '❌ ' : '⚠️ ')
      + '自动检测到 ' + esc(anomalies.length) + ' 个同步异常'
      + (errorCount ? '（含 ' + esc(errorCount) + ' 个错误）' : '')
      + '（点击展开）</summary>' + renderTraceAnomalies(t) + '</details>'
    : '';
  const footer = '<div class="muted small footer-meta">抓包文件 ' + esc(t.file_name || '-')
    + ' · 事件 ' + esc(t.event_count || 0)
    + ' · 适配器 ' + esc((t.summary || {}).client_adapter || '-')
    + ' · 正文一致性 ' + ((t.comparison || {}).answer_exact_match === true ? '✅ 一致' : ((t.comparison || {}).answer_exact_match === false ? '❌ 不一致' : '⏳ 进行中'))
    + ' · 零重排校验 ' + (Number((t.comparison || {}).reflow_count || 0) === 0 ? '✅ 零重排' : '❌ ' + esc((t.comparison || {}).reflow_count) + ' 次')
    + ' · 状态块 ' + esc((t.comparison || {}).status_chunk_count || 0)
    + ' · 工具调用 ' + esc((t.comparison || {}).tool_call_count || 0)
    + ' · 图片 ' + esc((t.comparison || {}).emitted_image_count || 0) + '/' + esc((t.comparison || {}).db_image_count || 0)
    + ' · f31 抑制 ' + esc((t.comparison || {}).suppressed_status_drop_count || 0)
    + ' · 呈现器丢弃 ' + esc((t.comparison || {}).presenter_drop_count || 0) + ' 次'
    + ' · 完成信号 ' + esc((t.comparison || {}).final_completion_signal || '-')
    + ' · 投递 ' + esc((t.comparison || {}).final_delivery_status || '-') + '</div>';
  return renderLayerChain() + renderSectionA(t) + renderSectionB(t) + anomalyBlock + footer;
}
function renderPerfView(d) {
  if (d.trace_only) {
    return '<div class="card"><h3>该回合的 TurnLog 已被清理</h3><p class="muted">仅保留了内容抓包，请切换到「⚖️ 左右对照（DB 抓取 vs T3 收到）」查看对照。</p></div>';
  }
  return renderLayerChain() + renderKpis(d)
    + '<h2>阶段瀑布</h2>' + renderPhases(d)
    + '<h2>读到了什么 ↔ 发给了 T3 什么 ↔ 丢掉了什么 / 未转发</h2>' + renderColumns(d)
    + '<h2>体验体检</h2>' + renderDiagnostics(d)
    + renderRpc(d)
    + '<h2>中文时间线</h2>' + renderTimeline(d);
}
function renderEmptyState() {
  if (state.sideTab === 'history') {
    return '<div class="empty-state"><div class="empty-icon">🗂️</div>'
      + '<h2>历史记录里还没有符合条件的回合</h2>'
      + '<p class="empty-desc">可以在左侧切换「全部」，或回到「本次新增」等待新消息。</p></div>';
  }
  const on = state.traceStatus.enabled;
  const totalHist = oldTurns().length;
  let action;
  if (on) {
    action = '<div class="wait-on"><span class="pulse-dot"></span>✅ 内容抓包已开启 · 正在实时等待 T3 Code 新消息...</div>'
      + '<div class="empty-hint">直接去 T3 Code 发一句消息，这里会自动弹出左右对照</div>';
  } else {
    action = '<button id="emptyEnableBtn" class="btn primary big" type="button">开启内容抓包（开启后直接去 T3 发消息）</button>';
  }
  return '<div class="empty-state">'
    + '<div class="empty-icon">⚖️</div>'
    + '<h2>这里会实时捕获你接下来在 T3 Code 里发的每一轮对话。</h2>'
    + '<p class="empty-desc">左侧每一条卡片 = 1 次提问与回复（1 轮问答）。</p>'
    + action
    + '<button id="emptyHistoryBtn" class="link-btn" type="button">查看历史记录（' + esc(totalHist) + ' 条）</button>'
    + '</div>';
}
function renderVerdict(d) {
  const t = d.trace;
  if (!t) return '<span class="verdict pending">无内容抓包</span>';
  const c = t.comparison || {};
  if (c.post_answer_thought === true || (t.anomalies || []).some(a => a.code === 'post_answer_thought')) return '<span class="verdict bad">❌ 思考拆段</span>';
  if (c.thoughts_glued === true) return '<span class="verdict bad">❌ 发现差异（思考条目黏连无换行）</span>';
  if ((t.anomalies || []).some(a => a.code === 'status_chunks_glued' || a.code === 'thought_chunks_glued')) return '<span class="verdict bad">❌ 发现差异（思考/状态块黏连无换行）</span>';
  if ((t.anomalies || []).some(a => a.code === 'image_base64_leak' || a.code === 'image_not_emitted')) return '<span class="verdict bad">❌ 图片转发异常</span>';
  if (Number(c.reflow_count || 0) > 0) return '<span class="verdict bad">❌ 正文发生重发 (reflow ×' + esc(c.reflow_count) + ')</span>';
  if (c.answer_exact_match === false) return '<span class="verdict bad">❌ 发现差异（DB ' + esc(c.db_answer_len) + '字 vs T3 ' + esc(c.client_answer_len) + '字）</span>';
  if (c.thought_order_drift === true && c.thoughts_complete !== false && c.thoughts_exact_match !== true) return '<span class="verdict warn">⚠️ 内容完整（思考顺序漂移）</span>';
  if (c.answer_exact_match === true && c.thoughts_exact_match !== false) return '<span class="verdict ok">✅ 内容完全一致</span>';
  if (c.answer_exact_match === true) return '<span class="verdict bad">❌ 发现差异（思考内容不一致）</span>';
  return '<span class="verdict pending">⏳ 正在实时接收...</span>';
}
function bindMainEvents() {
  document.querySelectorAll('.mode-tab').forEach(btn => { btn.onclick = () => { state.view = btn.dataset.view; renderDetail(); }; });
  const hiddenToggle = $('hiddenToggle');
  if (hiddenToggle) hiddenToggle.onchange = () => { state.showHidden = hiddenToggle.checked; renderDetail(); };
  document.querySelectorAll('[data-step-filter]').forEach(btn => { btn.onclick = () => { state.stepFilter = btn.dataset.stepFilter; renderDetail(); }; });
  const rawBtn = $('rawToggle');
  if (rawBtn) rawBtn.onclick = () => { state.rawOpen = !state.rawOpen; renderDetail(); };
  const enableBtn = $('traceEnableBtn');
  if (enableBtn) enableBtn.onclick = () => {
    if (state.traceStatus.enabled) { fetchTraceStatus(); refresh(); } else { toggleTrace(); }
  };
  const emptyEnableBtn = $('emptyEnableBtn');
  if (emptyEnableBtn) emptyEnableBtn.onclick = () => toggleTrace();
  const emptyHistoryBtn = $('emptyHistoryBtn');
  if (emptyHistoryBtn) emptyHistoryBtn.onclick = () => switchSideTab('history');
}
function renderDetail() {
  const d = state.detail;
  if (!d) { $('main').innerHTML = renderEmptyState(); bindMainEvents(); return; }
  const info = findTurn(d.id) || {};
  const roundNo = d.round_no || info.round_no;
  const heading = (roundNo ? '第 ' + roundNo + ' 轮问答' : '问答')
    + ' · 本机时间 ' + fmtLocalTime(d.started_at)
    + ' · 耗时 ' + (d.duration_cn || '-');
  const tabs = '<div class="mode-tabs">'
    + '<button class="mode-tab ' + (state.view === 'compare' ? 'active' : '') + '" data-view="compare" type="button">⚖️ 左右对照（DB 抓取 vs T3 收到）</button>'
    + '<button class="mode-tab ' + (state.view === 'perf' ? 'active' : '') + '" data-view="perf" type="button">🔧 底层性能日志</button>'
    + '<label class="check-toggle"><input id="hiddenToggle" type="checkbox" ' + (state.showHidden ? 'checked' : '') + '> 显示换行/空格 (↵)</label>'
    + '<span class="grow"></span>'
    + '<span class="muted small">' + esc(d.file_name || '') + '</span>'
    + '</div>';
  const body = state.view === 'compare' ? renderCompareView(d) : renderPerfView(d);
  $('main').innerHTML = '<div class="summary-bar"><div class="turn-heading">' + esc(heading) + '</div>'
    + (state.view === 'compare' ? renderVerdict(d) : '')
    + '</div>' + tabs + body;
  bindMainEvents();
}
async function fetchDetail(id, opts) {
  opts = opts || {};
  if (!id) { state.detail = null; state.trace = null; renderDetail(); return; }
  try {
    const res = await fetch('/api/turn/' + encodeURIComponent(id) + '?show_titles=' + (state.showTitles ? '1' : '0'));
    if (!res.ok) throw new Error('HTTP ' + res.status);
    const detail = await res.json();
    state.detail = detail;
    state.trace = detail.trace || null;
    state.selected = id;
    if (!opts.preserveView) state.view = 'compare';
    renderSidebar();
    renderDetail();
  } catch (err) {
    $('main').innerHTML = '<div class="empty">读取回合失败：' + esc(err.message) + '</div>';
  }
}
function applyTurns(payload, isUpdate) {
  state.turns = payload.turns || [];
  if (!state.baselineReady) {
    state.baselineIds = new Set(state.turns.map(t => t.id));
    state.baselineReady = true;
  }
  const newList = newTurns();
  const topNewId = newList.length ? newList[0].id : null;
  if (topNewId && topNewId !== state.lastNewTopId) {
    state.lastNewTopId = topNewId;
    state.sideTab = 'new';
    state.selected = topNewId;
    renderSidebar();
    fetchDetail(topNewId);
    return;
  }
  const list = activeList();
  if (state.sideTab === 'new') {
    const topId = list.length ? list[0].id : null;
    if (!topId) {
      state.selected = null; state.detail = null; state.trace = null;
      renderSidebar(); renderDetail();
      return;
    }
    if (!state.selected || !list.some(t => t.id === state.selected)) {
      state.selected = topId;
      renderSidebar();
      fetchDetail(topId);
      return;
    }
    if (isUpdate) fetchDetail(state.selected, { preserveView: true });
    renderSidebar();
    return;
  }
  if (state.selected && !list.some(t => t.id === state.selected)) {
    if (list.length) { state.selected = list[0].id; renderSidebar(); fetchDetail(state.selected); return; }
    state.selected = null; state.detail = null; state.trace = null;
    renderSidebar(); renderDetail(); return;
  }
  if (!state.selected && list.length) {
    state.selected = list[0].id;
    renderSidebar();
    fetchDetail(state.selected);
    return;
  }
  if (isUpdate && state.selected) fetchDetail(state.selected, { preserveView: true });
  renderSidebar();
}
async function refresh() {
  try {
    const res = await fetch('/api/turns');
    applyTurns(await res.json());
  } catch (err) { $('turnList').innerHTML = '<div class="muted">加载失败：' + esc(err.message) + '</div>'; }
}
async function fetchTraceStatus() {
  try {
    const res = await fetch('/api/trace-status');
    if (!res.ok) throw new Error('HTTP ' + res.status);
    state.traceStatus = await res.json();
  } catch (_) {}
  renderTraceControls();
  if (!state.detail) renderDetail();
}
async function toggleTrace() {
  if (state.traceStatus.env_enabled && !state.traceStatus.file_enabled) {
    alert('当前由环境变量 GEMINI_TASK_ACP_TRACE_CONTENT 开启内容抓包，请移除环境变量后重启服务。');
    return;
  }
  const next = !state.traceStatus.enabled;
  try {
    const res = await fetch('/api/trace-toggle', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ enabled: next })
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(data.error || ('HTTP ' + res.status));
    state.traceStatus = data;
    renderTraceControls();
    await refresh();
    if (!state.detail) renderDetail();
    if (state.selected) await fetchDetail(state.selected, { preserveView: true });
  } catch (err) { alert('切换内容抓包失败：' + err.message); }
}
async function clearTraces() {
  if (!confirm('确定清空所有内容抓包记录？此操作不可撤销。')) return;
  try {
    const res = await fetch('/api/trace-clear', {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}'
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(data.error || ('HTTP ' + res.status));
    state.traceStatus = data;
    renderTraceControls();
    await refresh();
    if (state.selected) await fetchDetail(state.selected, { preserveView: true });
  } catch (err) { alert('清空抓包失败：' + err.message); }
}
function switchSideTab(tab) {
  state.sideTab = tab;
  const list = activeList();
  if (tab === 'new') {
    const topId = list.length ? list[0].id : null;
    state.lastNewTopId = topId;
    if (topId) { state.selected = topId; fetchDetail(topId); }
    else { state.selected = null; state.detail = null; state.trace = null; renderSidebar(); renderDetail(); }
  } else {
    if (list.length) { state.selected = list[0].id; fetchDetail(state.selected); }
    else { state.selected = null; state.detail = null; state.trace = null; renderSidebar(); renderDetail(); }
  }
  renderSidebar();
}
function ensureSelectionInHistory() {
  const list = historyTurns();
  if (state.sideTab !== 'history') { renderSidebar(); return; }
  if (state.selected && list.some(t => t.id === state.selected)) { renderSidebar(); return; }
  if (list.length) { state.selected = list[0].id; fetchDetail(state.selected); }
  else { state.selected = null; state.detail = null; state.trace = null; renderDetail(); }
  renderSidebar();
}
$('tabNew').onclick = () => switchSideTab('new');
$('tabHistory').onclick = () => switchSideTab('history');
$('filterTrace').onclick = () => { state.historyFilter = 'trace'; ensureSelectionInHistory(); };
$('filterAll').onclick = () => { state.historyFilter = 'all'; ensureSelectionInHistory(); };
$('clearNewBtn').onclick = () => {
  state.baselineIds = new Set(state.turns.map(t => t.id));
  state.lastNewTopId = null;
  state.selected = null; state.detail = null; state.trace = null;
  renderSidebar(); renderDetail();
};
$('turnList').addEventListener('click', (event) => { const card = event.target.closest('[data-id]'); if (card) fetchDetail(card.dataset.id); });
$('refreshBtn').onclick = refresh;
$('titleBtn').onclick = () => { state.showTitles = !state.showTitles; $('titleBtn').textContent = state.showTitles ? '隐藏标题' : '显示标题'; $('titleBtn').classList.toggle('warn', !state.showTitles); if (state.selected) fetchDetail(state.selected, { preserveView: true }); };
$('exportBtn').onclick = () => { if (!state.selected) return; window.location = '/api/export/' + encodeURIComponent(state.selected) + '?show_titles=' + (state.showTitles ? '1' : '0'); };
$('traceToggleBtn').onclick = toggleTrace;
$('traceClearBtn').onclick = clearTraces;
function connectStream() {
  if (!window.EventSource) { $('liveText').textContent = 'SSE 不可用'; return; }
  const source = new EventSource('/api/stream');
  source.onopen = () => { state.streamOk = true; $('liveDot').className = 'live-dot on'; $('liveText').textContent = '实时监听中'; };
  source.onerror = () => { state.streamOk = false; $('liveDot').className = 'live-dot off'; $('liveText').textContent = '重连中…'; };
  source.addEventListener('snapshot', (event) => { try { applyTurns(JSON.parse(event.data), false); } catch (_) {} });
  source.addEventListener('update', (event) => { try { applyTurns(JSON.parse(event.data), true); fetchTraceStatus(); } catch (_) {} });
}
renderSidebar();
renderDetail();
refresh();
fetchTraceStatus();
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

    def _csrf_ok(self) -> bool:
        host = (self.headers.get("Host") or "").strip().lower()
        if not (host.startswith("127.0.0.1:") or host.startswith("localhost:")):
            return False
        port = self.server.server_address[1]  # type: ignore[attr-defined]
        origin = self.headers.get("Origin")
        if not origin:
            return False
        origin_value = origin.strip().lower().rstrip("/")
        allowed = {
            f"http://127.0.0.1:{port}",
            f"http://localhost:{port}",
        }
        if origin_value not in allowed:
            return False
        sec_fetch_site = self.headers.get("Sec-Fetch-Site")
        if sec_fetch_site is not None and sec_fetch_site.strip().lower() != "same-origin":
            return False
        return True

    def _read_json_body(self) -> dict[str, Any] | None:
        try:
            length = int(self.headers.get("Content-Length", "0") or "0")
        except ValueError:
            return None
        if length <= 0 or length > 8192:
            return None
        try:
            raw = self.rfile.read(length)
            payload = json.loads(raw.decode("utf-8"))
        except Exception:
            return None
        if not isinstance(payload, dict):
            return None
        return payload

    def do_POST(self) -> None:
        parsed = urlparse(self.path)
        path = parsed.path
        config: InspectorConfig = self.server.config  # type: ignore[attr-defined]
        if path not in ("/api/trace-toggle", "/api/trace-clear"):
            self._send_json(404, {"error": "未找到接口", "path": path})
            return
        if not self._csrf_ok():
            self._send_json(403, {"error": "拒绝跨站请求（Host/Origin 校验失败）"})
            return
        if path == "/api/trace-toggle":
            payload = self._read_json_body()
            if payload is None or not isinstance(payload.get("enabled"), bool):
                self._send_json(400, {"error": '请求体必须是 {"enabled": true|false}'})
                return
            try:
                status = set_trace_toggle(
                    config.log_dir, bool(payload["enabled"]), config.trace_dir
                )
            except TraceToggleError as error:
                self._send_json(409, {"error": str(error)})
                return
            self._send_json(200, status)
            return
        if path == "/api/trace-clear":
            removed = clear_traces(config.log_dir, config.trace_dir)
            payload = trace_status(config.log_dir, config.trace_dir)
            payload["removed"] = removed
            self._send_json(200, payload)
            return

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        path = parsed.path
        query = parse_qs(parsed.query)
        config: InspectorConfig = self.server.config  # type: ignore[attr-defined]
        if path == "/":
            self._send(200, INDEX_HTML.encode("utf-8"), "text/html; charset=utf-8")
            return
        if path == "/api/turns":
            self._send_json(200, turns_payload(config.log_dir, config.trace_dir))
            return
        if path == "/api/trace-status":
            self._send_json(200, trace_status(config.log_dir, config.trace_dir))
            return
        if path.startswith("/api/trace/"):
            trace_id = unquote(path[len("/api/trace/"):])
            if not valid_trace_id(trace_id):
                self._send_json(400, {"error": "无效的抓包 ID"})
                return
            entry = find_trace_entry(config.log_dir, config.trace_dir, trace_id)
            if entry is None:
                self._send_json(404, {"error": "未找到抓包记录", "id": trace_id})
                return
            trace = analyze_trace(
                entry["path"],
                trace_id=entry["id"],
                log_dir=config.log_dir,
                trace_dir=config.trace_dir,
            )
            self._send_json(200, trace)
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
            show_titles = self._show_titles(query)
            if turn_path is None:
                entry = find_trace_entry(config.log_dir, config.trace_dir, turn_id)
                if entry is not None:
                    turn = build_trace_only_turn(
                        turn_id,
                        entry,
                        log_dir=config.log_dir,
                        trace_dir=config.trace_dir,
                        show_titles=show_titles,
                    )
                    self._send_json(200, turn)
                    return
                self._send_json(404, {"error": "未找到回合", "id": turn_id})
                return
            turn = analyze_turn(
                turn_path,
                turn_id=turn_id,
                show_titles=show_titles,
                t3_logs=config.t3_logs,
                provider_log_dir=config.provider_log_dir,
            )
            attach_trace_to_turn(turn, config.log_dir, config.trace_dir)
            self._send_json(200, turn)
            return
        if path.startswith("/api/export/"):
            turn_id = unquote(path[len("/api/export/"):])
            if not valid_turn_id(turn_id):
                self._send_json(400, {"error": "无效的回合 ID"})
                return
            turn_path = find_turn_path(config.log_dir, turn_id)
            show_titles = self._show_titles(query)
            if turn_path is None:
                entry = find_trace_entry(config.log_dir, config.trace_dir, turn_id)
                if entry is not None:
                    turn = build_trace_only_turn(
                        turn_id,
                        entry,
                        log_dir=config.log_dir,
                        trace_dir=config.trace_dir,
                        show_titles=show_titles,
                    )
                else:
                    self._send_json(404, {"error": "未找到回合", "id": turn_id})
                    return
            else:
                turn = analyze_turn(
                    turn_path,
                    turn_id=turn_id,
                    show_titles=show_titles,
                    t3_logs=config.t3_logs,
                    provider_log_dir=config.provider_log_dir,
                )
                attach_trace_to_turn(turn, config.log_dir, config.trace_dir)
            if turn_path is None and not turn.get("trace"):
                self._send_json(404, {"error": "未找到回合", "id": turn_id})
                return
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
                signature = log_signature(config.log_dir, config.trace_dir)
                if signature != last_signature:
                    payload = turns_payload(config.log_dir, config.trace_dir)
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

    # --- Clean layered TurnLog parser (the only supported schema) ---
    layered_lines = [
        "2026-12-20T01:00:00.000Z +00000ms [engine] turnId=layered1 obsSeq=0 begin session/prompt sessionId=sess-layer chatUUID=chat-layer promptLen=12 replySource=db buffering=line dbSettle=2 dbCompleteSettle=0.15",
        "2026-12-20T01:00:00.010Z +00010ms [acp] turnId=layered1 obsSeq=0 send_prompt elapsedMs=8 ok=1",
        "2026-12-20T01:00:00.020Z +00020ms [db] turnId=layered1 obsSeq=0 baseline chatUUID=chat-layer dbValid=1 dbIdx=2 dbPK=300 axCount=0",
        "2026-12-20T01:00:00.100Z +00100ms [db] turnId=layered1 obsSeq=1 db_change changed=1 src=db pk=300 opt=1 idx=2 rows=1 act=1 stop=1 comp=streaming signal=streaming deliv=delivered(index:2) goal=running answerLen=0 emittedLen=0 authLen=0 held=0 thLen=0 remyLines=2 remyChars=30 consent=0 elicit=0 wait=0 err=0 v=2:2,10:2,16:2,32:1,37:0",
        "2026-12-20T01:00:00.200Z +00200ms [db] turnId=layered1 obsSeq=2 db_change changed=1 src=db pk=300 opt=1 idx=2 rows=1 act=1 stop=1 comp=streaming signal=streaming deliv=delivered(index:2) goal=running answerLen=0 emittedLen=0 authLen=0 held=0 thLen=0 remyLines=2 remyChars=30 consent=0 elicit=0 wait=0 err=0 v=2:2,10:2,16:2,32:1,37:0",
        "2026-12-20T01:00:00.300Z +00300ms [engine] turnId=layered1 obsSeq=2 phase_change from=waiting to=streaming reason=first_chunk",
        "2026-12-20T01:00:00.400Z +00400ms [engine] turnId=layered1 obsSeq=2 diff_decision kind=hold stream=answer shared=0 prevEmitted=0 curLen=6 emittedLen=0 authLen=6 held=6 flushedChars=0 reason=holdback reflow=0",
        "2026-12-20T01:00:00.500Z +00500ms [presenter] turnId=layered1 obsSeq=2 presenter_emit stream=thought client=t3 messageId=thought-t1-layered1-1 textLen=9 totalLen=9 chunkIdx=1 reflowed=0 source=f21",
        "2026-12-20T01:00:00.600Z +00600ms [presenter] turnId=layered1 obsSeq=2 presenter_drop stream=status client=t3 reason=suppressed_f31_status textLen=20 source=f31 messageId=thought-t1-layered1-2",
        "2026-12-20T01:00:00.700Z +00700ms [presenter] turnId=layered1 obsSeq=2 presenter_drop stream=thought client=t3 reason=late_thought_after_answer textLen=4 source=f21 messageId=thought-t1-layered1-1",
        "2026-12-20T01:00:00.800Z +00800ms [acp] turnId=layered1 obsSeq=2 acp_send kind=agent_thought_chunk messageId=thought-t1-layered1-1 textLen=9 cumulativeLen=9 reflowed=0 source=f21",
        "2026-12-20T01:00:00.850Z +00850ms [engine] turnId=layered1 obsSeq=2 tool_call toolCallIdLen=18 toolCallIdSuffix=abc123 kind=search status=in_progress tools=1",
        "2026-12-20T01:00:00.900Z +00900ms [acp] turnId=layered1 obsSeq=2 acp_send kind=agent_message_chunk messageId=msg-1 textLen=6 cumulativeLen=6 reflowed=0 source=-",
        "2026-12-20T01:00:01.000Z +01000ms [acp] turnId=layered1 obsSeq=2 permission_req method=session/request_permission kind=execute optionCount=2",
        "2026-12-20T01:00:01.100Z +01100ms [acp] turnId=layered1 obsSeq=2 permission_res outcome=selected decision=allow kind=execute optionCount=2 elapsedMs=100",
        "2026-12-20T01:00:01.200Z +01200ms [ax] turnId=layered1 obsSeq=2 click decision=allow result=ok",
        "2026-12-20T01:00:01.300Z +01300ms [ax] turnId=layered1 obsSeq=2 observe ms=12 stop=0 consent=1 src=db",
        "2026-12-20T01:00:01.400Z +01400ms [ax] turnId=- obsSeq=0 rename applied chat=chat-layer source=prompt titleLen=10",
        "2026-12-20T01:00:01.500Z +01500ms [engine] turnId=layered1 obsSeq=2 confirm_read fromDB=1 comp=complete answerLen=6 emittedLen=6 authLen=6 reflowed=0",
        "2026-12-20T01:00:01.600Z +01600ms [engine] turnId=layered1 obsSeq=2 reconcile_pending emittedLen=6 authLen=6",
        "2026-12-20T01:00:01.700Z +01700ms [engine] turnId=layered1 obsSeq=2 end stopReason=end_turn because=db-complete elapsedMs=1700 polls=4 answerChunks=1 thoughtChunks=1 statusChunks=0 toolCalls=1 images=0 reflows=0 emittedLen=6 authLen=6 thoughtLen=9 src=db",
    ]

    f19_guard_line = parse_line(
        "2026-12-20T01:00:01.660Z +01660ms [db] turnId=layered1 obsSeq=3 db_change changed=1 src=db pk=301 opt=2 idx=2 rows=1 act=1 stop=0 comp=complete signal=complete deliv=delivered(index:2) goal=done answerLen=12 emittedLen=12 authLen=12 held=0 thLen=0 consent=0 elicit=1 f52=1 f61=1 sources=3 unkF19=99 wait=0 err=0",
        99,
    )
    check(f19_guard_line is not None, "db_change with f52/f61/sources/unkF19 parsed")
    f19_guard_text = translate_event(f19_guard_line)
    check("追问/表单块 elicit=1" in f19_guard_text, f"elicit rendered: {f19_guard_text}")
    check("后续建议 f52=1" in f19_guard_text, f"f52 rendered: {f19_guard_text}")
    none_evt = translate_event(
        {"kind": "db_change", "fields": {"unkF19": "none", "elicit": "0", "f52": "0"}, "rest": ""}
    )
    check("未知 f19 块" not in none_evt, f"unkF19=none suppressed: {none_evt}")
    check("f61=1" in f19_guard_text and "HTML 文档产物" in f19_guard_text, f"f61 rendered: {f19_guard_text}")
    check("引用来源 3" in f19_guard_text, f"sources rendered: {f19_guard_text}")
    check("未知 f19 块 99" in f19_guard_text, f"unkF19 rendered: {f19_guard_text}")
    click_ok_evt = parse_line(
        "2026-12-20T01:00:00.900Z +00900ms [ax] turnId=layered1 obsSeq=2 click decision=allow result=ok",
        3,
    )
    click_ok_text = translate_event(click_ok_evt, False) if click_ok_evt else ""
    check("结果 成功" in click_ok_text and "未成功" not in click_ok_text, f"click result=ok: {click_ok_text}")
    click_fail_evt = parse_line(
        "2026-12-20T01:00:00.950Z +00950ms [ax] turnId=layered1 obsSeq=2 click decision=allow result=fail reason=card-not-found:s0/c0/o0",
        4,
    )
    click_fail_text = translate_event(click_fail_evt, False) if click_fail_evt else ""
    check(
        "结果 未成功" in click_fail_text
        and "card-not-found:s0/c0/o0" in click_fail_text,
        f"click fail reason token: {click_fail_text}",
    )
    for token, expected_cn in (
        ("no-user-row", "等待用户消息入库"),
        ("awaiting-assistant-row", "已见用户行，等待助手回复入库"),
        ("no-user-row-timeout", "超时：未见新用户消息入库"),
        ("no-assistant-row-timeout", "超时：未见助手回复入库"),
    ):
        diag_evt = parse_line(
            f"2026-12-20T01:00:02.000Z +02000ms [db] turnId=layered1 obsSeq=4 db_change changed=1 src=db-pending error={token}",
            102,
        )
        check(diag_evt is not None, f"db_change with error={token} parsed")
        diag_text = translate_event(diag_evt)
        check(expected_cn in diag_text and token in diag_text, f"error={token} rendered: {diag_text}")
        diag_field_evt = parse_line(
            f"2026-12-20T01:00:02.100Z +02100ms [db] turnId=layered1 obsSeq=5 db_change changed=1 src=db-pending diag={token}",
            103,
        )
        check(diag_field_evt is not None, f"db_change with diag={token} parsed")
        diag_field_text = translate_event(diag_field_evt)
        check(
            expected_cn in diag_field_text and token in diag_field_text,
            f"diag={token} rendered: {diag_field_text}",
        )
        check(because_cn(token) == expected_cn, f"because_cn({token}) == {expected_cn}")
    unhandled_evt = parse_line(
        "2026-12-20T01:00:01.620Z +01620ms [acp] turnId=- obsSeq=0 unhandled_prompt_blocks count=2 types=audio,video mimeTypes=audio/wav,video/mp4 hasDataCount=1 hasURICount=1",
        100,
    )
    attach_evt = parse_line(
        "2026-12-20T01:00:01.640Z +01640ms [acp] turnId=- obsSeq=0 prompt_attachments count=2 tempCount=1 totalBytes=2048 mimeTypes=image/png,image/jpeg",
        101,
    )
    check(unhandled_evt is not None and "audio,video" in translate_event(unhandled_evt), "unhandled_prompt_blocks rendered")
    check(attach_evt is not None and "输入图片附件：2 张" in translate_event(attach_evt), "prompt_attachments rendered")
    check(fold_key({"f52": "1"}) != fold_key({"f52": "0"}), "fold_key distinguishes f52")
    check(fold_key({"unkF19": "99"}) != fold_key({}), "fold_key distinguishes unkF19")
    check(fold_key({"f61": "1"}) != fold_key({}), "fold_key distinguishes f61")
    check(fold_key({"sources": "3"}) != fold_key({}), "fold_key distinguishes sources")

    for index, sample in enumerate(layered_lines):
        parsed = parse_line(sample, index + 1)
        check(
            parsed is not None
            and parsed["layer"] in ("db", "engine", "presenter", "acp", "ax")
            and parsed["turn_id"] in ("layered1", "-")
            and isinstance(parsed["obs_seq"], int),
            f"layered TurnLog prefix parsed #{index}",
        )

    # Legacy unlayered / malformed lines are rejected, never reinterpreted.
    for legacy_sample in (
        "2026-12-19T09:09:08.493Z +00001ms begin session/prompt turnId=a3f3a728 sessionId=sess promptLen=3",
        "2026-12-19T09:09:20.629Z +12137ms obs opt=1 src=db stop=1 comp=streaming",
        "2026-12-19T09:09:20.629Z +12137ms emit_thought chunkLen=35 totalThought=35 chunkIdx=1",
        "2026-12-19T09:09:47.850Z +39175ms emit_answer chunkLen=109 totalEmitted=109 authLen=133 held=24 reflow=0 chunkIdx=1",
        "2026-12-19T09:09:48.000Z +40887ms diff_event kind=holdback_flush flushedChars=24 reason=calm",
        "2026-12-19T09:09:51.620Z +43127ms stopReason=end_turn because=db-complete obs opt=7 src=db",
        "2026-12-19T09:09:51.621Z +43129ms end stopReason=end_turn because=db-complete elapsedMs=43129",
        "begin session/prompt turnId=legacy sessionId=sess-x promptLen=3",
        "not a timestamped line at all",
        "",
    ):
        check(
            parse_line(legacy_sample, 1) is None,
            f"legacy/unlayered line rejected: {legacy_sample[:48]}",
        )

    layered_begin = parse_line(layered_lines[0], 1)
    check(
        layered_begin is not None
        and layered_begin["layer"] == "engine"
        and layered_begin["turn_id"] == "layered1"
        and layered_begin["obs_seq"] == 0
        and layered_begin["kind"] == "begin",
        "layered begin metadata",
    )
    layered_change = parse_line(layered_lines[3], 4)
    check(
        layered_change is not None
        and layered_change["kind"] == "db_change"
        and layered_change["layer"] == "db"
        and layered_change["obs_seq"] == 1
        and (layered_change["obs"] or {}).get("remyLines") == "2"
        and (layered_change["fields"] or {}).get("changed") == "1",
        "layered db_change parsed with obsSeq and remy fields",
    )
    layered_rename = parse_line(layered_lines[17], 18)
    check(
        layered_rename is not None
        and layered_rename["layer"] == "ax"
        and layered_rename["turn_id"] == "-"
        and layered_rename["obs_seq"] == 0
        and layered_rename["kind"] == "rename"
        and layered_rename["fields"].get("action") == "applied"
        and layered_rename["fields"].get("source") == "prompt"
        and layered_rename["fields"].get("titleLen") == "10",
        "layered ax rename parsed with turnId=- obsSeq=0",
    )

    layered_expected = {
        0: "开始回合",
        1: "已发送提示词",
        2: "建立基线",
        3: "DB 变化",
        5: "阶段切换",
        6: "暂缓发送",
        7: "呈现器发送",
        9: "呈现器丢弃",
        10: "发给 T3",
        13: "请求用户授权",
        14: "授权结果",
        15: "点击审批按钮",
        16: "AX 观察",
        18: "确认读取",
        19: "等待尾部对账",
        20: "回合结束",
    }
    for index, expected in layered_expected.items():
        layered_event = parse_line(layered_lines[index], index + 1)
        translated = (
            translate_event(layered_event, False) if layered_event else ""
        )
        check(
            expected in translated,
            f"layered event translation #{index} contains {expected}: {translated}",
        )
    check(
        "正文已发后才到达的思考"
        in translate_event(parse_line(layered_lines[9], 10), False),
        "layered presenter_drop reason translated",
    )
    cross_source_drop = parse_line(
        "2026-12-20T01:00:00.710Z +00710ms [presenter] turnId=layered1 obsSeq=2 "
        "presenter_drop stream=thought client=t3 reason=duplicate_cross_source "
        "textLen=9 source=f21 messageId=thought-t1-layered1-1",
        1,
    )
    check(
        cross_source_drop is not None
        and "与另一来源（f21/f31）步骤文案重复"
        in translate_event(cross_source_drop, False),
        "duplicate_cross_source presenter_drop reason translated",
    )
    check(
        ENGINE_EVENT_CN.get("turn_ended") == "回合结束"
        and ENGINE_EVENT_CN.get("finish") == "完成收尾",
        "turn_ended and finish engine events translated",
    )
    check(
        "状态块 0" in translate_event(parse_line(layered_lines[20], 21), False)
        and "工具调用 1" in translate_event(parse_line(layered_lines[20], 21), False),
        "layered end statusChunks/toolCalls translated",
    )
    check(
        "f31" in translate_event(parse_line(layered_lines[8], 9), False)
        and "呈现器抑制" in translate_event(parse_line(layered_lines[8], 9), False)
        and "⚠️" not in translate_event(parse_line(layered_lines[8], 9), False),
        "layered f31 status suppression translated as expected info",
    )
    check(
        "工具调用" in translate_event(parse_line(layered_lines[11], 12), False)
        and "…abc123" in translate_event(parse_line(layered_lines[11], 12), False),
        "layered engine tool_call translated",
    )

    # Helpers / protocol / archive / timezone formatting.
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
    archive_iso = parse_archive_stamp_utc("20261219-090908-492-a3f3a728")
    check(archive_iso == "2026-12-19T09:09:08.492Z", "archive filename parsed as UTC ISO")
    check(archive_iso.endswith("Z"), "archive filename ISO ends with Z")
    parsed_archive = datetime.fromisoformat(archive_iso.replace("Z", "+00:00"))
    check(
        parsed_archive.tzinfo is not None
        and parsed_archive.utcoffset() == timezone.utc.utcoffset(parsed_archive),
        "archive filename timestamp is timezone-aware UTC",
    )
    check(
        ensure_utc_iso("2026-12-19T09:09:08.492+00:00") == "2026-12-19T09:09:08.492Z",
        "ensure_utc_iso normalizes offset timestamps to Z",
    )
    check(ensure_utc_iso("") == "", "ensure_utc_iso keeps empty string")
    check(parse_archive_stamp_utc("last-trace") == "", "non-stamp filename yields empty UTC")
    expected_local_dt = (
        datetime.fromisoformat("2026-12-19T09:09:08.492+00:00")
        .astimezone()
        .strftime("%Y-%m-%d %H:%M:%S")
    )
    expected_local_time = (
        datetime.fromisoformat("2026-12-19T09:09:08.492+00:00")
        .astimezone()
        .strftime("%H:%M:%S")
    )
    check(
        fmt_local_datetime("2026-12-19T09:09:08.492Z") == expected_local_dt,
        "fmt_local_datetime converts UTC to system local timezone",
    )
    check(
        fmt_local_time("2026-12-19T09:09:08.492Z") == expected_local_time
        and re.fullmatch(r"\d{2}:\d{2}:\d{2}", fmt_local_time("2026-12-19T09:09:08.492Z")) is not None,
        "fmt_local_time converts UTC to local HH:MM:SS",
    )
    check(
        fmt_local_datetime("") == "-"
        and fmt_local_datetime("not-a-date") == "not-a-date"
        and fmt_local_time(None) == "-",
        "local timezone helpers handle empty/invalid input without crashing",
    )
    malformed_rename = parse_line(
        "2026-12-19T10:00:00.000Z +00001ms [ax] turnId=- obsSeq=0 rename broken titleLen=12 source=t3",
        1,
    )
    check(malformed_rename is not None, "malformed layered rename parsing")
    check(
        "super-secret" not in translate_event(malformed_rename, False),
        "malformed rename fallback title redaction",
    )
    check(
        "titleLen=6"
        in redact_title_line(
            "2026-12-19T10:00:00.000Z +00001ms [ax] turnId=- obsSeq=0 rename skipped reason=stale source=t3 titleLen=6"
        ),
        "rename skipped line keeps titleLen without plaintext",
    )
    check(
        "33 字"
        in translate_event(
            parse_line(
                "2026-12-20T01:00:01.400Z +01400ms [ax] turnId=- obsSeq=0 rename applied chat=c source=t3 titleLen=33",
                1,
            ),
            False,
        ),
        "rename applied logs titleLen instead of plaintext",
    )
    check(
        "alert(1)" not in translate_event(
            parse_line(
                "2026-12-20T01:00:01.400Z +01400ms [ax] turnId=- obsSeq=0 rename applied chat=c source=t3 titleLen=33",
                1,
            ),
            False,
        ),
        "rename applied default never leaks legacy plaintext",
    )
    check(
        "alert(1)" in translate_event(
            parse_line(
                "2026-12-20T01:00:01.400Z +01400ms [ax] turnId=- obsSeq=0 rename applied chat=c source=t3 title=<img src=x onerror=alert(1)>",
                1,
            ),
            True,
        ),
        "rename applied opt-in title reveal for legacy plaintext logs",
    )

    bucket = "20261219-120000-000"
    turn_a = f"{bucket}-aaaaaa"
    turn_b = f"{bucket}-bbbbbb"
    check(
        trace_filename_matches(f"{turn_a}.jsonl", turn_b) is False,
        "trace filename match rejects different turn ids in same millisecond bucket",
    )
    check(
        trace_filename_matches(f"{turn_a}.jsonl", turn_a) is True,
        "trace filename match accepts exact stem",
    )

    with tempfile.TemporaryDirectory(prefix="acp-inspector-test-") as tmp:
        log_dir = Path(tmp)
        turns_dir = log_dir / "turns"
        turns_dir.mkdir(parents=True)

        real_lines = [
            "2026-12-20T09:09:08.493Z +00000ms [engine] turnId=layered1 obsSeq=0 begin session/prompt sessionId=sess-layer chatUUID=c_layer_real promptLen=12 replySource=db buffering=line dbSettle=2 dbCompleteSettle=0.15",
            "2026-12-20T09:09:11.993Z +03500ms [acp] turnId=layered1 obsSeq=0 send_prompt elapsedMs=3500 ok=1",
            "2026-12-20T09:09:12.003Z +03510ms [db] turnId=layered1 obsSeq=0 baseline chatUUID=c_layer_real dbValid=1 dbIdx=2 dbPK=300 axCount=0",
            "2026-12-20T09:09:12.093Z +03600ms [db] turnId=layered1 obsSeq=1 db_change changed=1 src=db pk=300 opt=1 idx=2 rows=1 act=1 stop=1 comp=streaming signal=streaming deliv=delivered(index:2) goal=running answerLen=0 emittedLen=0 authLen=0 held=0 thLen=0 remyLines=2 remyChars=30 consent=0 elicit=0 wait=0 err=0 v=2:2,10:2,16:2,32:1,37:0",
            "2026-12-20T09:09:12.193Z +03700ms [db] turnId=layered1 obsSeq=2 db_change changed=1 src=db pk=300 opt=1 idx=2 rows=1 act=1 stop=1 comp=streaming signal=streaming deliv=delivered(index:2) goal=running answerLen=0 emittedLen=0 authLen=0 held=0 thLen=0 remyLines=2 remyChars=30 consent=0 elicit=0 wait=0 err=0 v=2:2,10:2,16:2,32:1,37:0",
            "2026-12-20T09:09:20.593Z +12100ms [db] turnId=layered1 obsSeq=3 db_change changed=1 src=db pk=300 opt=2 idx=2 rows=1 act=3 stop=1 comp=streaming signal=streaming deliv=delivered(index:2) goal=running answerLen=0 emittedLen=0 authLen=0 held=0 thLen=35 remyLines=2 remyChars=30 consent=0 elicit=0 wait=0 err=0 v=2:2,10:2,16:2,32:1,37:0",
            "2026-12-20T09:09:20.693Z +12200ms [engine] turnId=layered1 obsSeq=3 phase_change from=waiting to=streaming reason=first_chunk",
            "2026-12-20T09:09:20.793Z +12300ms [engine] turnId=layered1 obsSeq=3 diff_decision kind=hold stream=answer shared=0 prevEmitted=0 curLen=6 emittedLen=0 authLen=6 held=6 flushedChars=0 reason=holdback reflow=0",
            "2026-12-20T09:09:20.843Z +12350ms [presenter] turnId=layered1 obsSeq=3 presenter_emit stream=thought client=t3 messageId=thought-t1-layered1-1 textLen=35 totalLen=35 chunkIdx=1 reflowed=0 source=f21",
            "2026-12-20T09:09:20.893Z +12400ms [acp] turnId=layered1 obsSeq=3 acp_send kind=agent_thought_chunk messageId=thought-t1-layered1-1 textLen=35 cumulativeLen=35 reflowed=0 source=f21",
            "2026-12-20T09:09:33.493Z +25000ms [db] turnId=layered1 obsSeq=4 db_change changed=1 src=db pk=300 opt=3 idx=2 rows=1 act=4 stop=1 comp=streaming signal=streaming deliv=delivered(index:2) goal=running answerLen=0 emittedLen=0 authLen=0 held=0 thLen=80 remyLines=2 remyChars=30 consent=0 elicit=0 wait=0 err=0 v=2:2,10:2,16:2,32:1,37:0",
            "2026-12-20T09:09:45.593Z +37100ms [db] turnId=layered1 obsSeq=5 db_change changed=1 src=db pk=300 opt=4 idx=2 rows=1 act=5 stop=1 comp=streaming signal=streaming deliv=delivered(index:2) goal=running answerLen=0 emittedLen=0 authLen=0 held=0 thLen=80 remyLines=2 remyChars=30 consent=0 elicit=0 wait=0 err=0 v=2:2,10:2,16:2,32:1,37:0",
            "2026-12-20T09:09:45.643Z +37150ms [presenter] turnId=layered1 obsSeq=5 presenter_drop stream=status client=t3 reason=suppressed_f31_status textLen=20 source=f31 messageId=thought-t1-layered1-2",
            "2026-12-20T09:09:47.493Z +39000ms [db] turnId=layered1 obsSeq=6 db_change changed=1 src=db pk=300 opt=5 idx=2 rows=1 act=5 stop=1 comp=streaming signal=streaming deliv=delivered(index:2) goal=running answerLen=6 emittedLen=0 authLen=6 held=6 thLen=80 remyLines=2 remyChars=30 consent=0 elicit=0 wait=0 err=0 v=2:2,10:2,16:2,32:1,37:0",
            "2026-12-20T09:09:47.543Z +39050ms [engine] turnId=layered1 obsSeq=6 diff_decision kind=holdback_flush stream=answer shared=0 prevEmitted=0 curLen=6 emittedLen=6 authLen=6 held=0 flushedChars=6 reason=calm reflow=0",
            "2026-12-20T09:09:47.593Z +39100ms [presenter] turnId=layered1 obsSeq=6 presenter_emit stream=answer client=t3 messageId=msg-1 textLen=6 totalLen=6 chunkIdx=1 reflowed=0 source=-",
            "2026-12-20T09:09:47.643Z +39150ms [acp] turnId=layered1 obsSeq=6 acp_send kind=agent_message_chunk messageId=msg-1 textLen=6 cumulativeLen=6 reflowed=0 source=-",
            "2026-12-20T09:09:47.693Z +39200ms [presenter] turnId=layered1 obsSeq=6 presenter_drop stream=thought client=t3 reason=late_thought_after_answer textLen=4 source=f21 messageId=thought-t1-layered1-1",
            "2026-12-20T09:09:47.793Z +39300ms [engine] turnId=layered1 obsSeq=6 diff_decision kind=reflow stream=answer shared=2 prevEmitted=6 curLen=6 emittedLen=6 authLen=6 held=0 flushedChars=0 reason=reflow reflow=1",
            "2026-12-20T09:09:47.893Z +39400ms [acp] turnId=layered1 obsSeq=6 permission_req method=session/request_permission kind=execute optionCount=2",
            "2026-12-20T09:09:47.993Z +39500ms [acp] turnId=layered1 obsSeq=6 permission_res outcome=selected decision=allow kind=execute optionCount=2 elapsedMs=100",
            "2026-12-20T09:09:48.093Z +39600ms [ax] turnId=layered1 obsSeq=6 click decision=allow result=ok",
            "2026-12-20T09:09:48.193Z +39700ms [ax] turnId=layered1 obsSeq=6 observe ms=12 stop=0 consent=1 src=db",
            "2026-12-20T09:09:48.293Z +39800ms [ax] turnId=- obsSeq=0 rename applied chat=c_layer_real source=t3 titleLen=33",
            "2026-12-20T09:09:48.393Z +39900ms [engine] turnId=layered1 obsSeq=6 confirm_read fromDB=1 comp=complete answerLen=6 emittedLen=6 authLen=6 reflowed=0",
            "2026-12-20T09:09:48.493Z +40000ms [engine] turnId=layered1 obsSeq=6 reconcile_pending emittedLen=6 authLen=6",
            "2026-12-20T09:09:51.622Z +43129ms [engine] turnId=layered1 obsSeq=6 end stopReason=end_turn because=db-complete elapsedMs=43129 polls=156 answerChunks=1 thoughtChunks=1 statusChunks=0 toolCalls=0 images=0 reflows=1 emittedLen=6 authLen=8 thoughtLen=80 src=db",
        ]
        real_path = turns_dir / "20261220-090908-493-layered1.log"
        real_path.write_text("\n".join(real_lines) + "\n", encoding="utf-8")
        check(quick_turn_id(real_path) == "layered1", "quick_turn_id reads layered turnId")

        test_path = turns_dir / "20261220-080000-000-chat-test.log"
        test_path.write_text(
            "\n".join(
                [
                    "2026-12-20T08:00:00.000Z +00000ms [engine] turnId=chat-test obsSeq=0 begin session/prompt sessionId=sess-unit-1 chatUUID=chat-close-1 promptLen=5 replySource=db buffering=line dbSettle=2 dbCompleteSettle=0.15",
                    "2026-12-20T08:00:00.001Z +00001ms [acp] turnId=chat-test obsSeq=0 send_prompt elapsedMs=1 ok=1",
                    "2026-12-20T08:00:00.002Z +00002ms [db] turnId=chat-test obsSeq=0 baseline chatUUID=chat-close-1 dbValid=1 dbIdx=2 dbPK=300 axCount=0",
                    "2026-12-20T08:00:00.003Z +00003ms [presenter] turnId=chat-test obsSeq=1 presenter_emit stream=answer client=t3 messageId=msg-1 textLen=4 totalLen=4 chunkIdx=1 reflowed=0 source=-",
                    "2026-12-20T08:00:00.004Z +00004ms [acp] turnId=chat-test obsSeq=1 acp_send kind=agent_message_chunk messageId=msg-1 textLen=4 cumulativeLen=4 reflowed=0 source=-",
                    "2026-12-20T08:00:00.005Z +00005ms [engine] turnId=chat-test obsSeq=1 end stopReason=end_turn because=db-complete elapsedMs=5 polls=1 answerChunks=1 thoughtChunks=0 statusChunks=0 reflows=0 emittedLen=4 authLen=4 thoughtLen=0 src=db",
                ]
            )
            + "\n",
            encoding="utf-8",
        )

        active_path = turns_dir / "20261220-080500-000-active.log"
        active_path.write_text(
            "\n".join(
                [
                    "2026-12-20T08:05:00.000Z +00000ms [engine] turnId=active obsSeq=0 begin session/prompt sessionId=sess_active chatUUID=c_active promptLen=10 replySource=db buffering=line dbSettle=2 dbCompleteSettle=0.15",
                    "2026-12-20T08:05:00.002Z +00002ms [acp] turnId=active obsSeq=0 send_prompt elapsedMs=2 ok=1",
                ]
            )
            + "\n",
            encoding="utf-8",
        )

        layered_cancel_line = (
            "2026-12-20T01:10:00.100Z +00100ms [engine] turnId=cancel1 obsSeq=1 cancel because=permission"
        )
        layered_cancel_path = turns_dir / "20261220-011000-000-cancel1.log"
        layered_cancel_path.write_text(
            "\n".join(
                [
                    "2026-12-20T01:10:00.000Z +00000ms [engine] turnId=cancel1 obsSeq=0 begin session/prompt sessionId=sess-cancel chatUUID=cancel_real_1 promptLen=3 replySource=db buffering=line dbSettle=2 dbCompleteSettle=0.15",
                    layered_cancel_line,
                    "2026-12-20T01:10:00.200Z +00200ms [engine] turnId=cancel1 obsSeq=1 end stopReason=cancelled because=permission elapsedMs=200 polls=1 answerChunks=0 thoughtChunks=0 statusChunks=0 reflows=0 emittedLen=0 authLen=0 thoughtLen=0 src=db",
                ]
            )
            + "\n",
            encoding="utf-8",
        )
        layered_cancel_event = parse_line(layered_cancel_line, 2)
        check(
            layered_cancel_event is not None
            and "取消回合" in translate_event(layered_cancel_event, False)
            and "权限" in translate_event(layered_cancel_event, False),
            "layered cancel translated",
        )
        image_export_ok = parse_line(
            "2026-12-20T02:00:00.000Z +00000ms [ax] turnId=imgexp1 obsSeq=3 image_export result=ok mimeType=image/png byteSize=12345 ms=88",
            1,
        )
        image_export_miss = parse_line(
            "2026-12-20T02:00:01.000Z +00000ms [ax] turnId=imgexp1 obsSeq=4 image_export result=miss ms=1500",
            1,
        )
        check(
            image_export_ok is not None
            and "AX 图片导出" in translate_event(image_export_ok, False)
            and "成功" in translate_event(image_export_ok, False)
            and "image/png" in translate_event(image_export_ok, False)
            and "12345" in translate_event(image_export_ok, False),
            "image_export ok translated",
        )
        check(
            image_export_miss is not None
            and "AX 图片导出" in translate_event(image_export_miss, False)
            and "未命中" in translate_event(image_export_miss, False)
            and "未知事件" not in translate_event(image_export_miss, False),
            "image_export miss translated",
        )
        image_export_deferred = parse_line(
            "2026-12-20T02:00:02.000Z +00000ms [ax] turnId=imgexp1 obsSeq=5 "
            "image_export result=miss ms=420 deferred=true",
            1,
        )
        image_export_retry = parse_line(
            "2026-12-20T02:00:03.000Z +00000ms [ax] turnId=imgexp1 obsSeq=6 "
            "image_export result=ok mimeType=image/webp byteSize=777 ms=55 retry=true",
            1,
        )
        check(
            image_export_deferred is not None
            and image_export_deferred["fields"].get("deferred") == "true"
            and "AX 图片导出" in translate_event(image_export_deferred, False)
            and "未命中" in translate_event(image_export_deferred, False)
            and "延后导出（deferred）" in translate_event(image_export_deferred, False)
            and "未知事件" not in translate_event(image_export_deferred, False),
            "image_export deferred translated",
        )
        check(
            image_export_retry is not None
            and image_export_retry["fields"].get("retry") == "true"
            and "AX 图片导出" in translate_event(image_export_retry, False)
            and "成功" in translate_event(image_export_retry, False)
            and "重试（retry）" in translate_event(image_export_retry, False)
            and "image/webp" in translate_event(image_export_retry, False)
            and "777" in translate_event(image_export_retry, False),
            "image_export retry translated",
        )
        image_export_deferred_false = parse_line(
            "2026-12-20T02:00:04.000Z +00000ms [ax] turnId=imgexp1 obsSeq=7 "
            "image_export result=ok mimeType=image/png byteSize=10 ms=9 deferred=false retry=false",
            1,
        )
        check(
            image_export_deferred_false is not None
            and "延后导出" not in translate_event(image_export_deferred_false, False)
            and "重试" not in translate_event(image_export_deferred_false, False)
            and "成功" in translate_event(image_export_deferred_false, False),
            "image_export false deferred/retry omitted",
        )
        db_change_pending = parse_line(
            "2026-12-20T02:01:00.000Z +00000ms [db] turnId=card1 obsSeq=1 "
            "db_change changed=1 src=db pk=468 opt=3 idx=2 rows=1 act=2 stop=1 "
            "comp=streaming signal=streaming deliv=delivered(index:2) goal=blocked "
            "answerLen=0 emittedLen=0 authLen=0 held=0 thLen=0 actionCards=1 pendingCard=1 "
            "consent=0 elicit=0 wait=1 err=0",
            1,
        )
        db_change_done = parse_line(
            "2026-12-20T02:01:05.000Z +05000ms [db] turnId=card1 obsSeq=2 "
            "db_change changed=1 src=db pk=62 opt=9 idx=2 rows=1 act=2 stop=0 "
            "comp=complete signal=complete deliv=delivered(index:2) goal=done "
            "answerLen=10 emittedLen=10 authLen=10 held=0 thLen=0 actionCards=1 pendingCard=0 "
            "consent=0 elicit=0 wait=0 err=0",
            2,
        )
        check(
            db_change_pending is not None
            and db_change_pending["obs"]["actionCards"] == "1"
            and db_change_pending["obs"]["pendingCard"] == "1"
            and "动作卡 1" in translate_event(db_change_pending, False)
            and "待审批卡片" in translate_event(db_change_pending, False),
            "db_change actionCards & pendingCard=1 highlighted",
        )
        check(
            db_change_done is not None
            and db_change_done["obs"]["actionCards"] == "1"
            and db_change_done["obs"]["pendingCard"] == "0"
            and "动作卡 1" in translate_event(db_change_done, False)
            and "待审批卡片" not in translate_event(db_change_done, False),
            "db_change actionCards=1 pendingCard=0 not highlighted",
        )
        check(
            fold_key(db_change_pending["obs"]) != fold_key(db_change_done["obs"])
            and fold_key({"actionCards": "1", "pendingCard": "1"})
            != fold_key({"actionCards": "1", "pendingCard": "0"})
            and fold_key({"actionCards": "0", "pendingCard": "0"})
            != fold_key({"actionCards": "1", "pendingCard": "0"}),
            "fold_key tracks actionCards and pendingCard",
        )
        selection_expectations = [
            ("db_row", "按DB行定位"),
            ("db_conv_idx", "按会话图序定位"),
            ("miss", "未挂载延后"),
            ("chat_mismatch", "会话未匹配"),
            ("no_address", "无DB地址"),
        ]
        for mode, label in selection_expectations:
            ev = parse_line(
                "2026-12-20T02:02:00.000Z +00000ms [ax] turnId=imgsel1 obsSeq=1 "
                f"image_export result={'ok' if mode in ('db_row', 'db_conv_idx') else 'miss'} "
                f"selection={mode} cards=2 dbTotal=3 targetIdx=1 minIdx=0 ms=42",
                1,
            )
            translated = translate_event(ev, False) if ev else ""
            check(
                ev is not None
                and label in translated
                and f"（{mode}）" in translated
                and "AX 卡片 2" in translated
                and "DB 总图 3" in translated
                and "目标索引 1" in translated
                and "最小索引 0" in translated,
                f"image_export selection={mode} translated",
            )
        layered_cancel_turn = analyze_turn(
            layered_cancel_path, "cancel1", t3_logs=False
        )
        check(
            layered_cancel_turn["because"] == "permission"
            and layered_cancel_turn["stop_reason"] == "cancelled"
            and layered_cancel_turn["presenter_drops"] == 0
            and layered_cancel_turn["status_chunks"] == 0,
            "layered cancel because=permission feeds turn status",
        )

        real_turn = analyze_turn(real_path, "real", show_titles=False, t3_logs=False)
        check(real_turn["isTestTraffic"] is False, "real traffic classification")
        check(
            real_turn["turn_id"] == "layered1"
            and real_turn["layers"] == ["acp", "ax", "db", "engine", "presenter"]
            and real_turn["obs_count"] == 6
            and real_turn["thought_chunks"] == 1
            and real_turn["status_chunks"] == 0
            and real_turn["answer_chunks"] == 1
            and real_turn["presenter_drops"] == 1
            and real_turn["suppressed_status_drops"] == 1
            and real_turn["remy_lines"] == 2
            and real_turn["ax_observe_count"] == 1
            and len(real_turn["phase_changes"]) == 1
            and len(real_turn["permission_results"]) == 1,
            f"layered TurnLog metrics: layers={real_turn['layers']} obs={real_turn['obs_count']} "
            f"status={real_turn['status_chunks']} drops={real_turn['presenter_drops']}",
        )
        check(
            real_turn["phase_changes"][0]["from"] == "waiting"
            and real_turn["phase_changes"][0]["to"] == "streaming"
            and real_turn["phase_changes"][0]["reason"] == "first_chunk"
            and real_turn["permission_results"][0]["decision"] == "allow",
            "layered phase_change and permission_res collected",
        )
        check(real_turn["read"]["act_progression"] == "1 → 3 → 4 → 5", "act progression")
        check("f37" in real_turn["read"]["undecoded_fields"], "undecoded f37 in read model")
        check(
            any(
                entry["type"] == "heartbeat"
                and entry["count"] == 2
                and entry.get("layer") == "db"
                and entry.get("obs_seq") == 1
                for entry in real_turn["timeline"]
            ),
            "db_change heartbeat folding carries layer/obsSeq",
        )
        check(
            any("持续轮询等待" in e.get("summary", "") for e in real_turn["timeline"]),
            "heartbeat Chinese summary",
        )
        check(
            real_turn["maxSilentGapMs"] >= 20000 and real_turn["maxSilentGapActIncreased"],
            "silent gap + act increase",
        )
        check(
            [p["label"] for p in real_turn["phases"]]
            == ["发送提示词到 Gemini", "等待首个响应", "思考与内部工具执行", "流式正文输出", "收尾与完成确认"],
            "phase labels",
        )
        check(
            sum(p["duration_ms"] for p in real_turn["phases"]) == real_turn["elapsed_ms"],
            "phase waterfall sum",
        )
        check(
            real_turn["dropped"]
            and any("静默工具活动窗口" in x for x in real_turn["dropped"])
            and any("呈现器丢弃 1 个块" in x for x in real_turn["dropped"]),
            "dropped silent window and presenter drop",
        )
        check(
            any(d["severity"] == "warn" and "发送" in d["title"] for d in real_turn["diagnostics"]),
            "slow send diagnostic",
        )
        check(
            any(d["severity"] == "warn" and "静默" in d["title"] for d in real_turn["diagnostics"]),
            "silent gap diagnostic",
        )
        check(
            any(d["severity"] == "warn" and "未解码" in d["title"] for d in real_turn["diagnostics"]),
            "undecoded diagnostic",
        )
        check(
            any(d["severity"] == "warn" and "截断" in d["title"] for d in real_turn["diagnostics"]),
            "truncation diagnostic",
        )
        check(
            any(d["severity"] == "info" and "重排" in d["title"] for d in real_turn["diagnostics"]),
            "reflow diagnostic",
        )
        check(
            any(
                d["title"] == "呈现器丢弃了 1 个块"
                for d in real_turn["diagnostics"]
            )
            and any(
                d["title"] == "已抑制 1 条 f31 状态进度"
                and "f31" in d["detail"]
                for d in real_turn["diagnostics"]
            ),
            "layered diagnostics surface unexpected drops and f31 suppression",
        )
        check(
            not any(
                "AX 回退" in d["title"] or "轻量 AX" in d["title"]
                for d in real_turn["diagnostics"]
            ),
            "no AX fallback or lightweight AX diagnostics",
        )
        check("alert(1)" not in real_turn["raw_lines"][-4], "default title redaction in raw lines")
        check(
            any("33 字" in entry.get("summary", "") for entry in real_turn["timeline"]),
            "default titleLen summary without plaintext",
        )

        revealed = analyze_turn(real_path, "real", show_titles=True, t3_logs=False)
        check("titleLen=33" in revealed["raw_lines"][-4], "opt-in title reveal keeps titleLen metadata")
        check(
            any("33 字" in entry.get("summary", "") for entry in revealed["timeline"]),
            "opt-in title reveal in summary shows titleLen",
        )

        test_turn = analyze_turn(test_path, "test", show_titles=False, t3_logs=False)
        check(test_turn["isTestTraffic"] is True, "chat- test classification")
        check(
            test_turn["layers"] == ["acp", "db", "engine", "presenter"]
            and test_turn["thought_chunks"] == 0
            and test_turn["status_chunks"] == 0
            and test_turn["answer_chunks"] == 1,
            "test traffic layered metrics",
        )
        active_turn = analyze_turn(active_path, "active", show_titles=False, t3_logs=False)
        check(active_turn["in_progress"] is True, "in-progress detection")
        check(
            any(d["severity"] == "info" and "进行中" in d["title"] for d in active_turn["diagnostics"]),
            "in-progress diagnostic",
        )

        layered_turn = analyze_turn(
            real_path, "real", show_titles=False, t3_logs=False
        )
        import contextlib
        import io

        layered_cli = io.StringIO()
        with contextlib.redirect_stdout(layered_cli):
            print_turn_report(layered_turn)
        layered_cli_text = layered_cli.getvalue()
        check(
            "[presenter]" in layered_cli_text
            and "obs#6" in layered_cli_text
            and "阶段切换" in layered_cli_text
            and "状态块 0 块" in layered_cli_text
            and "f31 状态抑制 1 条" in layered_cli_text
            and "工具调用 0 个" in layered_cli_text
            and "图片 0 张 / 0 块" in layered_cli_text
            and "因果链" in layered_cli_text
            and "[db] → [engine] → [presenter] → [acp]" in layered_cli_text,
            "print_turn_report shows layers, obsSeq, causal chain, phase transitions, status chunks",
        )
        layered_turn_html = render_report_html(layered_turn)
        check(
            "[presenter]" in layered_turn_html
            and "obs#6" in layered_turn_html
            and "状态进度块 (f31)" in layered_turn_html
            and "呈现器丢弃（非预期）" in layered_turn_html
            and "f31 状态抑制" in layered_turn_html
            and "tool_call / tool_call_update" in layered_turn_html
            and "生成图片" in layered_turn_html
            and "Remy 状态行" in layered_turn_html
            and "因果链" in layered_turn_html,
            "render_report_html shows layered badges, causal chain, status chunks, drops and Remy lines",
        )
        check(
            "轻量 AX" not in layered_turn_html
            and "tailHoldback" not in layered_turn_html
            and "replySourceMode" not in layered_turn_html,
            "render_report_html has no legacy AX/reply-source labels",
        )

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
        check(parsed_json["id"] == "20261220-090908-493-layered1", "CLI --json latest selection")
        check(parsed_json["maxSilentGapMs"] >= 20000, "CLI --json content")

        trace_dir = log_dir / "traces"
        trace_dir.mkdir(parents=True)

        def write_trace(name: str, events: list[dict[str, Any]], trailing: str = "") -> Path:
            path = trace_dir / name
            text = "\n".join(json.dumps(ev, ensure_ascii=False) for ev in events)
            if trailing:
                text += "\n" + trailing
            path.write_text(text + "\n", encoding="utf-8")
            return path

        from datetime import timedelta

        def make_stamp(base: datetime, elapsed_ms: int) -> str:
            return (
                (base + timedelta(milliseconds=elapsed_ms))
                .isoformat(timespec="milliseconds")
                .replace("+00:00", "Z")
            )

        def obs_event(
            base: datetime,
            turn_id: str,
            seq: int,
            elapsed_ms: int,
            *,
            answer: str = "",
            answer_kind: str = "initial",
            thoughts: list[str] | None = None,
            thought_kind: str = "initial",
            completion_signal: str = "complete",
            activity: int = 1,
            operations: int = 1,
            f21: int = 0,
            remy: list[str] | None = None,
            goal: str = "running",
            delivery: str = "delivered(index:2)",
            stop_visible: bool = True,
            elicitations: bool = False,
            browser_wait: bool = False,
            remy_complete: bool = False,
            tool_calls: int = 0,
            generated_images: int = 0,
        ) -> dict[str, Any]:
            thoughts = thoughts or []
            remy = remy or []
            return {
                "v": 1,
                "type": "observation_change",
                "ts": make_stamp(base, elapsed_ms),
                "elapsedMs": elapsed_ms,
                "turnId": turn_id,
                "seq": seq,
                "obsSeq": seq,
                "source": "db",
                "stopVisible": stop_visible,
                "waitingForInput": False,
                "approvalTitle": None,
                "answer": answer,
                "answerLen": len(answer),
                "answerChangeKind": answer_kind,
                "thoughts": thoughts,
                "thoughtText": "\n\n".join(thoughts),
                "thoughtChangeKind": thought_kind,
                "completionSignal": completion_signal,
                "deliveryStatus": delivery,
                "wasStopped": False,
                "abortReason": "",
                "activityBlockCount": activity,
                "operationCount": operations,
                "hasToolConsentBlock": False,
                "hasTaskArtifacts": False,
                "rowCount": 1,
                "latestRowPK": 300,
                "unknownVarints": [],
                "thoughtField21Count": f21,
                "remyStatusLines": remy,
                "remyStatusCount": len(remy),
                "toolCallCount": tool_calls,
                "generatedImageCount": generated_images,
                "goalStatus": goal,
                "hasElicitationsBlock": elicitations,
                "browserWaitingForUser": browser_wait,
                "remyTaskComplete": remy_complete,
            }

        def trace_begin(base: datetime, turn_id: str, *, preview: str = "测试提示词", client: str = "t3") -> dict[str, Any]:
            return {
                "v": 1,
                "type": "turn_begin",
                "ts": make_stamp(base, 0),
                "elapsedMs": 0,
                "turnId": turn_id,
                "sessionId": f"sess_{turn_id}",
                "chatUUID": f"c_{turn_id}",
                "promptLen": len(preview),
                "promptPreview": preview,
                "traceTrigger": "file",
                "obsSeq": 0,
                "clientAdapter": client,
            }

        def trace_end(
            base: datetime,
            turn_id: str,
            elapsed_ms: int,
            *,
            db_answer: str,
            client_answer: str,
            db_thoughts: list[str],
            client_thoughts: str,
            thought_chunks: int,
            answer_chunks: int,
            reflow_count: int = 0,
            completion_signal: str = "complete",
            activity: int = 1,
            operations: int = 1,
            drift: bool | None = None,
            status_chunks: int = 0,
            drops: int = 0,
            final_status: str = "",
            remy: list[str] | None = None,
            goal: str = "done",
            elicitations: bool = False,
            browser_wait: bool = False,
            remy_complete: bool = False,
            tool_calls: int = 0,
            tool_call_chunks: int = 0,
            db_images: int = 0,
            emitted_images: int = 0,
            image_chunks: int = 0,
        ) -> dict[str, Any]:
            end: dict[str, Any] = {
                "v": 1,
                "type": "turn_end",
                "ts": make_stamp(base, elapsed_ms),
                "elapsedMs": elapsed_ms,
                "turnId": turn_id,
                "stopReason": "end_turn",
                "because": "db-complete",
                "finalDbAnswer": db_answer,
                "finalClientAnswer": client_answer,
                "answerExactMatch": db_answer == client_answer,
                "finalDbThoughts": db_thoughts,
                "finalClientThoughts": client_thoughts,
                "thoughtChunkCount": thought_chunks,
                "answerChunkCount": answer_chunks,
                "reflowCount": reflow_count,
                "finalCompletionSignal": completion_signal,
                "finalDeliveryStatus": "delivered(index:2)",
                "finalWasStopped": False,
                "finalActivityBlockCount": activity,
                "finalOperationCount": operations,
                "finalRemyStatusLines": remy or [],
                "finalClientStatus": final_status,
                "statusChunkCount": status_chunks,
                "presenterDropCount": drops,
                "toolCallCount": tool_calls,
                "toolCallChunkCount": tool_call_chunks,
                "dbImageCount": db_images,
                "emittedImageCount": emitted_images,
                "imageChunkCount": image_chunks,
                "finalGoalStatus": goal,
                "finalHasElicitationsBlock": elicitations,
                "finalBrowserWaitingForUser": browser_wait,
                "finalRemyTaskComplete": remy_complete,
            }
            if drift is not None:
                end["thoughtOrderDrift"] = drift
            return end

        real_base = datetime(2026, 12, 20, 9, 9, 8, 493000, tzinfo=timezone.utc)
        real_events = [
            trace_begin(real_base, "layered1"),
            obs_event(
                real_base, "layered1", 1, 100,
                answer="Answer",
                thoughts=["Thought A", "Thought B"],
                completion_signal="complete",
                activity=1,
                operations=1,
                f21=2,
                remy=["正在检索", "整理结果"],
                goal="running",
                tool_calls=1,
                generated_images=1,
            ),
            {
                "v": 1, "type": "engine_event", "ts": make_stamp(real_base, 150),
                "elapsedMs": 150, "turnId": "layered1", "obsSeq": 1,
                "event": "phase_change", "fromPhase": "waiting", "toPhase": "streaming",
                "phase": "streaming", "reason": "first_chunk",
            },
            {
                "v": 1, "type": "presenter_decision", "ts": make_stamp(real_base, 160),
                "elapsedMs": 160, "turnId": "layered1", "seq": 1, "obsSeq": 1,
                "client": "t3", "stream": "thought", "action": "emit", "reason": "emit",
                "source": "f21", "messageId": "thought-t1-layered1-1", "text": "Thought A",
                "textLen": 9, "cumulativeLen": 9, "reflowed": False,
            },
            {
                "v": 1, "type": "presenter_decision", "ts": make_stamp(real_base, 170),
                "elapsedMs": 170, "turnId": "layered1", "seq": 2, "obsSeq": 1,
                "client": "t3", "stream": "status", "action": "drop",
                "reason": "suppressed_f31_status",
                "source": "f31", "messageId": "thought-t1-layered1-3",
                "text": "Searching", "textLen": 9,
                "cumulativeLen": 0, "reflowed": False,
            },
            {
                "v": 1, "type": "presenter_decision", "ts": make_stamp(real_base, 180),
                "elapsedMs": 180, "turnId": "layered1", "seq": 3, "obsSeq": 1,
                "client": "t3", "stream": "thought", "action": "drop",
                "reason": "late_thought_after_answer", "source": "f21",
                "messageId": "thought-t1-layered1-1", "text": "late", "textLen": 4,
                "cumulativeLen": 18, "reflowed": False,
            },
            {
                "v": 1, "type": "presenter_decision", "ts": make_stamp(real_base, 190),
                "elapsedMs": 190, "turnId": "layered1", "seq": 4, "obsSeq": 1,
                "client": "t3", "stream": "toolCall", "action": "emit",
                "reason": "tool_call", "source": "f31_tool",
                "messageId": "call_01_search", "text": "",
                "textLen": 12, "cumulativeLen": 0, "reflowed": False,
            },
            {
                "v": 1, "type": "presenter_decision", "ts": make_stamp(real_base, 195),
                "elapsedMs": 195, "turnId": "layered1", "seq": 5, "obsSeq": 1,
                "client": "t3", "stream": "toolCall", "action": "emit",
                "reason": "tool_call_update", "source": "f31_tool",
                "messageId": "call_01_search", "text": "",
                "textLen": 12, "cumulativeLen": 0, "reflowed": False,
            },
            {
                "v": 1, "type": "presenter_decision", "ts": make_stamp(real_base, 198),
                "elapsedMs": 198, "turnId": "layered1", "seq": 6, "obsSeq": 1,
                "client": "t3", "stream": "image", "action": "emit",
                "reason": "markdown_file", "source": "image",
                "messageId": "msg-1", "text": "",
                "textLen": 42, "cumulativeLen": 48, "reflowed": False,
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(real_base, 1100),
                "elapsedMs": 1100, "turnId": "layered1", "seq": 1,
                "kind": "agent_thought_chunk", "text": "Thought A",
                "deltaLen": 9, "cumulativeLen": 9, "reflowed": False,
                "obsSeq": 1, "messageId": "thought-t1-layered1-1", "source": "f21",
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(real_base, 1110),
                "elapsedMs": 1110, "turnId": "layered1", "seq": 2,
                "kind": "agent_thought_chunk", "text": "Thought B",
                "deltaLen": 9, "cumulativeLen": 18, "reflowed": False,
                "obsSeq": 1, "messageId": "thought-t1-layered1-2", "source": "f21",
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(real_base, 1120),
                "elapsedMs": 1120, "turnId": "layered1", "seq": 3,
                "kind": "tool_call", "text": "",
                "deltaLen": 0, "cumulativeLen": 0, "reflowed": False,
                "obsSeq": 1, "messageId": None, "source": "f31_tool",
                "toolCallId": "call_01_search", "toolKind": "search",
                "status": "in_progress", "toolCallChunkCount": 1,
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(real_base, 1125),
                "elapsedMs": 1125, "turnId": "layered1", "seq": 4,
                "kind": "tool_call_update", "text": "",
                "deltaLen": 0, "cumulativeLen": 0, "reflowed": False,
                "obsSeq": 1, "messageId": None, "source": "f31_tool",
                "toolCallId": "call_01_search", "toolKind": "search",
                "status": "completed", "toolCallChunkCount": 2,
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(real_base, 1128),
                "elapsedMs": 1128, "turnId": "layered1", "seq": 5,
                "kind": "agent_message_chunk", "text": "",
                "deltaLen": 42, "cumulativeLen": 0, "reflowed": False,
                "obsSeq": 1, "messageId": None, "source": "image",
                "mimeType": "image/png", "byteSize": 2048,
                "imageKey": "abcdef0123456789",
                "renderMode": "markdown_file", "imageChunkCount": 1,
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(real_base, 1130),
                "elapsedMs": 1130, "turnId": "layered1", "seq": 6,
                "kind": "agent_message_chunk", "text": "Answer",
                "deltaLen": 6, "cumulativeLen": 6, "reflowed": False,
                "obsSeq": 1, "messageId": "msg-1", "source": None,
            },
            {
                "v": 1, "type": "engine_event", "ts": make_stamp(real_base, 1200),
                "elapsedMs": 1200, "turnId": "layered1", "obsSeq": 1,
                "event": "flush", "emittedLen": 6, "authoritativeLen": 6,
                "heldChars": 0, "reflowed": False, "flushedChars": 6,
            },
            {
                "v": 1, "type": "engine_event", "ts": make_stamp(real_base, 1250),
                "elapsedMs": 1250, "turnId": "layered1", "obsSeq": 1,
                "event": "finish", "phase": "finish", "emittedLen": 6,
                "authoritativeLen": 6,
            },
            {
                "v": 1, "type": "engine_event", "ts": make_stamp(real_base, 1270),
                "elapsedMs": 1270, "turnId": "layered1", "obsSeq": 1,
                "event": "phase_change", "fromPhase": "finish",
                "toPhase": "complete", "phase": "complete",
                "reason": "db-complete",
            },
            {
                "v": 1, "type": "engine_event", "ts": make_stamp(real_base, 1280),
                "elapsedMs": 1280, "turnId": "layered1", "obsSeq": 1,
                "event": "turn_ended", "phase": "complete",
                "reason": "db-complete",
            },
            trace_end(
                real_base, "layered1", 1300,
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Thought A", "Thought B"],
                client_thoughts="Thought A\n\nThought B",
                thought_chunks=2,
                answer_chunks=1,
                reflow_count=0,
                completion_signal="complete",
                activity=1,
                operations=1,
                drift=False,
                status_chunks=0,
                drops=2,
                tool_calls=1,
                tool_call_chunks=2,
                db_images=1,
                emitted_images=1,
                image_chunks=1,
                remy=["正在检索", "整理结果"],
                goal="done",
                remy_complete=True,
            ),
        ]
        real_trace_path = write_trace(
            "20261220-090908-493-layered1.jsonl", real_events, trailing="{broken json"
        )
        (log_dir / "last-trace.jsonl").write_text(
            "\n".join(json.dumps(ev, ensure_ascii=False) for ev in real_events) + "\n",
            encoding="utf-8",
        )

        # --- Clean TurnTrace: exact match + f21/f31 separation + layered schema ---
        real_trace = analyze_trace(
            real_trace_path,
            "20261220-090908-493-layered1",
            log_dir=log_dir,
            trace_dir=trace_dir,
        )
        check(real_trace["skipped_lines"] == 1, "trace JSONL malformed trailing line skipped")
        check(real_trace["event_count"] == len(real_events), "trace JSONL event count")
        check(real_trace["comparison"]["answer_exact_match"] is True, "trace exact match")
        check(
            all(op["op"] == "equal" for op in real_trace["comparison"]["answer_diff_ops"]),
            "trace exact match diff ops all equal",
        )
        check(
            real_trace["comparison"]["thoughts_comparison"]["exact_match"] is True,
            "trace thoughts comparison structure",
        )
        check(
            compute_text_tail_diff("abc", "abXc")["kind"] == "rewrite",
            "trace tail diff detects rewrite",
        )
        check(
            any(op["op"] == "replace" for op in build_diff_ops("abc", "aXc")),
            "trace diff ops include replace for rewrite",
        )
        check(
            [frame["type"] for frame in real_trace["frames"]][0] == "observation_change"
            and real_trace["frames"][-1]["type"] == "turn_end",
            "trace chronological frames",
        )
        check(
            any(
                frame["type"] == "engine_event" and frame["gap_ms"] == 1250 - 1200
                for frame in real_trace["frames"]
            ),
            "trace inter-event gap ms",
        )
        check(
            real_trace["acp_sends"][0]["latency_ms"] == 1000,
            "trace acp send latency from obsSeq",
        )
        check(real_trace["summary"]["observation_count"] == 1, "trace observation count")
        check(real_trace["summary"]["acp_send_count"] == 6, "trace acp send count")
        check(real_trace["anomalies"] == [], f"trace clean exact trace has no anomalies: {real_trace['anomalies']}")
        check(
            real_trace["acp_sends"][5]["client_answer_after"] == "Answer"
            and real_trace["acp_sends"][1]["client_thoughts_after"] == "Thought A\n\nThought B"
            and real_trace["acp_sends"][2]["is_tool"] is True
            and real_trace["acp_sends"][2]["tool_call_id"] == "call_01_search"
            and real_trace["acp_sends"][2]["status"] == "in_progress"
            and real_trace["acp_sends"][3]["status"] == "completed"
            and real_trace["acp_sends"][4]["is_image"] is True
            and real_trace["acp_sends"][4]["image_key"] == "abcdef0123456789"
            and real_trace["acp_sends"][4]["render_mode"] == "markdown_file"
            and real_trace["acp_sends"][4]["client_answer_after"] == ""
            and real_trace["acp_sends"][5]["client_answer_after"] == "Answer",
            "trace running client-assembled text separates f21 thoughts, tools and images",
        )
        check(
            real_trace["acp_sends"][0]["message_id"] == "thought-t1-layered1-1"
            and real_trace["acp_sends"][0]["source"] == "f21"
            and real_trace["acp_sends"][2]["source"] == "f31_tool"
            and real_trace["acp_sends"][4]["source"] == "image"
            and real_trace["acp_sends"][5]["source"] is None,
            "trace parses acp_send messageId and source",
        )
        check(
            real_trace["comparison"]["thought_field21_count"] == 2
            and real_trace["summary"]["thought_field21_count"] == 2
            and read_trace_meta(real_trace_path)["thought_field21_count"] == 2,
            "trace parses observation thoughtField21Count",
        )
        check(
            real_trace["comparison"]["thought_order_drift"] is False
            and real_trace["comparison"]["thoughts_glued"] is False
            and read_trace_meta(real_trace_path)["thought_order_drift"] is False,
            "clean trace reports no thought order drift or gluing",
        )
        real_export = render_trace_report_html(real_trace)
        check(
            "f21=2" in real_export
            and "id:thought-t1-layered1-1" in real_export
            and "toolCallId call_01_search" in real_export
            and "imageKey abcdef0123456789" in real_export
            and "suppressed_f31_status" in real_export
            and "ℹ️ 抑制（预期）" in real_export
            and "因果链" in real_export
            and "⚙️ 引擎事件" in real_export
            and "呈现器决策" in real_export
            and "⛔ 丢弃" in real_export
            and "late_thought_after_answer" in real_export
            and "回合结束" in real_export
            and "Remy 状态 2 行" in real_export,
            "trace HTML export shows f21 thoughts, tool/image metadata, suppressed f31, causal chain and Remy",
        )
        check(
            "轻量 AX" not in real_export
            and "replySourceMode" not in real_export
            and "lightweightAX" not in real_export
            and "tailHoldback" not in real_export,
            "trace HTML export has no legacy AX/reply-source fields",
        )
        check(
            real_trace["turn_log"]
            and real_trace["turn_log"]["file_name"] == real_path.name,
            "trace correlates matching TurnLog by turnId",
        )
        check("file_path" not in json.dumps(real_trace, ensure_ascii=False), "trace JSON omits file_path")
        check(
            real_trace["started_at"] == "2026-12-20T09:09:08.493Z"
            and real_trace["ended_at"].endswith("Z"),
            "trace started_at/ended_at are UTC ISO ending with Z",
        )
        check(
            all(frame["ts"].endswith("Z") for frame in real_trace["frames"])
            and all(obs["ts"].endswith("Z") for obs in real_trace["observations"]),
            "trace frame and observation ts end with Z",
        )
        lt_summary = real_trace["summary"]
        lt_comparison = real_trace["comparison"]
        check(
            lt_summary["client_adapter"] == "t3"
            and lt_summary["status_chunk_count"] == 0
            and lt_summary["statusChunkCount"] == 0
            and lt_summary["suppressed_status_drop_count"] == 1
            and lt_summary["presenter_drop_count"] == 1
            and lt_summary["presenterDrops"] == 1
            and lt_summary["tool_call_count"] == 1
            and lt_summary["tool_call_chunk_count"] == 2
            and lt_summary["db_image_count"] == 1
            and lt_summary["emitted_image_count"] == 1
            and lt_summary["image_chunk_count"] == 1
            and lt_summary["final_client_status"] == ""
            and lt_summary["finalClientStatus"] == ""
            and lt_summary["final_remy_status_lines"] == 2
            and lt_summary["finalRemyStatusLines"] == 2
            and lt_summary["final_goal_status"] == "done"
            and lt_summary["engine_event_count"] == 5
            and len(lt_summary["engineEvents"]) == 5
            and lt_summary["presenter_decision_count"] == 6
            and len(lt_summary["presenterDecisions"]) == 6,
            "layered trace summary exposes new schema fields",
        )
        check(
            lt_comparison["answer_exact_match"] is True
            and lt_comparison["db_answer"] == "Answer"
            and lt_comparison["client_answer"] == "Answer"
            and lt_comparison["thoughts_exact_match"] is True
            and lt_comparison["thought_order_drift"] is False
            and lt_comparison["thoughts_glued"] is False
            and lt_comparison["post_answer_thought"] is False
            and lt_comparison["status_chunk_count"] == 0
            and lt_comparison["suppressed_status_drop_count"] == 1
            and lt_comparison["presenter_drop_count"] == 1
            and lt_comparison["tool_call_count"] == 1
            and lt_comparison["tool_call_chunk_count"] == 2
            and lt_comparison["db_image_count"] == 1
            and lt_comparison["emitted_image_count"] == 1
            and lt_comparison["image_chunk_count"] == 1
            and lt_comparison["final_remy_status_lines"] == 2
            and lt_comparison["final_remy_task_complete"] is True
            and lt_comparison["engine_event_count"] == 5
            and lt_comparison["presenter_decision_count"] == 6,
            "layered trace comparison exposes f21-only thoughts, tool/image and suppressed/drop counts",
        )
        check(
            real_trace["turn_begin"]
            and "replySourceMode" not in real_trace["turn_begin"]
            and real_trace["turn_begin"].get("obsSeq") == 0
            and real_trace["turn_begin"].get("clientAdapter") == "t3",
            "turn_begin has clean obsSeq/clientAdapter and no replySourceMode",
        )
        check(
            all(
                "lightweightAX" not in obs["data"]
                and obs["data"].get("obsSeq") == 1
                and obs["data"].get("remyStatusCount") == 2
                and obs["data"].get("goalStatus") == "running"
                and obs["data"].get("browserWaitingForUser") is False
                for obs in real_trace["observations"]
            ),
            "observation_change has clean obsSeq/remy/goal fields and no lightweightAX",
        )
        real_steps = real_trace["paired_steps"]
        check(
            [step["kind"] for step in real_steps]
            == [
                "db_change",
                "engine_event",
                "engine_event",
                "engine_event",
                "engine_event",
                "engine_event",
                "turn_end",
            ],
            f"paired_steps groups db_change, engine events and turn_end: {[s['kind'] for s in real_steps]}",
        )
        check(
            real_steps[0]["seq"] == 1
            and len(real_steps[0]["sends"]) == 6
            and len(real_steps[0]["presenter_decisions"]) == 6
            and real_steps[0]["has_drop"] is True
            and real_steps[0]["has_expected_drop"] is True
            and {d["action"] for d in real_steps[0]["presenter_decisions"]} == {"emit", "drop"}
            and {s["kind"] for s in real_steps[0]["sends"]}
            == {"agent_thought_chunk", "agent_message_chunk", "tool_call", "tool_call_update"},
            "paired_steps attaches presenter decisions and obsSeq-matching sends",
        )
        check(
            any(step["kind"] == "engine_event" and step.get("engine_event") for step in real_steps)
            and any(
                step["kind"] == "engine_event"
                and step["engine_event"].get("event") == "phase_change"
                and (step["engine_event"].get("data") or {}).get("fromPhase") == "waiting"
                and (step["engine_event"].get("data") or {}).get("toPhase") == "streaming"
                for step in real_steps
            )
            and real_steps[-1]["turn_end"] is not None,
            "paired_steps exposes engine_event details and turn_end",
        )
        check(
            any(
                item["event"] == "phase_change"
                and item["from_phase"] == "waiting"
                for item in real_trace["engine_events"]
            )
            and any(
                item["event"] == "phase_change"
                and item["to_phase"] == "complete"
                for item in real_trace["engine_events"]
            )
            and any(
                item["event"] == "turn_ended"
                for item in real_trace["engine_events"]
            )
            and any(
                item["action"] == "drop"
                and item["reason"] == "suppressed_f31_status"
                and item["expected_drop"] is True
                for item in real_trace["presenter_decisions"]
            ),
            "layered trace exposes engine_events and presenter_decisions details",
        )
        check(
            any(
                frame["type"] == "presenter_decision"
                and frame["action"] == "drop"
                and frame["reason"] == "late_thought_after_answer"
                for frame in real_trace["frames"]
            ),
            "layered trace frames include presenter_decision drop",
        )
        check(
            not any(
                frame["type"] == "presenter_decision"
                and frame["reason"] == "suppressed_f31_status"
                and frame["is_diff"] is True
                for frame in real_trace["frames"]
            ),
            "suppressed_f31_status frame is not flagged as anomaly",
        )
        lt_meta = read_trace_meta(real_trace_path)
        check(
            lt_meta["client_adapter"] == "t3"
            and lt_meta["status_chunk_count"] == 0
            and lt_meta["suppressed_status_drop_count"] == 1
            and lt_meta["presenter_drop_count"] == 2
            and lt_meta["unexpected_drop_count"] == 1
            and lt_meta["tool_call_count"] == 1
            and lt_meta["tool_call_chunk_count"] == 2
            and lt_meta["db_image_count"] == 1
            and lt_meta["emitted_image_count"] == 1
            and lt_meta["image_chunk_count"] == 1
            and lt_meta["final_remy_status_lines"] == 2
            and lt_meta["final_goal_status"] == "done"
            and lt_meta["engine_event_count"] == 5
            and lt_meta["presenter_decision_count"] == 6,
            "read_trace_meta exposes layered trace metadata",
        )
        lt_cli = io.StringIO()
        with contextlib.redirect_stdout(lt_cli):
            print_trace_report(real_trace)
        lt_cli_text = lt_cli.getvalue()
        check(
            "客户端适配 : t3" in lt_cli_text
            and "⚙️ 引擎事件" in lt_cli_text
            and "⛔ 呈现器丢弃" in lt_cli_text
            and "状态 0" in lt_cli_text
            and "工具 1（2 次）" in lt_cli_text
            and "图片 1/1 张" in lt_cli_text
            and "呈现器丢弃 1 次" in lt_cli_text
            and "f31 状态抑制 1 条" in lt_cli_text
            and "因果链" in lt_cli_text
            and "零重排校验 : ✅ 零重排" in lt_cli_text,
            "print_trace_report shows adapter, engine events, drops, status counts and zero-reflow check",
        )
        check(
            real_trace["comparison"]["unreleased_held_tail"] == "",
            "released holdback tail is not flagged as unreleased",
        )

        # --- In-progress trace (no turn_end) ---
        progress_base = datetime(2026, 12, 20, 12, 0, 0, tzinfo=timezone.utc)
        progress_path = write_trace(
            "20261220-120000-000-progress1.jsonl",
            [
                trace_begin(progress_base, "progress1", preview="进行中"),
                obs_event(
                    progress_base, "progress1", 1, 1000,
                    answer="流式", thoughts=["思考"],
                    completion_signal="streaming", activity=1, operations=1, f21=1,
                ),
                {
                    "v": 1, "type": "diff_decision", "ts": make_stamp(progress_base, 1100),
                    "elapsedMs": 1100, "turnId": "progress1", "stream": "answer",
                    "kind": "holdback", "emittedLen": 0, "authoritativeLen": 2,
                    "heldTail": "流式", "delta": "", "note": "", "obsSeq": 1,
                },
            ],
        )
        progress_trace = analyze_trace(
            progress_path, "20261220-120000-000-progress1", log_dir=log_dir, trace_dir=trace_dir
        )
        check(
            progress_trace["comparison"]["final"] is False
            and progress_trace["comparison"]["answer_exact_match"] is None,
            "in-progress trace comparison",
        )
        check(
            not any(
                item["code"] == "holdback_unreleased"
                for item in progress_trace["anomalies"]
            ),
            "in-progress holdback not flagged unreleased",
        )
        check(
            progress_trace["comparison"]["unreleased_held_tail"] == "流式",
            "in-progress holdback exposes unreleased held tail",
        )
        progress_meta = read_trace_meta(progress_path)
        check(
            progress_meta["has_turn_end"] is False
            and progress_meta["db_answer_len"] == 2
            and progress_meta["final_remy_status_lines"] == 0,
            "in-progress trace meta assembles observation state",
        )

        # --- Mismatch / anomaly detection trace ---
        mismatch_base = datetime(2026, 12, 20, 10, 0, 0, tzinfo=timezone.utc)
        mismatch_events = [
            trace_begin(mismatch_base, "mismatch1", preview="不一致测试"),
            obs_event(
                mismatch_base, "mismatch1", 1, 100,
                answer="CD", thoughts=["旧思考"],
                completion_signal="streaming", activity=1, operations=1, f21=1,
            ),
            {
                "v": 1, "type": "diff_decision", "ts": make_stamp(mismatch_base, 150),
                "elapsedMs": 150, "turnId": "mismatch1", "stream": "answer",
                "kind": "holdback", "emittedLen": 0, "authoritativeLen": 4,
                "heldTail": "世界", "delta": "", "note": "", "obsSeq": 1,
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(mismatch_base, 300),
                "elapsedMs": 300, "turnId": "mismatch1", "seq": 1,
                "kind": "agent_thought_chunk", "text": "旧思考",
                "deltaLen": 3, "cumulativeLen": 3, "reflowed": False,
                "obsSeq": 1, "messageId": "thought-1", "source": "f21",
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(mismatch_base, 320),
                "elapsedMs": 320, "turnId": "mismatch1", "seq": 2,
                "kind": "agent_message_chunk", "text": "AB",
                "deltaLen": 2, "cumulativeLen": 2, "reflowed": False,
                "obsSeq": 1, "messageId": "msg-1", "source": None,
            },
            obs_event(
                mismatch_base, "mismatch1", 2, 700,
                answer="ABCD", answer_kind="append", thoughts=["旧思考"],
                thought_kind="unchanged", completion_signal="streaming",
                activity=2, operations=2, f21=1,
            ),
            obs_event(
                mismatch_base, "mismatch1", 3, 2500,
                answer="ABCD", answer_kind="unchanged", thoughts=["重写思考"],
                thought_kind="rewrite", completion_signal="complete",
                activity=4, operations=4, f21=1,
            ),
            trace_end(
                mismatch_base, "mismatch1", 8000,
                db_answer="ABCD",
                client_answer="AB",
                db_thoughts=["重写思考"],
                client_thoughts="旧思考",
                thought_chunks=1,
                answer_chunks=1,
                reflow_count=0,
                completion_signal="complete",
                activity=4,
                operations=4,
                drift=False,
            ),
        ]
        mismatch_path = write_trace("20261220-100000-000-mismatch1.jsonl", mismatch_events)
        mismatch_trace = analyze_trace(
            mismatch_path, "20261220-100000-000-mismatch1", log_dir=log_dir, trace_dir=trace_dir
        )
        check(
            mismatch_trace["comparison"]["answer_exact_match"] is False,
            "trace mismatch exact flag false",
        )
        check(
            any(op["op"] in ("delete", "replace") for op in mismatch_trace["comparison"]["answer_diff_ops"]),
            "trace mismatch diff ops include deletion",
        )
        mismatch_titles = [item["title"] for item in mismatch_trace["anomalies"]]
        check("正文不一致" in mismatch_titles, "anomaly answer mismatch")
        check(
            any("DB 读到 4 字，但发给 T3 拼出 2 字" in item["detail"] for item in mismatch_trace["anomalies"]),
            "anomaly answer mismatch Chinese detail",
        )
        check(
            any("尾部扣留" in title for title in mismatch_titles),
            "anomaly holdback unreleased",
        )
        check("思考摘要发生重写/回退" in mismatch_titles, "anomaly thought rewrite/shrink")
        check(
            any("活动块/操作数增长" in title for title in mismatch_titles),
            "anomaly activity growth without send",
        )
        check(
            "completionSignal 已完成但仍等待很久" in mismatch_titles,
            "anomaly completion signal slow end",
        )
        check(
            "completionSignal 已完成但过早结束" in mismatch_titles,
            "anomaly completion signal early end",
        )
        check(
            mismatch_trace["acp_sends"][0]["latency_ms"] == 200,
            "trace mismatch latency",
        )
        check(
            mismatch_trace["comparison"]["unreleased_held_tail"] == "世界",
            "mismatch trace exposes unreleased held tail",
        )

        # --- Delayed holdback release + standalone post-observation send ---
        delayed_base = datetime(2026, 12, 20, 11, 0, 0, tzinfo=timezone.utc)
        delayed_events = [
            trace_begin(delayed_base, "delayed1", preview="延迟释放"),
            obs_event(
                delayed_base, "delayed1", 1, 1000,
                answer="ab", thoughts=["x"],
                completion_signal="streaming", activity=1, operations=1, f21=1,
            ),
            {
                "v": 1, "type": "diff_decision", "ts": make_stamp(delayed_base, 1100),
                "elapsedMs": 1100, "turnId": "delayed1", "stream": "answer",
                "kind": "holdback", "emittedLen": 2, "authoritativeLen": 6,
                "heldTail": "cdef", "delta": "", "note": "", "obsSeq": 1,
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(delayed_base, 1200),
                "elapsedMs": 1200, "turnId": "delayed1", "seq": 1,
                "kind": "agent_message_chunk", "text": "ab",
                "deltaLen": 2, "cumulativeLen": 2, "reflowed": False,
                "obsSeq": 1, "messageId": "msg-1", "source": None,
            },
            {
                "v": 1, "type": "diff_decision", "ts": make_stamp(delayed_base, 5200),
                "elapsedMs": 5200, "turnId": "delayed1", "stream": "answer",
                "kind": "flush_tail", "emittedLen": 6, "authoritativeLen": 6,
                "heldTail": "", "delta": "cdef", "note": "calm", "obsSeq": 1,
            },
            obs_event(
                delayed_base, "delayed1", 2, 5250,
                answer="abcdef", answer_kind="unchanged", thoughts=["x"],
                thought_kind="unchanged", completion_signal="complete",
                activity=1, operations=1, f21=1,
            ),
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(delayed_base, 5300),
                "elapsedMs": 5300, "turnId": "delayed1", "seq": 2,
                "kind": "agent_message_chunk", "text": "cdef",
                "deltaLen": 4, "cumulativeLen": 6, "reflowed": False,
                "obsSeq": 1, "messageId": "msg-1", "source": None,
            },
            trace_end(
                delayed_base, "delayed1", 5400,
                db_answer="abcdef",
                client_answer="abcdef",
                db_thoughts=["x"],
                client_thoughts="x",
                thought_chunks=0,
                answer_chunks=2,
                reflow_count=0,
                completion_signal="complete",
                activity=1,
                operations=1,
                drift=False,
            ),
        ]
        delayed_path = write_trace("20261220-110000-000-delayed1.jsonl", delayed_events)
        delayed_trace = analyze_trace(
            delayed_path, "20261220-110000-000-delayed1", log_dir=log_dir, trace_dir=trace_dir
        )
        check(
            any(
                item["title"] == "尾部扣留（holdback）延迟释放"
                for item in delayed_trace["anomalies"]
            ),
            "anomaly holdback delayed release",
        )
        check(
            delayed_trace["comparison"]["answer_exact_match"] is True,
            "delayed trace still exact match",
        )
        delayed_steps = delayed_trace["paired_steps"]
        check(
            any(
                step["kind"] == "standalone"
                and step["observation"] is None
                and any(
                    send["data"].get("text") == "cdef" for send in step["sends"]
                )
                for step in delayed_steps
            ),
            "delayed trace puts post-observation acp_send into standalone row",
        )
        check(
            any(
                step["kind"] == "db_change"
                and step["seq"] == 1
                and any(
                    send["data"].get("text") == "ab" for send in step["sends"]
                )
                for step in delayed_steps
            ),
            "delayed trace keeps obsSeq-matching send inside DB step",
        )

        # --- XSS escaping ---
        xss_base = datetime(2026, 12, 20, 12, 30, 0, tzinfo=timezone.utc)
        xss_answer = "<script>alert(9)</script>"
        xss_thought = "<img src=x onerror=alert(8)>"
        xss_events = [
            trace_begin(xss_base, "xss1", preview="<script>alert(9)</script>"),
            obs_event(
                xss_base, "xss1", 1, 1000,
                answer=xss_answer, thoughts=[xss_thought],
                completion_signal="complete", activity=1, operations=1, f21=1,
            ),
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(xss_base, 1100),
                "elapsedMs": 1100, "turnId": "xss1", "seq": 1,
                "kind": "agent_message_chunk", "text": xss_answer,
                "deltaLen": len(xss_answer), "cumulativeLen": len(xss_answer),
                "reflowed": False, "obsSeq": 1, "messageId": "msg-1", "source": None,
            },
            trace_end(
                xss_base, "xss1", 2000,
                db_answer=xss_answer,
                client_answer=xss_answer,
                db_thoughts=[xss_thought],
                client_thoughts=xss_thought,
                thought_chunks=0,
                answer_chunks=1,
                reflow_count=0,
                completion_signal="complete",
                activity=1,
                operations=1,
                drift=False,
            ),
        ]
        xss_path = write_trace("20261220-123000-000-xss1.jsonl", xss_events)
        xss_trace = analyze_trace(
            xss_path, "20261220-123000-000-xss1", log_dir=log_dir, trace_dir=trace_dir
        )
        check(
            xss_trace["comparison"]["db_answer"] == xss_answer,
            "trace preserves raw XSS payload in data model",
        )
        check(
            xss_trace["comparison"]["thoughts_exact_match"] is True,
            "trace thoughts exact match",
        )
        xss_export = render_trace_report_html(xss_trace)
        check(
            "&lt;script&gt;alert(9)&lt;/script&gt;" in xss_export
            and "<script>alert(9)</script>" not in xss_export
            and "&lt;img src=x onerror=alert(8)&gt;" in xss_export
            and "<img src=x" not in xss_export,
            "rendered trace HTML escapes XSS in paired/export content",
        )
        check(
            xss_trace["paired_steps"]
            and xss_trace["paired_steps"][0]["observation"]["data"]["answer"] == xss_answer,
            "paired_steps preserves raw payload in data model only",
        )

        # --- Glued thoughts (missing separator) ---
        glued_base = datetime(2026, 12, 20, 13, 0, 0, tzinfo=timezone.utc)
        glued_events = [
            trace_begin(glued_base, "glued1", preview="黏连测试"),
            obs_event(
                glued_base, "glued1", 1, 1000,
                answer="Answer", thoughts=["Line A", "Line B"],
                completion_signal="complete", activity=1, operations=1, f21=2,
            ),
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(glued_base, 1100),
                "elapsedMs": 1100, "turnId": "glued1", "seq": 1,
                "kind": "agent_thought_chunk", "text": "Line A",
                "deltaLen": 6, "cumulativeLen": 6, "reflowed": False,
                "obsSeq": 1, "messageId": "thought-1", "source": "f21",
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(glued_base, 1200),
                "elapsedMs": 1200, "turnId": "glued1", "seq": 2,
                "kind": "agent_thought_chunk", "text": "Line B",
                "deltaLen": 6, "cumulativeLen": 12, "reflowed": False,
                "obsSeq": 1, "messageId": "thought-1", "source": "f21",
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(glued_base, 1300),
                "elapsedMs": 1300, "turnId": "glued1", "seq": 3,
                "kind": "agent_message_chunk", "text": "Answer",
                "deltaLen": 6, "cumulativeLen": 6, "reflowed": False,
                "obsSeq": 1, "messageId": "msg-1", "source": None,
            },
            trace_end(
                glued_base, "glued1", 2000,
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Line A", "Line B"],
                client_thoughts="Line ALine B",
                thought_chunks=2,
                answer_chunks=1,
                reflow_count=0,
                completion_signal="complete",
                activity=1,
                operations=1,
                drift=False,
            ),
        ]
        glued_path = write_trace("20261220-130000-000-glued1.jsonl", glued_events)
        glued_trace = analyze_trace(
            glued_path, "20261220-130000-000-glued1", log_dir=log_dir, trace_dir=trace_dir
        )
        glued_titles = [item["title"] for item in glued_trace["anomalies"]]
        check(
            glued_trace["comparison"]["thoughts_glued"] is True
            and glued_trace["comparison"]["thought_order_drift"] is False
            and glued_trace["comparison"]["thoughts_exact_match"] is False,
            "glued thoughts detected as gluing, not order drift",
        )
        check(
            any(
                item["severity"] == "error"
                and item["title"] == "❌ 思考条目黏连无换行（缺少分隔符）"
                for item in glued_trace["anomalies"]
            ),
            f"glued thought high-severity anomaly: {glued_titles}",
        )
        check(
            not any("顺序漂移" in title for title in glued_titles),
            "glued thoughts are not mislabeled as order drift",
        )
        check(
            "❌ 思考条目黏连无换行" in render_trace_report_html(glued_trace),
            "glued trace HTML export shows gluing anomaly",
        )

        # --- Thought order drift auto-detected ---
        drift_base = datetime(2026, 12, 20, 13, 10, 0, tzinfo=timezone.utc)
        drift_events = [
            trace_begin(drift_base, "drift1", preview="顺序漂移"),
            obs_event(
                drift_base, "drift1", 1, 1000,
                answer="Answer", thoughts=["Line A", "Line B"],
                completion_signal="complete", activity=1, operations=1, f21=2,
            ),
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(drift_base, 1100),
                "elapsedMs": 1100, "turnId": "drift1", "seq": 1,
                "kind": "agent_thought_chunk", "text": "Line B",
                "deltaLen": 6, "cumulativeLen": 6, "reflowed": False,
                "obsSeq": 1, "messageId": "thought-1", "source": "f21",
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(drift_base, 1200),
                "elapsedMs": 1200, "turnId": "drift1", "seq": 2,
                "kind": "agent_thought_chunk", "text": "\n\nLine A",
                "deltaLen": 8, "cumulativeLen": 14, "reflowed": False,
                "obsSeq": 1, "messageId": "thought-1", "source": "f21",
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(drift_base, 1300),
                "elapsedMs": 1300, "turnId": "drift1", "seq": 3,
                "kind": "agent_message_chunk", "text": "Answer",
                "deltaLen": 6, "cumulativeLen": 6, "reflowed": False,
                "obsSeq": 1, "messageId": "msg-1", "source": None,
            },
            trace_end(
                drift_base, "drift1", 2000,
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Line A", "Line B"],
                client_thoughts="Line B\n\nLine A",
                thought_chunks=2,
                answer_chunks=1,
                reflow_count=0,
                completion_signal="complete",
                activity=1,
                operations=1,
            ),
        ]
        drift_path = write_trace("20261220-131000-000-drift1.jsonl", drift_events)
        drift_trace = analyze_trace(
            drift_path, "20261220-131000-000-drift1", log_dir=log_dir, trace_dir=trace_dir
        )
        drift_titles = [item["title"] for item in drift_trace["anomalies"]]
        check(
            drift_trace["comparison"]["thought_order_drift"] is True
            and drift_trace["comparison"]["thoughts_complete"] is True
            and drift_trace["comparison"]["thoughts_glued"] is False
            and drift_trace["comparison"]["thoughts_exact_match"] is False,
            "order drift auto-detected when turn_end flag is absent",
        )
        check(
            any(
                item["severity"] == "info"
                and item["title"].startswith("⚠️ 思考顺序漂移")
                for item in drift_trace["anomalies"]
            )
            and not any(
                item["code"] in ("thoughts_mismatch", "thoughts_glued")
                for item in drift_trace["anomalies"]
            ),
            f"order drift is amber info, not missing-text error: {drift_titles}",
        )
        check(
            "⚠️ 思考顺序漂移" in render_trace_report_html(drift_trace),
            "order drift trace HTML export shows amber drift note",
        )

        # --- Explicit thoughtOrderDrift honored ---
        drift_explicit_base = datetime(2026, 12, 20, 13, 20, 0, tzinfo=timezone.utc)
        drift_explicit_events = [
            trace_begin(drift_explicit_base, "drift2", preview="显式漂移"),
            obs_event(
                drift_explicit_base, "drift2", 1, 1000,
                answer="Answer", thoughts=["Line A", "Line B"],
                completion_signal="complete", activity=1, operations=1, f21=2,
            ),
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(drift_explicit_base, 1100),
                "elapsedMs": 1100, "turnId": "drift2", "seq": 1,
                "kind": "agent_thought_chunk", "text": "Line B",
                "deltaLen": 6, "cumulativeLen": 6, "reflowed": False,
                "obsSeq": 1, "messageId": "thought-1", "source": "f21",
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(drift_explicit_base, 1200),
                "elapsedMs": 1200, "turnId": "drift2", "seq": 2,
                "kind": "agent_thought_chunk", "text": "\n\nLine A",
                "deltaLen": 8, "cumulativeLen": 14, "reflowed": False,
                "obsSeq": 1, "messageId": "thought-1", "source": "f21",
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(drift_explicit_base, 1300),
                "elapsedMs": 1300, "turnId": "drift2", "seq": 3,
                "kind": "agent_message_chunk", "text": "Answer",
                "deltaLen": 6, "cumulativeLen": 6, "reflowed": False,
                "obsSeq": 1, "messageId": "msg-1", "source": None,
            },
            trace_end(
                drift_explicit_base, "drift2", 2000,
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Line A", "Line B"],
                client_thoughts="Line B\n\nLine A",
                thought_chunks=2,
                answer_chunks=1,
                reflow_count=0,
                completion_signal="complete",
                activity=1,
                operations=1,
                drift=True,
            ),
        ]
        drift_explicit_path = write_trace(
            "20261220-132000-000-drift2.jsonl", drift_explicit_events
        )
        drift_explicit_trace = analyze_trace(
            drift_explicit_path,
            "20261220-132000-000-drift2",
            log_dir=log_dir,
            trace_dir=trace_dir,
        )
        check(
            drift_explicit_trace["comparison"]["thought_order_drift"] is True
            and drift_explicit_trace["comparison"]["thoughts_glued"] is False
            and not any(
                item["code"] == "thoughts_mismatch"
                for item in drift_explicit_trace["anomalies"]
            ),
            "explicit turn_end thoughtOrderDrift is honored",
        )

        # --- T3 per-step messageIds + duplicate_cross_source + streaming append ---
        step_base = datetime(2026, 12, 20, 13, 30, 0, tzinfo=timezone.utc)
        step_events = [
            trace_begin(step_base, "steps1", preview="分步思考"),
            obs_event(
                step_base, "steps1", 1, 1000,
                answer="Answer",
                thoughts=["Planning the work more", "Checking files"],
                completion_signal="complete", activity=1, operations=1, f21=2,
            ),
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(step_base, 1100),
                "elapsedMs": 1100, "turnId": "steps1", "seq": 1,
                "kind": "agent_thought_chunk", "text": "Planning the work",
                "deltaLen": 17, "cumulativeLen": 17, "reflowed": False,
                "obsSeq": 1, "messageId": "thought-t1-steps1-1", "source": "f21",
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(step_base, 1150),
                "elapsedMs": 1150, "turnId": "steps1", "seq": 2,
                "kind": "agent_thought_chunk", "text": " more",
                "deltaLen": 5, "cumulativeLen": 22, "reflowed": False,
                "obsSeq": 1, "messageId": "thought-t1-steps1-1", "source": "f21",
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(step_base, 1200),
                "elapsedMs": 1200, "turnId": "steps1", "seq": 3,
                "kind": "agent_thought_chunk", "text": "Checking files",
                "deltaLen": 14, "cumulativeLen": 36, "reflowed": False,
                "obsSeq": 1, "messageId": "thought-t1-steps1-2", "source": "f21",
            },
            {
                "v": 1, "type": "presenter_decision", "ts": make_stamp(step_base, 1250),
                "elapsedMs": 1250, "turnId": "steps1", "seq": 4, "obsSeq": 1,
                "client": "t3", "stream": "status", "action": "drop",
                "reason": "suppressed_f31_status", "source": "f31",
                "messageId": "thought-t1-steps1-3",
                "text": "Reading sources", "textLen": 15,
                "cumulativeLen": 0, "reflowed": False,
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(step_base, 1300),
                "elapsedMs": 1300, "turnId": "steps1", "seq": 5,
                "kind": "agent_message_chunk", "text": "Answer",
                "deltaLen": 6, "cumulativeLen": 6, "reflowed": False,
                "obsSeq": 1, "messageId": "msg-t1-steps1", "source": None,
            },
            trace_end(
                step_base, "steps1", 2000,
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=[
                    "Planning the work more",
                    "Checking files",
                ],
                client_thoughts="Planning the work more\n\nChecking files",
                thought_chunks=3,
                answer_chunks=1,
                reflow_count=0,
                completion_signal="complete",
                activity=1,
                operations=1,
                drift=False,
                status_chunks=0,
                drops=1,
            ),
        ]
        step_path = write_trace("20261220-133000-000-steps1.jsonl", step_events)
        step_trace = analyze_trace(
            step_path, "20261220-133000-000-steps1", log_dir=log_dir, trace_dir=trace_dir
        )
        check(
            step_trace["comparison"]["thoughts_glued"] is False
            and step_trace["comparison"]["thought_chunks_glued"] is False
            and step_trace["comparison"]["thoughts_exact_match"] is True
            and step_trace["anomalies"] == [],
            f"per-step distinct messageIds join with blank line and never glue: "
            f"{step_trace['anomalies']}",
        )
        check(
            [item["message_id"] for item in step_trace["acp_sends"][:3]]
            == [
                "thought-t1-steps1-1",
                "thought-t1-steps1-1",
                "thought-t1-steps1-2",
            ]
            and step_trace["acp_sends"][2]["client_thoughts_after"]
            == "Planning the work more\n\nChecking files"
            and step_trace["acp_sends"][2]["cumulative_matches"] is True
            and step_trace["comparison"]["status_chunk_count"] == 0
            and step_trace["comparison"]["suppressed_status_drop_count"] == 1
            and not any(
                item.get("kind") == "agent_thought_chunk"
                and str(item.get("text") or "").startswith("Status:")
                for item in step_trace["acp_sends"]
            ),
            "per-step assembly appends same messageId and separates distinct steps",
        )

        # f31 status is suppressed; f21 thought + tool calls keep separate cumulative lengths
        cum_base = datetime(2026, 12, 20, 13, 35, 0, tzinfo=timezone.utc)
        cum_events = [
            trace_begin(cum_base, "cum1", preview="f31 抑制 + f21 累计"),
            obs_event(
                cum_base, "cum1", 1, 1000,
                answer="Answer",
                thoughts=["Planning"],
                completion_signal="complete", activity=1, operations=1, f21=1,
            ),
            {
                "v": 1, "type": "presenter_decision", "ts": make_stamp(cum_base, 1050),
                "elapsedMs": 1050, "turnId": "cum1", "seq": 1, "obsSeq": 1,
                "client": "t3", "stream": "status", "action": "drop",
                "reason": "suppressed_f31_status", "source": "f31",
                "messageId": "thought-t1-cum1-1",
                "text": "Working", "textLen": 7, "cumulativeLen": 0, "reflowed": False,
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(cum_base, 1150),
                "elapsedMs": 1150, "turnId": "cum1", "seq": 2,
                "kind": "agent_thought_chunk", "text": "Planning",
                "deltaLen": 8, "cumulativeLen": 8, "reflowed": False,
                "obsSeq": 1, "messageId": "thought-t1-cum1-2", "source": "f21",
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(cum_base, 1170),
                "elapsedMs": 1170, "turnId": "cum1", "seq": 3,
                "kind": "tool_call", "text": "",
                "deltaLen": 0, "cumulativeLen": 0, "reflowed": False,
                "obsSeq": 1, "messageId": None, "source": "f31_tool",
                "toolCallId": "call_cum_1", "toolKind": "search",
                "status": "in_progress", "toolCallChunkCount": 1,
            },
            trace_end(
                cum_base, "cum1", 2000,
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Planning"],
                client_thoughts="Planning",
                thought_chunks=1,
                answer_chunks=1,
                reflow_count=0,
                completion_signal="complete",
                activity=1,
                operations=1,
                drift=False,
                status_chunks=0,
                drops=1,
                tool_calls=1,
                tool_call_chunks=1,
            ),
        ]
        cum_path = write_trace("20261220-133500-000-cum1.jsonl", cum_events)
        cum_trace = analyze_trace(
            cum_path, "20261220-133500-000-cum1", log_dir=log_dir, trace_dir=trace_dir
        )
        check(
            len(cum_trace["acp_sends"]) >= 2
            and cum_trace["acp_sends"][0]["cumulative_matches"] is True
            and cum_trace["acp_sends"][1]["cumulative_matches"] is True
            and cum_trace["comparison"]["status_chunk_count"] == 0
            and cum_trace["comparison"]["suppressed_status_drop_count"] == 1
            and cum_trace["comparison"]["tool_call_count"] == 1,
            "suppressed f31 status keeps f21 thought and tool call cumulative lengths separate",
        )

        # duplicate_cross_source f21 drop is expected T3 behavior, not a sync error
        cross_base = datetime(2026, 12, 20, 13, 40, 0, tzinfo=timezone.utc)
        cross_events = [
            trace_begin(cross_base, "cross1", preview="跨来源去重"),
            obs_event(
                cross_base, "cross1", 1, 1000,
                answer="Answer",
                thoughts=["Checking files", "Planning the work"],
                completion_signal="complete", activity=1, operations=1, f21=2,
            ),
            {
                "v": 1, "type": "presenter_decision", "ts": make_stamp(cross_base, 1010),
                "elapsedMs": 1010, "turnId": "cross1", "seq": 1, "obsSeq": 1,
                "client": "t3", "stream": "status", "action": "drop",
                "reason": "suppressed_f31_status", "source": "f31",
                "messageId": "thought-t1-cross1-1",
                "text": "Checking files", "textLen": 14,
                "cumulativeLen": 0, "reflowed": False,
            },
            {
                "v": 1, "type": "presenter_decision", "ts": make_stamp(cross_base, 1020),
                "elapsedMs": 1020, "turnId": "cross1", "seq": 2, "obsSeq": 1,
                "client": "t3", "stream": "thought", "action": "drop",
                "reason": "duplicate_cross_source", "source": "f21",
                "messageId": "thought-t1-cross1-1", "text": "Checking files",
                "textLen": 14, "cumulativeLen": 14, "reflowed": False,
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(cross_base, 1100),
                "elapsedMs": 1100, "turnId": "cross1", "seq": 1,
                "kind": "agent_thought_chunk", "text": "Planning the work",
                "deltaLen": 16, "cumulativeLen": 16, "reflowed": False,
                "obsSeq": 1, "messageId": "thought-t1-cross1-2", "source": "f21",
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(cross_base, 1120),
                "elapsedMs": 1120, "turnId": "cross1", "seq": 2,
                "kind": "agent_message_chunk", "text": "Answer",
                "deltaLen": 6, "cumulativeLen": 6, "reflowed": False,
                "obsSeq": 1, "messageId": "msg-t1-cross1", "source": None,
            },
            trace_end(
                cross_base, "cross1", 2000,
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Checking files", "Planning the work"],
                client_thoughts="Planning the work",
                thought_chunks=2,
                answer_chunks=1,
                reflow_count=0,
                completion_signal="complete",
                activity=1,
                operations=1,
                drift=False,
                drops=2,
            ),
        ]
        cross_path = write_trace("20261220-134000-000-cross1.jsonl", cross_events)
        cross_trace = analyze_trace(
            cross_path, "20261220-134000-000-cross1", log_dir=log_dir, trace_dir=trace_dir
        )
        cross_codes = [item["code"] for item in cross_trace["anomalies"]]
        check(
            "thoughts_mismatch" not in cross_codes
            and "thoughts_glued" not in cross_codes
            and any(
                item["code"] == "thoughts_t3_expected_drop"
                and item["severity"] == "info"
                for item in cross_trace["anomalies"]
            ),
            f"duplicate_cross_source drop excluded from mismatch and surfaced as info: {cross_codes}",
        )
        check(
            cross_trace["comparison"]["thoughts_complete"] is True
            and cross_trace["comparison"]["thoughts_exact_match"] is False
            and collect_t3_dropped_f21_thoughts(
                cross_trace["presenter_decisions"]
            )
            == ["Checking files"],
            "duplicate_cross_source collected as expected f21 drop",
        )
        cross_export = render_trace_report_html(cross_trace)
        check(
            "与另一来源（f21/f31）步骤文案重复" in cross_export
            and "duplicate_cross_source" in cross_export,
            "duplicate_cross_source translated in HTML export",
        )

        # --- Generated image render modes + pure-image turn ---
        image_base = datetime(2026, 12, 20, 13, 45, 0, tzinfo=timezone.utc)
        image_events = [
            trace_begin(image_base, "img1", preview="纯图片回合"),
            obs_event(
                image_base, "img1", 1, 1000,
                answer="",
                thoughts=[],
                completion_signal="complete", activity=1, operations=1,
                generated_images=3,
            ),
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(image_base, 1100),
                "elapsedMs": 1100, "turnId": "img1", "seq": 1,
                "kind": "agent_message_chunk", "text": "",
                "deltaLen": 48, "cumulativeLen": 0, "reflowed": False,
                "obsSeq": 1, "messageId": None, "source": "image",
                "mimeType": None, "byteSize": 0,
                "imageKey": "url:abcdef0123456789",
                "renderMode": "markdown_url", "imageChunkCount": 1,
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(image_base, 1110),
                "elapsedMs": 1110, "turnId": "img1", "seq": 2,
                "kind": "agent_message_chunk", "text": "",
                "deltaLen": 42, "cumulativeLen": 0, "reflowed": False,
                "obsSeq": 1, "messageId": None, "source": "image",
                "mimeType": "image/jpeg", "byteSize": 4096,
                "imageKey": "{{SECRET_cm6vf2na}}",
                "renderMode": "markdown_file", "imageChunkCount": 2,
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(image_base, 1120),
                "elapsedMs": 1120, "turnId": "img1", "seq": 3,
                "kind": "agent_message_chunk", "text": "",
                "deltaLen": 4096, "cumulativeLen": 0, "reflowed": False,
                "obsSeq": 1, "messageId": None, "source": "image",
                "mimeType": "image/webp", "byteSize": 4096,
                "imageKey": "{{SECRET_z2cv05e1}}",
                "renderMode": "acp_image_block", "imageChunkCount": 3,
            },
            trace_end(
                image_base, "img1", 2000,
                db_answer="",
                client_answer="",
                db_thoughts=[],
                client_thoughts="",
                thought_chunks=0,
                answer_chunks=0,
                reflow_count=0,
                completion_signal="complete",
                activity=1,
                operations=1,
                drift=False,
                db_images=3,
                emitted_images=3,
                image_chunks=3,
            ),
        ]
        image_path = write_trace("20261220-134500-000-img1.jsonl", image_events)
        image_trace = analyze_trace(
            image_path, "20261220-134500-000-img1", log_dir=log_dir, trace_dir=trace_dir
        )
        image_codes = [item["code"] for item in image_trace["anomalies"]]
        check(
            image_trace["comparison"]["answer_exact_match"] is True
            and image_trace["comparison"]["answer_chunk_count"] == 0
            and image_trace["comparison"]["db_image_count"] == 3
            and image_trace["comparison"]["emitted_image_count"] == 3
            and image_trace["comparison"]["image_chunk_count"] == 3
            and [send["render_mode"] for send in image_trace["acp_sends"]]
            == ["markdown_url", "markdown_file", "acp_image_block"]
            and all(send["client_answer_after"] == "" for send in image_trace["acp_sends"])
            and image_trace["anomalies"] == [],
            f"pure-image turn with empty markdown stays clean: codes={image_codes} "
            f"exact={image_trace['comparison']['answer_exact_match']}",
        )
        image_export = render_trace_report_html(image_trace)
        image_cli = io.StringIO()
        with contextlib.redirect_stdout(image_cli):
            print_trace_report(image_trace)
        image_cli_text = image_cli.getvalue()
        check(
            "markdown_url" in image_export
            and "acp_image_block" in image_export
            and "acp_image_block" in image_cli_text
            and "markdown_url" in image_cli_text
            and "data:image/" not in image_export
            and "data:image/" not in image_cli_text
            and "A" * 200 not in image_export
            and "A" * 200 not in image_cli_text,
            "image render modes appear as metadata in HTML/CLI without raw payloads",
        )

        # --- Image base64 leak + dbImageCount without emission ---
        image_leak_base = datetime(2026, 12, 20, 13, 46, 0, tzinfo=timezone.utc)
        image_leak_events = [
            trace_begin(image_leak_base, "imgl1", preview="图片泄漏"),
            obs_event(
                image_leak_base, "imgl1", 1, 1000,
                answer="", thoughts=[], completion_signal="complete",
                activity=1, operations=1, generated_images=1,
            ),
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(image_leak_base, 1100),
                "elapsedMs": 1100, "turnId": "imgl1", "seq": 1,
                "kind": "agent_message_chunk", "text": "data:image/png;base64," + "A" * 300,
                "deltaLen": 322, "cumulativeLen": 0, "reflowed": False,
                "obsSeq": 1, "messageId": None, "source": "image",
                "mimeType": "image/png", "byteSize": 300,
                "imageKey": "{{SECRET_k3r6v1me}}",
                "renderMode": "acp_image_block", "imageChunkCount": 1,
            },
            trace_end(
                image_leak_base, "imgl1", 2000,
                db_answer="", client_answer="", db_thoughts=[],
                client_thoughts="", thought_chunks=0, answer_chunks=0,
                reflow_count=0, completion_signal="complete",
                activity=1, operations=1, drift=False,
                db_images=1, emitted_images=1, image_chunks=1,
            ),
        ]
        image_leak_path = write_trace(
            "20261220-134600-000-imgl1.jsonl", image_leak_events
        )
        image_leak_trace = analyze_trace(
            image_leak_path,
            "20261220-134600-000-imgl1",
            log_dir=log_dir,
            trace_dir=trace_dir,
        )
        image_leak_codes = [item["code"] for item in image_leak_trace["anomalies"]]
        check(
            "image_base64_leak" in image_leak_codes
            and any(
                item["code"] == "image_base64_leak"
                and item["severity"] == "error"
                for item in image_leak_trace["anomalies"]
            )
            and bool(image_leak_trace["comparison"]["image_leaks"]),
            f"base64 image payload flagged as error: {image_leak_codes}",
        )
        # --- Row-scoped slot imageKey + duplicate_image_content drop ---
        slot_base = datetime(2026, 12, 20, 13, 46, 30, tzinfo=timezone.utc)
        slot_events = [
            trace_begin(slot_base, "slotimg1", preview="槽位图片去重"),
            obs_event(
                slot_base, "slotimg1", 1, 1000,
                answer="Caption", thoughts=[], completion_signal="complete",
                activity=1, operations=1, generated_images=2,
            ),
            {
                "v": 1, "type": "presenter_decision", "ts": make_stamp(slot_base, 1050),
                "elapsedMs": 1050, "turnId": "slotimg1", "seq": 1, "obsSeq": 1,
                "client": "t3", "stream": "image", "action": "emit",
                "reason": "markdown_file", "source": "image",
                "messageId": "msg-img", "text": "", "textLen": 40,
                "cumulativeLen": 0, "reflowed": False,
                "imageKey": "slot:pk418:f19.f21:0:0",
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(slot_base, 1100),
                "elapsedMs": 1100, "turnId": "slotimg1", "seq": 1,
                "kind": "agent_message_chunk", "text": "",
                "deltaLen": 40, "cumulativeLen": 0, "reflowed": False,
                "obsSeq": 1, "messageId": None, "source": "image",
                "mimeType": "image/png", "byteSize": 2048,
                "imageKey": "slot:pk418:f19.f21:0:0",
                "renderMode": "markdown_file", "imageChunkCount": 1,
            },
            {
                "v": 1, "type": "presenter_decision", "ts": make_stamp(slot_base, 1150),
                "elapsedMs": 1150, "turnId": "slotimg1", "seq": 2, "obsSeq": 1,
                "client": "t3", "stream": "image", "action": "drop",
                "reason": "duplicate_image_content", "source": "image",
                "messageId": "msg-img", "text": "", "textLen": 0,
                "cumulativeLen": 0, "reflowed": False,
                "imageKey": "slot:pk418:f19.f21:0:1",
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(slot_base, 1160),
                "elapsedMs": 1160, "turnId": "slotimg1", "seq": 2,
                "kind": "agent_message_chunk", "text": "Caption",
                "deltaLen": 7, "cumulativeLen": 7, "reflowed": False,
                "obsSeq": 1, "messageId": "msg-cap", "source": None,
            },
            trace_end(
                slot_base, "slotimg1", 2000,
                db_answer="Caption", client_answer="Caption",
                db_thoughts=[], client_thoughts="", thought_chunks=0,
                answer_chunks=1, reflow_count=0, completion_signal="complete",
                activity=1, operations=1, drift=False,
                drops=1, db_images=2, emitted_images=1, image_chunks=1,
            ),
        ]
        slot_path = write_trace(
            "20261220-134630-000-slotimg1.jsonl", slot_events
        )
        slot_trace = analyze_trace(
            slot_path,
            "20261220-134630-000-slotimg1",
            log_dir=log_dir,
            trace_dir=trace_dir,
        )
        slot_comparison = slot_trace["comparison"]
        slot_codes = [item["code"] for item in slot_trace["anomalies"]]
        slot_export = render_trace_report_html(slot_trace)
        slot_cli = io.StringIO()
        with contextlib.redirect_stdout(slot_cli):
            print_trace_report(slot_trace)
        slot_cli_text = slot_cli.getvalue()
        check(
            slot_trace["acp_sends"][0]["image_key"] == "slot:pk418:f19.f21:0:0"
            and slot_trace["acp_sends"][0]["render_mode"] == "markdown_file"
            and slot_comparison["emitted_image_count"] == 1
            and slot_comparison["db_image_count"] == 2
            and slot_comparison["image_leaks"] == []
            and "image_base64_leak" not in slot_codes
            and "image_count_mismatch" not in slot_codes
            and "image_not_emitted" not in slot_codes,
            f"slot imageKey accepted without leak or image gap anomaly: codes={slot_codes}",
        )
        check(
            slot_comparison["presenter_drop_count"] == 0
            and slot_comparison["duplicate_image_drop_count"] == 1
            and slot_comparison["suppressed_status_drop_count"] == 0
            and slot_trace["summary"]["duplicate_image_drop_count"] == 1
            and slot_trace["summary"]["presenter_drop_count"] == 0,
            f"duplicate_image_content excluded from unexpected drop counts: "
            f"comparison={slot_comparison.get('presenter_drop_count')}/"
            f"{slot_comparison.get('duplicate_image_drop_count')}",
        )
        slot_decision = next(
            item
            for item in slot_trace["presenter_decisions"]
            if item.get("reason") == "duplicate_image_content"
        )
        slot_frame = next(
            frame
            for frame in slot_trace["frames"]
            if frame.get("type") == "presenter_decision"
            and frame.get("reason") == "duplicate_image_content"
        )
        slot_step = next(
            step
            for step in slot_trace["paired_steps"]
            if any(
                pd.get("reason") == "duplicate_image_content"
                for pd in step.get("presenter_decisions", [])
            )
        )
        check(
            slot_decision["expected_drop"] is True
            and slot_decision["image_key"] == "slot:pk418:f19.f21:0:1"
            and slot_frame["is_diff"] is False
            and slot_frame["expected_drop"] is True
            and slot_frame["image_key"] == "slot:pk418:f19.f21:0:1"
            and slot_step["has_drop"] is False
            and slot_step["has_expected_drop"] is True
            and slot_step["is_anomaly"] is False,
            "duplicate_image_content is expected/info in decisions, frames and paired steps",
        )
        check(
            any(
                item["code"] == "images_duplicate_content_dropped"
                and item["severity"] == "info"
                for item in slot_trace["anomalies"]
            )
            and not any(
                item["severity"] in ("warn", "error")
                for item in slot_trace["anomalies"]
            ),
            f"duplicate image drop emits info-only anomaly: {slot_trace['anomalies']}",
        )
        check(
            "同回合已发送相同图片内容（按内容哈希去重）" in slot_export
            and "slot:pk418:f19.f21:0:0" in slot_export
            and "slot:pk418:f19.f21:0:1" in slot_export
            and "ℹ️ 抑制（预期）" in slot_export
            and 'class="diag-item info"' in slot_export
            and 'class="diag-item warn"' not in slot_export
            and 'class="diag-item error"' not in slot_export
            and "同回合已发送相同图片内容（按内容哈希去重）" in slot_cli_text
            and "slot:pk418:f19.f21:0:0" in slot_cli_text
            and "ℹ️ 呈现器抑制" in slot_cli_text
            and "⛔ 呈现器丢弃" not in slot_cli_text,
            "slot imageKey and duplicate_image_content render as info in HTML/CLI",
        )
        slot_meta = read_trace_meta(slot_path)
        check(
            slot_meta["presenter_drop_count"] == 1
            and slot_meta["duplicate_image_drop_count"] == 1
            and slot_meta["suppressed_status_drop_count"] == 0
            and slot_meta["unexpected_drop_count"] == 0
            and slot_meta["image_leaks"] == [],
            f"trace meta counts duplicate_image_content as expected: {slot_meta.get('unexpected_drop_count')}",
        )
        unemitted_base = datetime(2026, 12, 20, 13, 47, 0, tzinfo=timezone.utc)
        unemitted_events = [
            trace_begin(unemitted_base, "imgn1", preview="图片未发送"),
            obs_event(
                unemitted_base, "imgn1", 1, 1000,
                answer="Answer", thoughts=[], completion_signal="complete",
                activity=1, operations=1, generated_images=1,
            ),
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(unemitted_base, 1100),
                "elapsedMs": 1100, "turnId": "imgn1", "seq": 1,
                "kind": "agent_message_chunk", "text": "Answer",
                "deltaLen": 6, "cumulativeLen": 6, "reflowed": False,
                "obsSeq": 1, "messageId": "msg-1", "source": None,
            },
            trace_end(
                unemitted_base, "imgn1", 2000,
                db_answer="Answer", client_answer="Answer",
                db_thoughts=[], client_thoughts="", thought_chunks=0,
                answer_chunks=1, reflow_count=0, completion_signal="complete",
                activity=1, operations=1, drift=False,
                db_images=1, emitted_images=0, image_chunks=0,
            ),
        ]
        unemitted_path = write_trace(
            "20261220-134700-000-imgn1.jsonl", unemitted_events
        )
        unemitted_trace = analyze_trace(
            unemitted_path,
            "20261220-134700-000-imgn1",
            log_dir=log_dir,
            trace_dir=trace_dir,
        )
        unemitted_codes = [item["code"] for item in unemitted_trace["anomalies"]]
        check(
            "image_not_emitted" in unemitted_codes
            and any(
                item["code"] == "image_not_emitted"
                and item["severity"] == "error"
                for item in unemitted_trace["anomalies"]
            ),
            f"dbImageCount>0 with emittedImageCount==0 flagged: {unemitted_codes}",
        )

        # --- Reflow storm ---
        reflow_base = datetime(2026, 12, 20, 14, 0, 0, tzinfo=timezone.utc)
        reflow_db_answer = "数据库正文" * 2
        reflow_client_answer = "数据库正文" * 6
        reflow_events = [
            trace_begin(reflow_base, "reflow1", preview="重发风暴"),
            obs_event(
                reflow_base, "reflow1", 1, 1000,
                answer=reflow_db_answer, thoughts=["思考"],
                completion_signal="complete", activity=1, operations=1, f21=1,
            ),
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(reflow_base, 1100),
                "elapsedMs": 1100, "turnId": "reflow1", "seq": 1,
                "kind": "agent_message_chunk", "text": reflow_client_answer,
                "deltaLen": len(reflow_client_answer),
                "cumulativeLen": len(reflow_client_answer),
                "reflowed": True, "obsSeq": 1, "messageId": "answer-1", "source": None,
            },
            trace_end(
                reflow_base, "reflow1", 2000,
                db_answer=reflow_db_answer,
                client_answer=reflow_client_answer,
                db_thoughts=["思考"],
                client_thoughts="思考",
                thought_chunks=0,
                answer_chunks=1,
                reflow_count=21,
                completion_signal="complete",
                activity=1,
                operations=1,
                drift=False,
            ),
        ]
        reflow_path = write_trace("20261220-140000-000-reflow1.jsonl", reflow_events)
        reflow_trace = analyze_trace(
            reflow_path,
            "20261220-140000-000-reflow1",
            log_dir=log_dir,
            trace_dir=trace_dir,
        )
        reflow_anomalies = [
            item
            for item in reflow_trace["anomalies"]
            if item.get("code") in ("answer_reflow", "answer_reflow_storm")
        ]
        check(
            len(reflow_anomalies) == 1
            and reflow_anomalies[0]["severity"] == "error"
            and reflow_anomalies[0]["code"] == "answer_reflow_storm"
            and reflow_anomalies[0]["title"] == "正文发生重发 (reflow ×21)"
            and f"DB {len(reflow_db_answer)} 字 vs T3 收到 {len(reflow_client_answer)} 字"
            in reflow_anomalies[0]["detail"],
            f"reflow storm is error anomaly: {reflow_anomalies}",
        )
        reflow_export = render_trace_report_html(reflow_trace)
        check(
            'class="diag-item error"' in reflow_export
            and "正文发生重发 (reflow ×21)" in reflow_export,
            "reflow storm HTML export is error-graded",
        )

        # --- Post-answer thought (split answer / XSS in detail) ---
        post_answer_base = datetime(2026, 12, 20, 15, 0, 0, tzinfo=timezone.utc)
        post_answer_thought_text = "<img src=x onerror=alert(7)>"
        post_answer_events = [
            trace_begin(post_answer_base, "postanswer1", preview="拆段测试"),
            obs_event(
                post_answer_base, "postanswer1", 1, 1000,
                answer="Answer",
                thoughts=["Line A", post_answer_thought_text],
                completion_signal="complete", activity=1, operations=1, f21=2,
            ),
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(post_answer_base, 1100),
                "elapsedMs": 1100, "turnId": "postanswer1", "seq": 1,
                "kind": "agent_message_chunk", "text": "Answer",
                "deltaLen": 6, "cumulativeLen": 6, "reflowed": False,
                "obsSeq": 1, "messageId": "answer-1", "source": None,
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(post_answer_base, 1200),
                "elapsedMs": 1200, "turnId": "postanswer1", "seq": 2,
                "kind": "agent_thought_chunk", "text": post_answer_thought_text,
                "deltaLen": len(post_answer_thought_text),
                "cumulativeLen": len(post_answer_thought_text),
                "reflowed": False, "obsSeq": 1,
                "messageId": "thought-1", "source": "f21",
            },
            trace_end(
                post_answer_base, "postanswer1", 2000,
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["Line A", post_answer_thought_text],
                client_thoughts="Line A\n\n" + post_answer_thought_text,
                thought_chunks=2,
                answer_chunks=1,
                reflow_count=0,
                completion_signal="complete",
                activity=1,
                operations=1,
                drift=False,
            ),
        ]
        post_answer_path = write_trace(
            "20261220-150000-000-postanswer1.jsonl", post_answer_events
        )
        post_answer_trace = analyze_trace(
            post_answer_path,
            "20261220-150000-000-postanswer1",
            log_dir=log_dir,
            trace_dir=trace_dir,
        )
        post_answer_anomalies = [
            item
            for item in post_answer_trace["anomalies"]
            if item.get("code") == "post_answer_thought"
        ]
        check(
            post_answer_trace["comparison"]["post_answer_thought"] is True
            and post_answer_trace["comparison"]["post_answer_thought_count"] == 1
            and post_answer_trace["summary"]["post_answer_thought"] is True
            and read_trace_meta(post_answer_path)["post_answer_thought"] is True,
            "post-answer thought detected in comparison, summary and trace meta",
        )
        check(
            len(post_answer_anomalies) == 1
            and post_answer_anomalies[0]["severity"] == "error"
            and post_answer_anomalies[0]["title"] == "正文发出后又推送了思考块"
            and "拆成两段" in post_answer_anomalies[0]["detail"]
            and "🧠" in post_answer_anomalies[0]["detail"]
            and "onerror=alert(7)" in post_answer_anomalies[0]["detail"],
            f"post-answer thought is error anomaly with detail: {post_answer_anomalies}",
        )
        post_answer_export = render_trace_report_html(post_answer_trace)
        check(
            'class="diag-item error"' in post_answer_export
            and "正文发出后又推送了思考块" in post_answer_export
            and "&lt;img src=x onerror=alert(7)&gt;" in post_answer_export
            and "<img src=x" not in post_answer_export,
            "post-answer thought HTML export is error-graded and XSS-escaped",
        )

        # --- Front-insertion drift suppresses duplicate thought_rewrite ---
        drift_rewrite_base = datetime(2026, 12, 20, 15, 10, 0, tzinfo=timezone.utc)
        drift_rewrite_events = [
            trace_begin(drift_rewrite_base, "drift3", preview="漂移重写"),
            obs_event(
                drift_rewrite_base, "drift3", 1, 1000,
                answer="Answer", thoughts=["Line A", "Line B"],
                completion_signal="streaming", activity=1, operations=1, f21=2,
            ),
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(drift_rewrite_base, 1100),
                "elapsedMs": 1100, "turnId": "drift3", "seq": 1,
                "kind": "agent_thought_chunk", "text": "Line A",
                "deltaLen": 6, "cumulativeLen": 6, "reflowed": False,
                "obsSeq": 1, "messageId": "thought-1", "source": "f21",
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(drift_rewrite_base, 1200),
                "elapsedMs": 1200, "turnId": "drift3", "seq": 2,
                "kind": "agent_thought_chunk", "text": "\n\nLine B",
                "deltaLen": 8, "cumulativeLen": 14, "reflowed": False,
                "obsSeq": 1, "messageId": "thought-2", "source": "f21",
            },
            obs_event(
                drift_rewrite_base, "drift3", 2, 1500,
                answer="Answer", answer_kind="unchanged",
                thoughts=["New thought", "Line A", "Line B"],
                thought_kind="rewrite", completion_signal="complete",
                activity=2, operations=2, f21=3,
            ),
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(drift_rewrite_base, 1600),
                "elapsedMs": 1600, "turnId": "drift3", "seq": 3,
                "kind": "agent_thought_chunk", "text": "\n\nNew thought",
                "deltaLen": 13, "cumulativeLen": 27, "reflowed": False,
                "obsSeq": 2, "messageId": "thought-3", "source": "f21",
            },
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(drift_rewrite_base, 1700),
                "elapsedMs": 1700, "turnId": "drift3", "seq": 4,
                "kind": "agent_message_chunk", "text": "Answer",
                "deltaLen": 6, "cumulativeLen": 6, "reflowed": False,
                "obsSeq": 2, "messageId": "answer-1", "source": None,
            },
            trace_end(
                drift_rewrite_base, "drift3", 2000,
                db_answer="Answer",
                client_answer="Answer",
                db_thoughts=["New thought", "Line A", "Line B"],
                client_thoughts="Line A\n\nLine B\n\nNew thought",
                thought_chunks=3,
                answer_chunks=1,
                reflow_count=0,
                completion_signal="complete",
                activity=2,
                operations=2,
            ),
        ]
        drift_rewrite_path = write_trace(
            "20261220-151000-000-drift3.jsonl", drift_rewrite_events
        )
        drift_rewrite_trace = analyze_trace(
            drift_rewrite_path,
            "20261220-151000-000-drift3",
            log_dir=log_dir,
            trace_dir=trace_dir,
        )
        drift_rewrite_anomalies = drift_rewrite_trace["anomalies"]
        check(
            drift_rewrite_trace["comparison"]["thought_order_drift"] is True
            and drift_rewrite_trace["comparison"]["thoughts_complete"] is True
            and any(
                item["code"] == "thought_order_drift"
                and item["severity"] == "info"
                for item in drift_rewrite_anomalies
            )
            and not any(
                item["code"] == "thought_rewrite"
                or "思考摘要发生重写/回退" in item["title"]
                for item in drift_rewrite_anomalies
            ),
            f"front-insertion drift suppresses duplicate thought_rewrite: "
            f"{[item['title'] for item in drift_rewrite_anomalies]}",
        )
        drift_rewrite_export = render_trace_report_html(drift_rewrite_trace)
        check(
            'class="diag-item info"' in drift_rewrite_export
            and "⚠️ 思考顺序漂移" in drift_rewrite_export
            and 'class="diag-item warn"' not in drift_rewrite_export,
            "info severity renders as subtle info, not amber warn",
        )
        check(
            ".diag-item.info" in INDEX_HTML
            and "a.code === 'thought_order_drift' ? 'warn'" not in INDEX_HTML
            and "const sev = ['warn','info','ok','error'].includes(a.severity)" in INDEX_HTML
            and "❌ 思考拆段" in INDEX_HTML
            and "post_answer_thought" in INDEX_HTML,
            "JS anomaly renderer respects info severity and surfaces 思考拆段 verdict/badge",
        )

        # --- build_paired_steps synthetic clean frames ---
        synthetic_steps = build_paired_steps(
            [
                {
                    "type": "observation_change", "seq": 1, "obs_seq": 1,
                    "ts": "2026-12-19T09:00:00.000Z",
                    "elapsed_ms": 100, "streams": ["answer"], "is_diff": False,
                    "data": {"completionSignal": "streaming", "activityBlockCount": 1, "answer": "a"},
                },
                {
                    "type": "diff_decision", "ts": "2026-12-19T09:00:00.050Z",
                    "elapsed_ms": 150, "kind": "holdback", "held_tail": "a",
                    "streams": ["answer"], "data": {"obsSeq": 1},
                },
                {
                    "type": "acp_send", "seq": 1, "ts": "2026-12-19T09:00:00.100Z",
                    "elapsed_ms": 200, "kind": "agent_message_chunk", "streams": ["answer"],
                    "data": {"obsSeq": 1, "seq": 1, "text": "a", "cumulativeLen": 1},
                },
                {
                    "type": "turn_end", "ts": "2026-12-19T09:00:00.300Z",
                    "elapsed_ms": 300, "streams": ["answer", "thought"], "is_diff": False,
                    "data": {},
                },
                {
                    "type": "diff_decision", "ts": "2026-12-19T09:00:01.000Z",
                    "elapsed_ms": 1100, "kind": "flush_tail", "held_tail": "",
                    "streams": ["answer"], "data": {"obsSeq": 1},
                },
                {
                    "type": "acp_send", "seq": 2, "ts": "2026-12-19T09:00:01.050Z",
                    "elapsed_ms": 1150, "kind": "agent_message_chunk", "streams": ["answer"],
                    "data": {"obsSeq": 1, "seq": 2, "text": "b", "cumulativeLen": 2},
                },
            ]
        )
        check(
            len(synthetic_steps) == 3
            and synthetic_steps[0]["kind"] == "db_change"
            and len(synthetic_steps[0]["decisions"]) == 1
            and len(synthetic_steps[0]["sends"]) == 1,
            "build_paired_steps pairs observation with obsSeq send and decision",
        )
        check(
            synthetic_steps[1]["kind"] == "turn_end"
            and synthetic_steps[2]["kind"] == "standalone"
            and synthetic_steps[2]["observation"] is None
            and len(synthetic_steps[2]["decisions"]) == 1
            and len(synthetic_steps[2]["sends"]) == 1
            and synthetic_steps[2]["sends"][0]["data"]["text"] == "b",
            "build_paired_steps gives standalone flush row without new DB change",
        )

        # --- Archive timestamp fallback ---
        stamp_dir = Path(tmp) / "stamp-test"
        stamp_dir.mkdir(parents=True)
        stamp_trace_path = stamp_dir / "20261219-090908-492-stamp1.jsonl"
        stamp_trace_path.write_text(
            json.dumps(
                {
                    "v": 1, "type": "observation_change", "elapsedMs": 10,
                    "turnId": "stamp1", "seq": 1, "obsSeq": 1, "source": "db",
                    "answer": "x", "answerChangeKind": "initial",
                    "thoughts": [], "thoughtChangeKind": "unchanged",
                }
            )
            + "\n",
            encoding="utf-8",
        )
        stamp_trace = analyze_trace(stamp_trace_path, "20261219-090908-492-stamp1")
        check(
            stamp_trace["started_at"] == "2026-12-19T09:09:08.492Z",
            "analyze_trace falls back to archive filename UTC timestamp",
        )
        check(
            read_trace_meta(stamp_trace_path)["started_at"] == "2026-12-19T09:09:08.492Z",
            "read_trace_meta falls back to archive filename UTC timestamp",
        )

        # --- log signature / trace toggle / symlink safety ---
        sig_before = log_signature(log_dir, trace_dir)
        sig_test_path = trace_dir / "20261220-160000-000-sigtest.jsonl"
        sig_test_path.write_text(
            json.dumps(
                {
                    "v": 1, "type": "turn_begin", "ts": make_stamp(xss_base, 0),
                    "elapsedMs": 0, "turnId": "sigtest", "obsSeq": 0,
                    "clientAdapter": "t3",
                }
            )
            + "\n",
            encoding="utf-8",
        )
        sig_after = log_signature(log_dir, trace_dir)
        check(sig_after != sig_before, "log_signature includes trace mtime/size changes")
        sig_test_path.unlink()

        check(trace_file_enabled(log_dir) is False, "trace toggle initially off")
        on_status = set_trace_toggle(log_dir, True, trace_dir)
        check(trace_file_enabled(log_dir) is True, "trace toggle on creates file")
        toggle_mode = stat.S_IMODE(trace_toggle_path(log_dir).stat().st_mode)
        check(toggle_mode == 0o600, "trace toggle file mode 0600")
        check(on_status["file_enabled"] is True and on_status["enabled"] is True, "trace status on")
        check(
            "file_path" not in json.dumps(on_status, ensure_ascii=False)
            and str(log_dir) not in json.dumps(on_status, ensure_ascii=False),
            "trace status omits absolute paths",
        )
        off_status = set_trace_toggle(log_dir, False, trace_dir)
        check(
            trace_file_enabled(log_dir) is False
            and not trace_toggle_path(log_dir).exists(),
            "trace toggle off removes file",
        )
        check(off_status["file_enabled"] is False, "trace status off")

        symlink_target = log_dir / "symlink-target.txt"
        symlink_target.write_text("keep", encoding="utf-8")
        toggle_link = trace_toggle_path(log_dir)
        os.symlink(symlink_target, toggle_link)
        symlink_rejected = False
        try:
            set_trace_toggle(log_dir, True, trace_dir)
        except TraceToggleError:
            symlink_rejected = True
        check(symlink_rejected, "trace toggle rejects symlink")
        check(toggle_link.is_symlink() and symlink_target.exists(), "trace toggle symlink untouched")
        toggle_link.unlink()

        sym_log = Path(tmp) / "sym-clear"
        sym_trace_dir = sym_log / "traces"
        sym_trace_dir.mkdir(parents=True)
        victim = sym_log / "victim.txt"
        victim.write_text("do not delete", encoding="utf-8")
        os.symlink(victim, sym_trace_dir / "evil.jsonl")
        check(clear_traces(sym_log, sym_trace_dir) == 0, "trace clear ignores symlink")
        check(victim.exists(), "trace clear does not follow symlink")

        # --- HTTP UI & API ---
        config = InspectorConfig(log_dir=log_dir, t3_logs=False, trace_dir=trace_dir)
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
            check(
                "本次新增" in index_text
                and "清空本次视图" in index_text
                and "查看历史记录" in index_text
                and "pageOpenedAt" in index_text,
                "HTTP UI has clean new-turns baseline and empty-state actions",
            )
            check(
                "从 Gemini 数据库 (DB) 抓取的数据" in index_text
                and "T3 Code 实际收到的数据" in index_text
                and "每次增量过程对照" in index_text
                and "data-step-filter" in index_text,
                "HTTP UI has side-by-side compare and step table",
            )
            check(
                "f21=" in index_text
                and "id-badge" in index_text
                and "思考条目黏连无换行" in index_text
                and "思考顺序漂移" in index_text,
                "HTTP UI exposes f21 count, thought messageId, glued and order-drift diagnostics",
            )
            check(
                "fmtLocalTime" in index_text
                and "Intl.DateTimeFormat" in index_text
                and ".replace('T', ' ')" not in index_text,
                "HTTP UI formats timestamps in browser local timezone",
            )
            check(
                "renderLayerChain" in index_text
                and "4 层因果链" in index_text
                and "[db] → [engine] → [presenter] → [acp]" in index_text
                and "零重排校验" in index_text
                and "状态增量 (f31)" in index_text
                and "工具调用" in index_text
                and "生成图片" in index_text
                and "step.kind === 'engine_event'" in index_text
                and "presenter_decisions" in index_text,
                "HTTP UI exposes 4-layer causal chain, zero-reflow check and engine/presenter hooks",
            )
            check(
                "轻量 AX" not in index_text
                and "replySourceMode" not in index_text
                and "lightweightAX" not in index_text
                and "tailHoldback" not in index_text,
                "HTTP UI has no legacy AX/reply-source views",
            )
            status, _, body = get("/api/turns")
            turns_json = json.loads(body)
            check(status == 200 and turns_json["total"] >= 4, "HTTP /api/turns")
            check(turns_json["real_count"] >= 1, "HTTP /api/turns real count")
            check(
                all(str(item.get("started_at") or "").endswith("Z") for item in turns_json["turns"]),
                "HTTP /api/turns started_at values are UTC Z strings",
            )
            check(
                all(isinstance(item.get("round_no"), int) and item["round_no"] >= 1 for item in turns_json["turns"]),
                "HTTP /api/turns assigns chronological round_no",
            )
            real_summary_early = next(
                (item for item in turns_json["turns"] if item["id"] == "20261220-090908-493-layered1"),
                None,
            )
            check(
                real_summary_early is not None
                and real_summary_early["db_answer_len"] == 6
                and real_summary_early["client_answer_len"] == 6
                and real_summary_early["has_layers"] is True
                and real_summary_early["status_chunks"] == 0
                and real_summary_early["presenter_drops"] == 1
                and real_summary_early["suppressed_status_drops"] == 1
                and real_summary_early["tool_calls"] == 1
                and real_summary_early["tool_call_chunks"] == 2
                and real_summary_early["db_images"] == 1
                and real_summary_early["emitted_images"] == 1
                and real_summary_early["remy_lines"] == 2
                and real_summary_early["client_adapter"] == "t3",
                "HTTP /api/turns exposes layered fields and DB/T3 answer lengths",
            )
            status, _, body = get("/api/turn/20261220-090908-493-layered1")
            turn_json = json.loads(body)
            check(status == 200 and turn_json["id"] == "20261220-090908-493-layered1", "HTTP /api/turn/<id>")
            check("file_path" not in turn_json, "HTTP turn JSON omits file_path")
            check("file_name" in turn_json, "HTTP turn JSON keeps file_name")
            check("alert(1)" not in json.dumps(turn_json, ensure_ascii=False), "HTTP turn default redaction")
            check(
                turn_json["has_trace"] is True
                and turn_json["answer_exact_match"] is True
                and turn_json["trace"]["comparison"]["answer_exact_match"] is True,
                "HTTP /api/turn attaches clean trace",
            )
            status, _, body = get("/api/turn/20261220-090908-493-layered1?show_titles=1")
            turn_revealed = json.loads(body)
            check(
                status == 200
                and "titleLen=33" in json.dumps(turn_revealed, ensure_ascii=False),
                "HTTP turn reveal keeps titleLen metadata",
            )
            status, _, body = get("/api/export/20261220-090908-493-layered1?show_titles=1")
            export_text = body.decode("utf-8")
            check(status == 200 and "titleLen=33" in export_text, "HTTP export includes titleLen")
            check("alert(1)" not in export_text, "HTTP export titleLen avoids plaintext XSS")
            status, _, body = get("/api/export/20261220-090908-493-layered1")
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

            status, _, body = get("/api/trace-status")
            trace_status_json = json.loads(body)
            check(status == 200, "HTTP /api/trace-status")
            check(
                all(
                    key in trace_status_json
                    for key in ("enabled", "env_enabled", "file_enabled", "trace_count")
                ),
                "HTTP trace status fields",
            )
            check(
                "file_path" not in body.decode("utf-8", errors="replace")
                and str(log_dir) not in body.decode("utf-8", errors="replace"),
                "HTTP trace status omits absolute paths",
            )
            check(trace_status_json["trace_count"] >= 5, "HTTP trace status trace_count")

            status, _, body = get("/api/trace/20261220-090908-493-layered1")
            trace_json = json.loads(body)
            trace_body_text = body.decode("utf-8", errors="replace")
            check(status == 200 and trace_json["id"] == "20261220-090908-493-layered1", "HTTP /api/trace/<id>")
            check("file_path" not in trace_json and str(log_dir) not in trace_body_text, "HTTP trace JSON omits paths")
            check("file_name" in trace_json, "HTTP trace JSON keeps file_name")
            check(trace_json["comparison"]["answer_exact_match"] is True, "HTTP trace exact match")
            check(trace_json["skipped_lines"] == 1, "HTTP trace malformed line resilience")
            check(len(trace_json["frames"]) >= 12, "HTTP trace frames present")
            check("alert(1)" not in trace_body_text, "HTTP trace does not leak unrelated alert")

            status, _, body = get("/api/turns")
            turns_with_trace = json.loads(body)
            real_summary = next(
                (
                    item
                    for item in turns_with_trace["turns"]
                    if item["id"] == "20261220-090908-493-layered1"
                ),
                None,
            )
            check(
                real_summary is not None
                and real_summary["has_trace"] is True
                and real_summary["trace_id"] == "20261220-090908-493-layered1",
                "HTTP /api/turns attaches trace badge",
            )
            check(
                real_summary is not None
                and real_summary["answer_exact_match"] is True
                and real_summary["prompt_preview"] == "测试提示词",
                "HTTP /api/turns trace metadata",
            )
            trace_only_summary = next(
                (
                    item
                    for item in turns_with_trace["turns"]
                    if item["id"] == "20261220-100000-000-mismatch1"
                ),
                None,
            )
            check(
                trace_only_summary is not None
                and trace_only_summary.get("trace_only") is True
                and trace_only_summary["has_trace"] is True
                and trace_only_summary["answer_exact_match"] is False,
                "HTTP /api/turns lists trace-only turn",
            )
            post_answer_summary = next(
                (
                    item
                    for item in turns_with_trace["turns"]
                    if item["id"] == "20261220-150000-000-postanswer1"
                ),
                None,
            )
            check(
                post_answer_summary is not None
                and post_answer_summary.get("post_answer_thought") is True
                and post_answer_summary.get("trace_id")
                == "20261220-150000-000-postanswer1",
                "HTTP /api/turns exposes post_answer_thought badge flag",
            )

            for bad_trace_path, expected_status in (
                ("/api/trace/..%2Fetc%2Fpasswd", 400),
                ("/api/trace/", 400),
                ("/api/trace/does-not-exist", 404),
            ):
                bad_status, _, bad_body = get(bad_trace_path)
                check(
                    bad_status == expected_status,
                    f"HTTP trace id validation: {bad_trace_path} -> {bad_status}",
                )
                bad_text = bad_body.decode("utf-8", errors="replace")
                check(
                    "/etc/passwd" not in bad_text and "root:" not in bad_text,
                    f"HTTP trace id validation leaks nothing: {bad_trace_path}",
                )

            status, _, body = get("/api/turn/20261220-123000-000-xss1")
            trace_only_turn = json.loads(body)
            check(
                status == 200
                and trace_only_turn.get("trace_only") is True
                and trace_only_turn["trace"]["id"] == "20261220-123000-000-xss1",
                "HTTP /api/turn/<trace-only-id> fallback",
            )
            check(
                "file_path" not in trace_only_turn
                and str(log_dir) not in json.dumps(trace_only_turn, ensure_ascii=False),
                "HTTP trace-only turn omits paths",
            )

            status, _, body = get("/api/export/20261220-123000-000-xss1")
            trace_export_text = body.decode("utf-8")
            check(status == 200 and "内容抓包对照" in trace_export_text, "HTTP trace export includes comparison")
            check(
                "&lt;script&gt;alert(9)&lt;/script&gt;" in trace_export_text
                and "<script>alert(9)</script>" not in trace_export_text,
                "HTTP trace export escapes script answer",
            )
            check(
                "&lt;img src=x onerror=alert(8)&gt;" in trace_export_text
                and "<img src=x" not in trace_export_text,
                "HTTP trace export escapes thought XSS",
            )

            import http.client

            def post(
                path: str,
                payload: Any,
                host: str | None = None,
                origin: str | None = None,
                sec_fetch_site: str | None = None,
                omit_origin: bool = False,
            ) -> tuple[int, dict[str, Any]]:
                conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
                headers = {"Content-Type": "application/json"}
                if host is not None:
                    headers["Host"] = host
                if not omit_origin and origin is not None:
                    headers["Origin"] = origin
                if sec_fetch_site is not None:
                    headers["Sec-Fetch-Site"] = sec_fetch_site
                conn.request("POST", path, body=json.dumps(payload), headers=headers)
                response = conn.getresponse()
                raw = response.read()
                conn.close()
                try:
                    parsed = json.loads(raw.decode("utf-8"))
                except Exception:
                    parsed = {}
                return response.status, parsed

            good_host = f"127.0.0.1:{port}"
            good_origin = f"http://127.0.0.1:{port}"
            localhost_host = f"localhost:{port}"
            localhost_origin = f"http://localhost:{port}"

            csrf_origin_status, _ = post(
                "/api/trace-toggle", {"enabled": True}, origin="http://evil.example"
            )
            check(csrf_origin_status == 403, "HTTP trace-toggle rejects bad Origin")
            csrf_missing_origin_status, _ = post(
                "/api/trace-toggle",
                {"enabled": True},
                host=good_host,
                omit_origin=True,
            )
            check(
                csrf_missing_origin_status == 403,
                "HTTP trace-toggle rejects missing Origin",
            )
            clear_missing_origin_status, _ = post(
                "/api/trace-clear",
                {},
                host=good_host,
                omit_origin=True,
            )
            check(
                clear_missing_origin_status == 403,
                "HTTP trace-clear rejects missing Origin",
            )
            csrf_cross_site_status, _ = post(
                "/api/trace-toggle",
                {"enabled": True},
                host=good_host,
                origin=good_origin,
                sec_fetch_site="cross-site",
            )
            check(
                csrf_cross_site_status == 403,
                "HTTP trace-toggle rejects Sec-Fetch-Site cross-site",
            )
            clear_cross_site_status, _ = post(
                "/api/trace-clear",
                {},
                host=good_host,
                origin=good_origin,
                sec_fetch_site="cross-site",
            )
            check(
                clear_cross_site_status == 403,
                "HTTP trace-clear rejects Sec-Fetch-Site cross-site",
            )
            csrf_host_status, _ = post(
                "/api/trace-toggle", {"enabled": True}, host="evil.example"
            )
            check(csrf_host_status == 403, "HTTP trace-toggle rejects bad Host")
            toggle_on_status, toggle_on_body = post(
                "/api/trace-toggle",
                {"enabled": True},
                host=good_host,
                origin=good_origin,
            )
            check(
                toggle_on_status == 200 and toggle_on_body.get("file_enabled") is True,
                "HTTP trace-toggle on",
            )
            check(trace_file_enabled(log_dir) is True, "HTTP trace-toggle creates toggle file")
            bad_body_status, _ = post(
                "/api/trace-toggle",
                {"enabled": "yes"},
                host=good_host,
                origin=good_origin,
            )
            check(bad_body_status == 400, "HTTP trace-toggle rejects non-bool body")
            toggle_off_status, toggle_off_body = post(
                "/api/trace-toggle",
                {"enabled": False},
                host=localhost_host,
                origin=localhost_origin,
            )
            check(
                toggle_off_status == 200 and toggle_off_body.get("file_enabled") is False,
                "HTTP trace-toggle off",
            )
            check(trace_file_enabled(log_dir) is False, "HTTP trace-toggle removes toggle file")

            clear_csrf_status, _ = post(
                "/api/trace-clear", {}, origin="http://evil.example"
            )
            check(clear_csrf_status == 403, "HTTP trace-clear rejects bad Origin")
            clear_status, clear_body = post(
                "/api/trace-clear",
                {},
                host=good_host,
                origin=good_origin,
            )
            check(
                clear_status == 200 and clear_body.get("removed", 0) >= 5,
                "HTTP trace-clear removes trace files",
            )
            check(
                not real_trace_path.exists() and not (log_dir / "last-trace.jsonl").exists(),
                "HTTP trace-clear deletes archives and last-trace",
            )
            after_clear_status, _, _ = get("/api/trace/20261220-090908-493-layered1")
            check(after_clear_status == 404, "HTTP trace missing after clear returns 404")
            status, _, body = get("/api/trace-status")
            after_clear_status_json = json.loads(body)
            check(
                after_clear_status_json["trace_count"] == 0,
                "HTTP trace status count zero after clear",
            )
        finally:
            server.shutdown()
            server.server_close()

        # --- CLI trace controls ---
        cli_log = Path(tmp) / "cli-log"
        cli_trace_dir = cli_log / "traces"
        cli_trace_dir.mkdir(parents=True)
        cli_base_time = datetime(2026, 12, 20, 14, 30, 0, tzinfo=timezone.utc)
        cli_events = [
            trace_begin(cli_base_time, "cli1", preview="你好"),
            obs_event(
                cli_base_time, "cli1", 1, 1000,
                answer="你好", thoughts=["想"],
                completion_signal="complete", activity=1, operations=1, f21=1,
            ),
            {
                "v": 1, "type": "acp_send", "ts": make_stamp(cli_base_time, 1100),
                "elapsedMs": 1100, "turnId": "cli1", "seq": 1,
                "kind": "agent_message_chunk", "text": "你好",
                "deltaLen": 2, "cumulativeLen": 2, "reflowed": False,
                "obsSeq": 1, "messageId": "msg-1", "source": None,
            },
            trace_end(
                cli_base_time, "cli1", 2000,
                db_answer="你好",
                client_answer="你好",
                db_thoughts=["想"],
                client_thoughts="想",
                thought_chunks=0,
                answer_chunks=1,
                reflow_count=0,
                completion_signal="complete",
                activity=1,
                operations=1,
                drift=False,
            ),
        ]
        cli_trace_path = cli_trace_dir / "20261220-143000-000-cli1.jsonl"
        cli_trace_path.write_text(
            "\n".join(json.dumps(ev, ensure_ascii=False) for ev in cli_events) + "\n",
            encoding="utf-8",
        )
        cli_base = [
            sys.executable,
            script,
            "--log-dir",
            str(cli_log),
            "--trace-dir",
            str(cli_trace_dir),
        ]
        trace_on_proc = subprocess.run(
            cli_base + ["--trace-on"], capture_output=True, text=True, timeout=30
        )
        check(
            trace_on_proc.returncode == 0 and "已开启内容抓包" in trace_on_proc.stdout,
            "CLI --trace-on",
        )
        check(trace_file_enabled(cli_log) is True, "CLI --trace-on creates toggle file")
        trace_off_proc = subprocess.run(
            cli_base + ["--trace-off"], capture_output=True, text=True, timeout=30
        )
        check(
            trace_off_proc.returncode == 0 and "已关闭内容抓包" in trace_off_proc.stdout,
            "CLI --trace-off",
        )
        check(trace_file_enabled(cli_log) is False, "CLI --trace-off removes toggle file")
        trace_latest_proc = subprocess.run(
            cli_base + ["--trace-latest"], capture_output=True, text=True, timeout=30
        )
        check(
            trace_latest_proc.returncode == 0
            and "ACP 内容抓包报告" in trace_latest_proc.stdout
            and "正文一致性 : ✅ 一致" in trace_latest_proc.stdout,
            "CLI --trace-latest report",
        )
        check(
            "完全一致" in trace_latest_proc.stdout
            and "agent_message_chunk" in trace_latest_proc.stdout
            and "零重排校验 : ✅ 零重排" in trace_latest_proc.stdout,
            "CLI --trace-latest exact text, diff and zero-reflow check",
        )
        trace_clear_proc = subprocess.run(
            cli_base + ["--trace-clear"], capture_output=True, text=True, timeout=30
        )
        check(
            trace_clear_proc.returncode == 0
            and "已清空内容抓包记录" in trace_clear_proc.stdout
            and "删除 1 个文件" in trace_clear_proc.stdout,
            "CLI --trace-clear",
        )
        check(not cli_trace_path.exists(), "CLI --trace-clear removes trace files")

    # --- Tail-anchor resync log translation, holdback clearing, and downgraded answer_mismatch ---
    resync_log_evt = parse_line(
        "2026-12-20T01:00:01.200Z +01200ms [engine] turnId=resync1 obsSeq=5 diff_decision kind=resync stream=answer shared=244 prevEmitted=1520 curLen=1580 emittedLen=1560 authLen=1580 held=20 flushedChars=0 reason=resync reflow=0",
        5,
    )
    check(resync_log_evt is not None, "resync diff_decision line parsed")
    resync_log_text = translate_event(resync_log_evt, False) if resync_log_evt else ""
    check("尾部锚点重同步" in resync_log_text, f"resync log translated: {resync_log_text}")

    resync_frames = [
        {"type": "diff_decision", "stream": "answer", "kind": "holdback", "held_tail": "pending tail", "elapsed_ms": 100},
        {"type": "diff_decision", "stream": "answer", "kind": "resync", "held_tail": "", "elapsed_ms": 300},
    ]
    resync_comparison = {
        "final": True,
        "answer_exact_match": False,
        "db_answer": "Header [invalid URL] body tail",
        "client_answer": "Header Gemini.app body tail",
        "db_answer_len": 30,
        "client_answer_len": 27,
        "reflow_count": 0,
    }
    resync_anomalies = detect_trace_anomalies(
        frames=resync_frames,
        comparison=resync_comparison,
        observations=[],
        diff_decisions=[{"kind": "holdback", "stream": "answer"}, {"kind": "resync", "stream": "answer"}],
        acp_sends=[],
        turn_end={"stop_reason": "end_turn"},
    )
    resync_codes = {a["code"]: a for a in resync_anomalies}
    check("held_tail_unreleased" not in resync_codes, f"resync clears pending holdback: {resync_anomalies}")
    check("answer_mismatch" in resync_codes, f"resync answer_mismatch present: {resync_anomalies}")
    check(
        resync_codes["answer_mismatch"]["severity"] == "warn",
        f"resync downgrades answer_mismatch to warn: {resync_codes['answer_mismatch']}",
    )
    check(
        "resync" in resync_codes["answer_mismatch"]["detail"],
        f"resync note in detail: {resync_codes['answer_mismatch']}",
    )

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
    parser.add_argument(
        "--trace-dir",
        default=None,
        help="内容抓包目录（默认 GEMINI_TASK_ACP_TRACE_DIR 或 <log-dir>/traces）",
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
    parser.add_argument("--trace-on", action="store_true", help="开启内容抓包（写入 <log-dir>/trace-content.enabled，无需重启 T3 Code）")
    parser.add_argument("--trace-off", action="store_true", help="关闭内容抓包（移除 <log-dir>/trace-content.enabled）")
    parser.add_argument("--trace-clear", action="store_true", help="清空内容抓包记录")
    parser.add_argument("--trace-latest", action="store_true", help="查看最新内容抓包的逐帧中文报告")
    parser.add_argument("--trace-follow", action="store_true", help="实时跟踪 last-trace.jsonl 的逐帧内容")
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
    trace_dir = Path(args.trace_dir).expanduser() if args.trace_dir else None
    provider_dir = DEFAULT_PROVIDER_LOG_DIR
    config = InspectorConfig(
        log_dir=log_dir,
        show_titles=args.show_titles,
        t3_logs=not args.no_t3_logs,
        provider_log_dir=provider_dir,
        trace_dir=trace_dir,
    )

    trace_action_done = False
    if args.trace_on:
        try:
            set_trace_toggle(log_dir, True, trace_dir)
        except TraceToggleError as error:
            print(f"开启内容抓包失败：{error}", file=sys.stderr)
            return 1
        print(f"已开启内容抓包：{trace_toggle_path(log_dir)}（无需重启 T3 Code）")
        trace_action_done = True
    if args.trace_off:
        try:
            set_trace_toggle(log_dir, False, trace_dir)
        except TraceToggleError as error:
            print(f"关闭内容抓包失败：{error}", file=sys.stderr)
            return 1
        note = "（注意：环境变量仍开启内容抓包）" if trace_env_enabled() else ""
        print(f"已关闭内容抓包：已移除 {trace_toggle_path(log_dir)}（零明文模式）{note}")
        trace_action_done = True
    if args.trace_clear:
        removed = clear_traces(log_dir, trace_dir)
        print(f"已清空内容抓包记录：删除 {removed} 个文件")
        trace_action_done = True
    if trace_action_done and not (
        args.trace_latest
        or args.trace_follow
        or args.follow
        or args.latest
        or args.file
        or args.export
        or args.json
        or args.open
    ):
        return 0

    if args.trace_follow:
        target_trace_dir = resolve_trace_dir(log_dir, trace_dir)
        follow_candidates = [
            resolve_last_trace_path(log_dir, trace_dir),
            log_dir / TRACE_LAST_NAME,
            target_trace_dir / TRACE_LAST_NAME,
        ]
        follow_path = next(
            (candidate for candidate in follow_candidates if _regular_file_nofollow(candidate)),
            None,
        )
        if follow_path is None:
            follow_path = (
                resolve_last_trace_path(log_dir, trace_dir)
                if os.environ.get("GEMINI_TASK_ACP_TRACE_DIR")
                else (log_dir / TRACE_LAST_NAME)
            )
        try:
            follow_trace(follow_path, show_titles=args.show_titles)
        except KeyboardInterrupt:
            print("\n已停止跟踪内容抓包。")
        return 0

    if args.trace_latest:
        chosen_trace = choose_latest_trace(log_dir, trace_dir)
        if chosen_trace is None:
            print(f"未找到内容抓包文件：{resolve_trace_dir(log_dir, trace_dir)}", file=sys.stderr)
            return 1
        trace_id, trace_path = chosen_trace
        trace = analyze_trace(
            trace_path, trace_id=trace_id, log_dir=log_dir, trace_dir=trace_dir
        )
        if args.json:
            print(json.dumps(trace, ensure_ascii=False, indent=2))
            return 0
        print_trace_report(trace)
        return 0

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
        attach_trace_to_turn(turn, log_dir, trace_dir)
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
