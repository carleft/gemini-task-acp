#!/usr/bin/env python3
"""Static architecture DAG guard for Sources/GeminiTaskACPKit.

Scans top-level non-private Swift symbols across the 8 architecture layers and
verifies that cross-layer references strictly follow the allowed DAG edges.
Comments and string literals are stripped while preserving line numbers.
"""

from __future__ import annotations

import argparse
import re
import sys
from collections import defaultdict
from pathlib import Path

LAYERS = (
    "Support",
    "Core",
    "Storage",
    "Driver",
    "Media",
    "Adapters",
    "ACP",
    "CLI",
)

ALLOWED_DEPS: dict[str, set[str]] = {
    "Support": set(),
    "Core": {"Support"},
    "Storage": {"Support", "Core"},
    "Driver": {"Support", "Core", "Storage"},
    "Media": {"Support", "Core"},
    "Adapters": {"Support", "Core", "Media"},
    "ACP": {"Support", "Core", "Storage", "Driver", "Media", "Adapters"},
    "CLI": {"Support", "Core", "Storage", "Driver", "Media", "Adapters", "ACP"},
}

DECL_RE = re.compile(
    r"""
    (?:^|[;\n])\s*
    (?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s*)*
    (?P<modifiers>(?:(?:public|internal|open|private|fileprivate|final|indirect|nonisolated|async|override|static|class|actor)\s+)*)
    (?P<kind>class|struct|enum|protocol|actor|typealias|func)\s+
    `?(?P<name>[A-Za-z_][A-Za-z0-9_]*)`?
    """,
    re.VERBOSE,
)

IDENT_RE = re.compile(r"\b[A-Za-z_][A-Za-z0-9_]*\b")


def strip_comments_and_strings(source: str) -> str:
    """Remove Swift comments and string literals, preserving newline offsets."""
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
                i = j + len(delim)
                out.append(" ")
                while i < n:
                    # Escaped character inside string: \<hashes><char>
                    if source[i] == "\\" and source[i + 1 : i + 1 + hashes] == ("#" * hashes):
                        step = 1 + hashes
                        if i + step < n:
                            if source[i + step] == "\n":
                                out.append("\n")
                            i += step + 1
                            continue
                    if source.startswith(close_seq, i):
                        i += len(close_seq)
                        break
                    if source[i] == "\n":
                        out.append("\n")
                    i += 1
                continue
            elif ch == "#":
                # Not a raw string (e.g. #if, #selector, #file)
                out.append(ch)
                i += 1
                continue

        out.append(ch)
        i += 1

    return "".join(out)


def extract_top_level_code(stripped: str) -> str:
    """Keep only brace-depth-0 slices so nested types are excluded from symbol indexing."""
    out: list[str] = []
    depth = 0
    for ch in stripped:
        if ch == "{":
            if depth == 0:
                out.append(" ")
            depth += 1
        elif ch == "}":
            depth = max(0, depth - 1)
            if depth == 0:
                out.append("\n")
        elif depth == 0:
            out.append(ch)
        elif ch == "\n":
            out.append("\n")
    return "".join(out)


def resolve_kit_root(explicit_path: str | None) -> tuple[Path, Path]:
    """Dynamically locate repo root and Sources/GeminiTaskACPKit."""
    repo_root = Path(__file__).resolve().parent.parent
    if explicit_path:
        candidate = Path(explicit_path).resolve()
        if all((candidate / layer).is_dir() for layer in LAYERS):
            return repo_root, candidate
        nested = candidate / "GeminiTaskACPKit"
        if all((nested / layer).is_dir() for layer in LAYERS):
            return repo_root, nested
        raise SystemExit(f"error: could not locate architecture layer directories under {candidate}")

    sources_dir = repo_root / "Sources"
    direct = sources_dir / "GeminiTaskACPKit"
    if all((direct / layer).is_dir() for layer in LAYERS):
        return repo_root, direct

    if sources_dir.is_dir():
        for child in sorted(sources_dir.iterdir()):
            if child.is_dir() and all((child / layer).is_dir() for layer in LAYERS):
                return repo_root, child

    raise SystemExit(
        f"error: could not locate all {len(LAYERS)} architecture layers ({', '.join(LAYERS)}) under {sources_dir}"
    )


def collect_layer_files(kit_root: Path) -> dict[str, list[Path]]:
    files: dict[str, list[Path]] = {}
    for layer in LAYERS:
        layer_dir = kit_root / layer
        if not layer_dir.is_dir():
            raise SystemExit(f"error: missing expected architecture directory: {layer_dir}")
        files[layer] = sorted(layer_dir.rglob("*.swift"))
    return files


def index_symbols(
    layer_files: dict[str, list[Path]],
    stripped_cache: dict[Path, str],
) -> tuple[dict[str, str], set[str]]:
    """Map each unique top-level non-private symbol to its owning layer."""
    symbol_owners: dict[str, set[str]] = defaultdict(set)
    for layer, paths in layer_files.items():
        for path in paths:
            top_level = extract_top_level_code(stripped_cache[path])
            for match in DECL_RE.finditer(top_level):
                modifiers = match.group("modifiers").split()
                if "private" in modifiers or "fileprivate" in modifiers:
                    continue
                name = match.group("name")
                symbol_owners[name].add(layer)

    unique_symbols: dict[str, str] = {}
    ambiguous: set[str] = set()
    for name, owners in symbol_owners.items():
        if len(owners) == 1:
            unique_symbols[name] = next(iter(owners))
        else:
            ambiguous.add(name)
    return unique_symbols, ambiguous


def check_dependencies(
    repo_root: Path,
    layer_files: dict[str, list[Path]],
    stripped_cache: dict[Path, str],
    symbols: dict[str, str],
) -> tuple[list[tuple[str, int, str, str, str]], dict[str, set[str]]]:
    violations: list[tuple[str, int, str, str, str]] = []
    observed_edges: dict[str, set[str]] = defaultdict(set)

    for from_layer in LAYERS:
        allowed = ALLOWED_DEPS[from_layer]
        for path in layer_files[from_layer]:
            rel_path = path.relative_to(repo_root).as_posix()
            lines = stripped_cache[path].splitlines()
            for lineno, line in enumerate(lines, start=1):
                if line.lstrip().startswith("import "):
                    continue
                for match in IDENT_RE.finditer(line):
                    start = match.start()
                    # Ignore member accesses / enum cases immediately after '.'
                    if start > 0 and line[start - 1] == ".":
                        continue
                    token = match.group(0)
                    to_layer = symbols.get(token)
                    if to_layer is None or to_layer == from_layer:
                        continue
                    observed_edges[from_layer].add(to_layer)
                    if to_layer not in allowed:
                        violations.append((rel_path, lineno, from_layer, to_layer, token))

    return violations, observed_edges


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Verify unidirectional architecture DAG across Sources/GeminiTaskACPKit."
    )
    parser.add_argument(
        "sources_path",
        nargs="?",
        default=None,
        help="Optional path to Sources or Sources/GeminiTaskACPKit (defaults to repo Sources).",
    )
    parser.add_argument(
        "--verbose",
        action="store_true",
        help="Print observed layer-to-layer dependency edges.",
    )
    args = parser.parse_args(argv)

    repo_root, kit_root = resolve_kit_root(args.sources_path)
    layer_files = collect_layer_files(kit_root)

    stripped_cache: dict[Path, str] = {}
    total_files = 0
    for paths in layer_files.values():
        for path in paths:
            stripped_cache[path] = strip_comments_and_strings(path.read_text(encoding="utf-8"))
            total_files += 1

    symbols, _ = index_symbols(layer_files, stripped_cache)
    violations, observed_edges = check_dependencies(repo_root, layer_files, stripped_cache, symbols)

    if args.verbose:
        for layer in LAYERS:
            deps = ", ".join(sorted(observed_edges.get(layer, set()))) or "(none)"
            print(f"  {layer} -> {deps}")

    if violations:
        print(
            f"Architecture DAG check FAILED: {len(violations)} violation(s) found:",
            file=sys.stderr,
        )
        for rel_path, lineno, from_layer, to_layer, token in violations:
            print(
                f"  {rel_path}:{lineno}: {from_layer} -> {to_layer} (references `{token}`)",
                file=sys.stderr,
            )
        return 1

    print(
        f"Architecture DAG check passed: 0 violations across {total_files} Swift files ({len(LAYERS)} layers, {len(symbols)} indexed symbols)."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
