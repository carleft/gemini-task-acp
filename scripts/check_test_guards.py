#!/usr/bin/env python3
"""Static unit-test guards for gemini-task-acp (stdlib only)."""

from __future__ import annotations

import importlib.util
import re
import sys
from collections import deque
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
TESTS_DIR = REPO_ROOT / "Tests" / "geminiTaskACPTests"
MAIN_SWIFT = REPO_ROOT / "Tests" / "main.swift"

DESIGN_GUARDS = REPO_ROOT / "scripts" / "check_design_guards.py"
_spec = importlib.util.spec_from_file_location("check_design_guards", DESIGN_GUARDS)
_mod = importlib.util.module_from_spec(_spec)
assert _spec.loader is not None
_spec.loader.exec_module(_mod)
strip_comments = _mod.strip_comments

SUITE_MAIN_RE = re.compile(
    r'\(\s*"([^"]+)"\s*,\s*\{\s*try\s+(\w+)\(\)\.runAll\(\)\s*\}\s*\)'
)
TYPE_DECL_RE = re.compile(r"\b(?:final\s+)?(?:class|struct)\s+(\w+)\b")
RUN_ALL_RE = re.compile(r"\bfunc\s+runAll\s*\(")
METHOD_RE = re.compile(r"\bfunc\s+(\w+)\s*\(")
ZERO_ARG_TEST_CALL_RE = re.compile(r"\b(test\w*)\s*\(\s*\)")

IDENT_RE = re.compile(r"\b[A-Za-z_][A-Za-z0-9_]*\b")


def split_brace_body(source: str, open_brace: int) -> tuple[str, int] | None:
    depth = 0
    i = open_brace
    n = len(source)
    while i < n:
        ch = source[i]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return source[open_brace + 1 : i], i + 1
        i += 1
    return None


def extract_type_methods(raw: str, type_name: str) -> dict[str, str]:
    """Map method name -> body for methods at class/extension brace depth 1."""
    methods: dict[str, str] = {}
    code = strip_comments(raw, strip_strings=True)
    pattern = re.compile(
        rf"(?:final\s+)?(?:class|struct)\s+{re.escape(type_name)}\b|"
        rf"extension\s+{re.escape(type_name)}\b"
    )
    pos = 0
    while pos < len(code):
        match = pattern.search(code, pos)
        if not match:
            break
        brace = code.find("{", match.end())
        if brace < 0:
            break
        block = split_brace_body(code, brace)
        if block is None:
            break
        body, next_pos = block
        pos = next_pos
        depth = 0
        i = 0
        while i < len(body):
            if body[i] == "{":
                depth += 1
                i += 1
                continue
            if body[i] == "}":
                depth -= 1
                i += 1
                continue
            if depth == 0:
                fn = METHOD_RE.match(body, i)
                if fn:
                    name = fn.group(1)
                    sig_end = body.find("{", fn.end())
                    if sig_end < 0:
                        i = fn.end()
                        continue
                    fn_body = split_brace_body(body, sig_end)
                    if fn_body:
                        methods[name] = fn_body[0]
                        i = fn_body[1]
                        continue
            i += 1
    return methods


def reachable_test_methods(methods: dict[str, str]) -> set[str]:
    run_all_body = methods.get("runAll")
    if run_all_body is None:
        return set()
    test_names = {name for name in methods if name.startswith("test")}
    reached: set[str] = set()
    queue: deque[str] = deque(["runAll"])
    seen: set[str] = set()
    while queue:
        name = queue.popleft()
        if name in seen or name not in methods:
            continue
        seen.add(name)
        body = methods[name]
        for token in IDENT_RE.findall(body):
            if token in test_names and token not in reached:
                reached.add(token)
                queue.append(token)
    return reached


def zero_arg_test_calls_in_run_all(methods: dict[str, str]) -> list[str]:
    run_all_body = methods.get("runAll")
    if run_all_body is None:
        return []
    counts: dict[str, int] = {}
    for match in ZERO_ARG_TEST_CALL_RE.finditer(run_all_body):
        name = match.group(1)
        if name.startswith("test"):
            counts[name] = counts.get(name, 0) + 1
    return sorted(name for name, count in counts.items() if count > 1)


def balanced_call_text(source: str, open_paren: int) -> tuple[str, int] | None:
    depth = 0
    j = open_paren
    n = len(source)
    while j < n:
        ch = source[j]
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return source[open_paren : j + 1], j + 1
        j += 1
    return None


def find_unstubbed_submit_calls(stripped_tests: str, rel: str) -> list[str]:
    violations: list[str] = []
    func_pat = re.compile(r"\bfunc\s+\w+\s*\([^)]*\)\s*(?:throws\s*)?(?:->[^{]+)?\{")
    submit_pat = re.compile(r"\.submit\s*\(")
    live_pat = re.compile(r"\bLiveGeminiAXDriver\s*\(")
    for func_match in func_pat.finditer(stripped_tests):
        body = split_brace_body(stripped_tests, func_match.end() - 1)
        if body is None:
            continue
        func_body, _ = body
        if not live_pat.search(func_body):
            continue
        pos = 0
        while True:
            submit_match = submit_pat.search(func_body, pos)
            if not submit_match:
                break
            open_paren = submit_match.end() - 1
            parsed = balanced_call_text(func_body, open_paren)
            if parsed is None:
                break
            call_text, pos = parsed
            if "performSubmit:" not in call_text:
                offset = func_match.start() + submit_match.start()
                line = stripped_tests.count("\n", 0, offset) + 1
                violations.append(
                    f"{rel}:{line}: unstubbed LiveGeminiAXDriver.submit(...) (missing performSubmit:)"
                )
    return violations


def suite_types_with_run_all() -> dict[str, Path]:
    suites: dict[str, Path] = {}
    for path in sorted(TESTS_DIR.glob("*.swift")):
        raw = path.read_text(encoding="utf-8")
        code = strip_comments(raw, strip_strings=False)
        for match in TYPE_DECL_RE.finditer(code):
            type_name = match.group(1)
            if extract_type_methods(raw, type_name).get("runAll") is not None:
                suites[type_name] = path
    return suites


def registered_suites() -> tuple[dict[str, str], list[str]]:
    text = MAIN_SWIFT.read_text(encoding="utf-8")
    mapping: dict[str, str] = {}
    duplicate_names: list[str] = []
    seen_names: set[str] = set()
    for name, type_name in SUITE_MAIN_RE.findall(text):
        if name in seen_names:
            duplicate_names.append(name)
        seen_names.add(name)
        mapping[type_name] = name
    return mapping, duplicate_names


def main() -> int:
    violations: list[str] = []

    registered, dup_names = registered_suites()
    violations.extend(f"Tests/main.swift: duplicate suite registration {name!r}" for name in dup_names)

    discovered = suite_types_with_run_all()
    for type_name, path in sorted(discovered.items()):
        if type_name not in registered:
            violations.append(f"{path.relative_to(REPO_ROOT)}: {type_name} defines runAll but is not registered in Tests/main.swift")

    for type_name in sorted(registered):
        if type_name not in discovered:
            violations.append(f"Tests/main.swift: registered suite type {type_name} has no runAll in geminiTaskACPTests")

    for type_name, path in sorted(discovered.items()):
        raw = path.read_text(encoding="utf-8")
        methods = extract_type_methods(raw, type_name)
        test_methods = {name for name in methods if name.startswith("test")}
        reached = reachable_test_methods(methods)
        for name in sorted(test_methods - reached):
            violations.append(
                f"{path.relative_to(REPO_ROOT)}: {type_name}.{name}() is not reachable from runAll"
            )
        for dup in zero_arg_test_calls_in_run_all(methods):
            violations.append(f"{path.relative_to(REPO_ROOT)}: runAll invokes {dup}() more than once")

    tests_stripped_parts: list[str] = []
    for path in sorted((REPO_ROOT / "Tests").rglob("*.swift")):
        raw = path.read_text(encoding="utf-8")
        rel = str(path.relative_to(REPO_ROOT))
        stripped = strip_comments(raw, strip_strings=True)
        tests_stripped_parts.append(stripped)
        violations.extend(find_unstubbed_submit_calls(stripped, rel))

    if violations:
        print(f"Test guards FAILED: {len(violations)} violation(s) found:", file=sys.stderr)
        for item in violations:
            print(f"  {item}", file=sys.stderr)
        return 1

    print(
        f"Test guards OK: 0 violations across {len(discovered)} suites "
        f"({len(tests_stripped_parts)} Swift test files checked)."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())