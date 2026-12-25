"""Markdown format linting, thought line helpers, and leak detectors for live E2E."""

from __future__ import annotations

import re
from typing import Any, Optional

_DATA_IMAGE_RE = re.compile(r"data:image/[A-Za-z0-9.+-]+;base64,", re.IGNORECASE)
_BASE64_RUN_RE = re.compile(r"[A-Za-z0-9+/]{200,}={0,2}")
_BASE64_KEYS = ("data", "imageData", "imageDataBase64", "base64", "image_data")


def detect_trace_base64_leaks(value: Any) -> list[str]:
    """Detect raw image payloads that must never appear in trace/log output."""
    leaks: list[str] = []
    if isinstance(value, str):
        if _DATA_IMAGE_RE.search(value):
            leaks.append("data:image/ prefix")
        match = _BASE64_RUN_RE.search(value)
        if match:
            leaks.append(f"overlong base64 string ({len(match.group(0))} chars)")
        return leaks

    def walk(item: Any, path: str = "") -> None:
        if isinstance(item, dict):
            for key, child in item.items():
                child_path = f"{path}.{key}" if path else str(key)
                if isinstance(child, str):
                    if str(key) in _BASE64_KEYS and len(child) >= 32:
                        leaks.append(f"{child_path} ({len(child)} chars)")
                    if _DATA_IMAGE_RE.search(child):
                        leaks.append(f"{child_path} contains data:image/")
                    match = _BASE64_RUN_RE.search(child)
                    if match:
                        leaks.append(
                            f"{child_path} contains overlong base64 string ({len(match.group(0))} chars)"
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
