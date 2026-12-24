#!/usr/bin/env python3
"""Generate a Swift driver output-file-map for incremental `swiftc -c` builds.

The map lets `swiftc -incremental` reuse per-file objects and `.swiftdeps`
between runs, so a one-file edit only recompiles the affected files. Objects
for sources that are no longer part of the file list are pruned so the link
step never picks up stale code.
"""

from __future__ import annotations

import argparse
import json
import os
import sys


def sanitize(path: str) -> str:
    return "".join(ch if ch.isalnum() else "_" for ch in path)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", required=True)
    parser.add_argument("--module", required=True)
    parser.add_argument("--files-from", required=True)
    args = parser.parse_args()

    if not args.module.strip():
        print("gen_output_file_map: empty module name", file=sys.stderr)
        return 1

    with open(args.files_from, encoding="utf-8") as handle:
        files = [line.strip() for line in handle if line.strip()]
    if not files:
        print("gen_output_file_map: empty file list", file=sys.stderr)
        return 1

    build_dir = os.path.abspath(args.build_dir)
    os.makedirs(build_dir, exist_ok=True)

    mapping = {"": {"swift-dependencies": os.path.join(build_dir, "master.swiftdeps")}}
    allowed: set[str] = set()
    seen: dict[str, str] = {}
    for raw in files:
        path = os.path.normpath(raw)
        name = sanitize(path)
        if name in seen and seen[name] != path:
            print(
                f"gen_output_file_map: object name collision: {seen[name]} vs {path}",
                file=sys.stderr,
            )
            return 1
        seen[name] = path
        allowed.update({
            f"{name}.o",
            f"{name}.swiftdeps",
            f"{name}.swiftmodule",
            f"{name}~partial.swiftmodule",
            f"{name}.swiftdoc",
        })
        mapping[path] = {
            "object": os.path.join(build_dir, f"{name}.o"),
            "swiftmodule": os.path.join(build_dir, f"{name}~partial.swiftmodule"),
            "swift-dependencies": os.path.join(build_dir, f"{name}.swiftdeps"),
        }

    for entry in os.listdir(build_dir):
        if entry.startswith("master."):
            continue
        if entry.endswith((".o", ".swiftdeps", ".swiftmodule", ".swiftdoc")) and entry not in allowed:
            os.remove(os.path.join(build_dir, entry))

    map_path = os.path.join(build_dir, "output-file-map.json")
    with open(map_path, "w", encoding="utf-8") as handle:
        json.dump(mapping, handle, indent=1, sort_keys=True)
        handle.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
