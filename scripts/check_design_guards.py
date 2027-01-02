#!/usr/bin/env python3
"""Static design-invariant guards for gemini-task-acp.

Verifies lightweight architectural and safety invariants that complement
scripts/check_architecture_dag.py. Uses only the Python 3 standard library.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
SOURCES_DIR = REPO_ROOT / "Sources"
KIT_DIR = SOURCES_DIR / "GeminiTaskACPKit"

SQLITE_WRAPPER_REL = "Sources/GeminiTaskACPKit/Storage/SQLiteSupport.swift"
RUNTIME_CONFIG_REL = "Sources/GeminiTaskACPKit/Support/RuntimeConfig.swift"

FORBIDDEN_NETWORK_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("URLSession", re.compile(r"\bURLSession\b")),
    ("NWConnection", re.compile(r"\bNWConnection\b")),
    ("import Network", re.compile(r"\bimport\s+Network\b")),
    ("CFSocket", re.compile(r"\bCFSocket\b")),
    ("CFStream", re.compile(r"\bCFStream\b")),
)

PRINT_RE = re.compile(r"(?:(?<!\.)(?<!func )\b(?:print|debugPrint)|\bSwift\.(?:print|debugPrint))\s*\(")
SQLITE_OPEN_RE = re.compile(r"\bsqlite3_open[a-zA-Z0-9_]*\b")
SQLITE_WRITE_FLAGS_RE = re.compile(r"\b(?:SQLITE_OPEN_READWRITE|SQLITE_OPEN_CREATE)\b")

T3_FORBIDDEN_LAYERS = ("Driver", "Storage", "Core", "Support", "Media", "CLI", "ACP")
T3_ALLOWED_FILES = {"Sources/GeminiTaskACPKit/Driver/MockAgentDriver.swift"}
T3_IDENTIFIER_RE = re.compile(
    r"\b(?:T3CodeClientAdapter|T3CodeTurnPresenter|T3PromptMode|isT3ScratchDirectory)\b|T3CODE_"
)
T3_LITERAL_ACP_RE = re.compile(
    r"""==\s*["']t3["']|!=\s*["']t3["']|=\s*["']t3["']|["']t3["']\s*==|["']t3["']\s*!="""
)
T3_ADAPTER_ID_ACP_RE = re.compile(r"\bt3AdapterID\b")
T3_SWITCH_ACP_RE = re.compile(
    r"""switch\s*\([^)]*\)\s*\{[^}]*\bcase\s+["']t3["']"""
    r"""|case\s+["']t3["']\s*[:,]""",
    re.MULTILINE,
)

DELETE_ON_CLOSE_EMPTY_DEFAULT_RE = re.compile(
    r"func\s+deleteOnClosePolicy\b[\s\S]{0,600}?"
    r"cleaned\(environment\[deleteOnCloseKey\]\)[\s\S]{0,300}?"
    r"UserConfig[\s\S]{0,120}?\.deleteOnClose[\s\S]{0,120}?"
    r"else\s*\{\s*return\s+\.off\b",
    re.MULTILINE,
)
DELETE_ON_CLOSE_UNKNOWN_DEFAULT_RE = re.compile(
    r"default\s*:\s*(?:onUnknown\?\([^)]*\)\s*)?return\s+\.off\b",
    re.MULTILINE,
)

FORBIDDEN_ROOT_MANIFESTS = (
    "Package.swift",
    "Package.resolved",
    "Podfile",
    "Cartfile",
    "Cargo.toml",
    "pyproject.toml",
    "package.json",
)


def strip_comments(source: str, *, strip_strings: bool) -> str:
    """Strip Swift comments (and optionally string literals) while preserving line numbers."""
    out: list[str] = []
    n = len(source)
    i = 0

    while i < n:
        ch = source[i]

        # Single-line comment: // ...
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            i += 2
            while i < n and source[i] != "\n":
                i += 1
            continue

        # Nested block comment: /* ... */
        if ch == "/" and i + 1 < n and source[i + 1] == "*":
            depth = 1
            i += 2
            while i < n and depth > 0:
                if source[i] == "/" and i + 1 < n and source[i + 1] == "*":
                    depth += 1
                    i += 2
                elif source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    depth -= 1
                    i += 2
                else:
                    if source[i] == "\n":
                        out.append("\n")
                    i += 1
            out.append(" ")
            continue

        # Raw or standard string literal: #*"..."#* or #*"""..."""#*
        if ch == "#" or ch == '"':
            j = i
            hashes = 0
            while j < n and source[j] == "#":
                hashes += 1
                j += 1
            if j < n and source[j] == '"':
                is_multiline = source[j : j + 3] == '"""'
                delim = '"""' if is_multiline else '"'
                close_seq = delim + ("#" * hashes)
                start = i
                i = j + len(delim)
                if strip_strings:
                    out.append(" ")
                while i < n:
                    if source[i] == "\\" and source[i + 1 : i + 1 + hashes] == ("#" * hashes):
                        step = 1 + hashes
                        if i + step < n:
                            if strip_strings and source[i + step] == "\n":
                                out.append("\n")
                            i += step + 1
                            continue
                    if source.startswith(close_seq, i):
                        i += len(close_seq)
                        break
                    if strip_strings and source[i] == "\n":
                        out.append("\n")
                    i += 1
                if not strip_strings:
                    out.append(source[start:i])
                continue
            if ch == "#":
                out.append(ch)
                i += 1
                continue

        out.append(ch)
        i += 1

    return "".join(out)


def check_sqlite_readonly(
    swift_files: list[Path],
    code_only_cache: dict[Path, str],
    no_comments_cache: dict[Path, str],
) -> list[str]:
    violations: list[str] = []
    wrapper_path = REPO_ROOT / SQLITE_WRAPPER_REL
    if not wrapper_path.is_file():
        violations.append(f"{SQLITE_WRAPPER_REL}:1: [sqlite] missing required SQLite wrapper")
    else:
        wrapper_text = no_comments_cache[wrapper_path]
        if "SQLITE_OPEN_READONLY" not in wrapper_text:
            violations.append(f"{SQLITE_WRAPPER_REL}:1: [sqlite] missing SQLITE_OPEN_READONLY")
        if "SQLITE_OPEN_URI" not in wrapper_text:
            violations.append(f"{SQLITE_WRAPPER_REL}:1: [sqlite] missing SQLITE_OPEN_URI")
        if "mode=ro" not in wrapper_text:
            violations.append(f"{SQLITE_WRAPPER_REL}:1: [sqlite] missing mode=ro URI parameter")
        if "PRAGMA query_only = ON" not in wrapper_text:
            violations.append(f"{SQLITE_WRAPPER_REL}:1: [sqlite] missing PRAGMA query_only = ON")

    for path in swift_files:
        rel = path.relative_to(REPO_ROOT).as_posix()
        lines = code_only_cache[path].splitlines()
        for lineno, line in enumerate(lines, start=1):
            if SQLITE_OPEN_RE.search(line) and rel != SQLITE_WRAPPER_REL:
                violations.append(
                    f"{rel}:{lineno}: [sqlite] sqlite3_open* is only allowed in {SQLITE_WRAPPER_REL}"
                )
            write_flag = SQLITE_WRITE_FLAGS_RE.search(line)
            if write_flag:
                violations.append(
                    f"{rel}:{lineno}: [sqlite] forbidden write flag `{write_flag.group(0)}`"
                )
    return violations


def check_no_network_apis(swift_files: list[Path], code_only_cache: dict[Path, str]) -> list[str]:
    violations: list[str] = []
    for path in swift_files:
        rel = path.relative_to(REPO_ROOT).as_posix()
        lines = code_only_cache[path].splitlines()
        for lineno, line in enumerate(lines, start=1):
            for label, pattern in FORBIDDEN_NETWORK_PATTERNS:
                if pattern.search(line):
                    violations.append(f"{rel}:{lineno}: [network] forbidden API `{label}`")
    return violations


def check_no_bare_print(swift_files: list[Path], code_only_cache: dict[Path, str]) -> list[str]:
    violations: list[str] = []
    for path in swift_files:
        rel = path.relative_to(REPO_ROOT).as_posix()
        lines = code_only_cache[path].splitlines()
        for lineno, line in enumerate(lines, start=1):
            if PRINT_RE.search(line):
                violations.append(
                    f"{rel}:{lineno}: [stdout] bare print() is forbidden (use StderrLog or TurnLog)"
                )
    return violations


def check_t3_isolation(no_comments_cache: dict[Path, str]) -> list[str]:
    violations: list[str] = []
    for layer in T3_FORBIDDEN_LAYERS:
        layer_dir = KIT_DIR / layer
        if not layer_dir.is_dir():
            continue
        for path in sorted(layer_dir.rglob("*.swift")):
            rel = path.relative_to(REPO_ROOT).as_posix()
            if rel in T3_ALLOWED_FILES:
                continue
            lines = no_comments_cache[path].splitlines()
            for lineno, line in enumerate(lines, start=1):
                match = T3_IDENTIFIER_RE.search(line)
                if match:
                    violations.append(
                        f"{rel}:{lineno}: [t3-isolation] forbidden T3 identifier `{match.group(0)}` in {layer}/"
                    )
                if layer == "ACP":
                    literal = T3_LITERAL_ACP_RE.search(line)
                    if literal:
                        violations.append(
                            f"{rel}:{lineno}: [t3-isolation] forbidden client literal id branching `{literal.group(0)}` in ACP/"
                        )
                    if T3_ADAPTER_ID_ACP_RE.search(line):
                        violations.append(
                            f"{rel}:{lineno}: [t3-isolation] forbidden ClientAdapterRegistry.t3AdapterID reference in ACP/"
                        )
                    if T3_SWITCH_ACP_RE.search(line):
                        violations.append(
                            f"{rel}:{lineno}: [t3-isolation] forbidden switch/case client id branching in ACP/"
                        )
    return violations


def check_delete_on_close_default(no_comments_cache: dict[Path, str]) -> list[str]:
    config_path = REPO_ROOT / RUNTIME_CONFIG_REL
    if not config_path.is_file():
        return [f"{RUNTIME_CONFIG_REL}:1: [delete-on-close] missing RuntimeConfig.swift"]
    text = no_comments_cache[config_path]
    if not DELETE_ON_CLOSE_EMPTY_DEFAULT_RE.search(text):
        return [
            f"{RUNTIME_CONFIG_REL}:1: [delete-on-close] deleteOnClosePolicy must return .off when env is empty"
        ]
    if not DELETE_ON_CLOSE_UNKNOWN_DEFAULT_RE.search(text):
        return [
            f"{RUNTIME_CONFIG_REL}:1: [delete-on-close] deleteOnClosePolicy must return .off for unknown values"
        ]
    return []


def check_no_dependency_manifests() -> list[str]:
    violations: list[str] = []
    for name in FORBIDDEN_ROOT_MANIFESTS:
        if (REPO_ROOT / name).exists():
            violations.append(
                f"{name}:1: [zero-deps] forbidden package/dependency manifest at repo root "
                "(swiftc-only build; see docs/decisions.md §7)"
            )
    return violations


def main() -> int:
    if not SOURCES_DIR.is_dir():
        print(f"error: Sources directory not found at {SOURCES_DIR}", file=sys.stderr)
        return 1

    swift_files = sorted(SOURCES_DIR.rglob("*.swift"))
    code_only_cache: dict[Path, str] = {}
    no_comments_cache: dict[Path, str] = {}
    for path in swift_files:
        raw = path.read_text(encoding="utf-8")
        code_only_cache[path] = strip_comments(raw, strip_strings=True)
        no_comments_cache[path] = strip_comments(raw, strip_strings=False)

    violations: list[str] = []
    violations.extend(check_sqlite_readonly(swift_files, code_only_cache, no_comments_cache))
    violations.extend(check_no_network_apis(swift_files, code_only_cache))
    violations.extend(check_no_bare_print(swift_files, code_only_cache))
    violations.extend(check_t3_isolation(no_comments_cache))
    violations.extend(check_delete_on_close_default(no_comments_cache))
    violations.extend(check_no_dependency_manifests())

    if violations:
        print(f"Design guards FAILED: {len(violations)} violation(s) found:", file=sys.stderr)
        for item in violations:
            print(f"  {item}", file=sys.stderr)
        return 1

    print(
        f"Design guards OK: 0 violations across {len(swift_files)} Swift files (6 rules checked)."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
