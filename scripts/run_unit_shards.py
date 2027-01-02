#!/usr/bin/env python3
"""Run unit test suites in parallel subprocesses, longest-first.

Discovers suites via `<binary> --list`, executes each suite with
`<binary> --suite <name>` using a bounded ThreadPoolExecutor, prints per-suite
status lines and a final summary, and exits non-zero if any suite fails.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import os
import signal
import subprocess
import sys
import threading
import time

DEFAULT_WORKERS = 5
MAX_WORKERS = 6
DEFAULT_WEIGHT = 0.6

WEIGHTS: dict[str, float] = {
    "AcpServer": 15.9,
    "ChatHistoryCleanup": 7.4,
    "DBReplySource": 5.7,
    "ToolCallImage": 4.7,
    "TurnPipeline": 4.2,
    "P12Remediation": 3.9,
    "FolderAuth": 3.9,
    "ClientAdapter": 3.7,
    "AXProcessLock": 2.9,
    "PermissionCancel": 2.9,
    "ImageInputAndPromptGuard": 2.8,
    "P14Remediation": 2.4,
    "TurnLog": 2.3,
    "ReduceAXOperations": 1.6,
    "P06Isolation": 1.5,
    "TurnTrace": 1.4,
    "AXSelfHeal": 1.3,
    "NewChatBinding": 1.1,
}

_active_procs: list[subprocess.Popen] = []
_active_procs_lock = threading.Lock()
_stopping = False


def discover_suites(binary: str) -> list[str]:
    try:
        result = subprocess.run(
            [binary, "--list"],
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError as exc:
        raise RuntimeError(f"failed to run {binary}: {exc}") from exc
    if result.returncode != 0:
        if result.stderr:
            sys.stderr.write(result.stderr)
        raise RuntimeError(f"failed to list suites (exit {result.returncode})")
    suites = [line.strip() for line in result.stdout.splitlines() if line.strip()]
    if not suites:
        raise RuntimeError("no suites returned by --list")
    return suites


def run_suite(binary: str, name: str) -> tuple[str, int, float, str]:
    start = time.monotonic()
    if _stopping:
        return name, -signal.SIGTERM, time.monotonic() - start, ""
    proc = subprocess.Popen(
        [binary, "--suite", name],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
    )
    with _active_procs_lock:
        _active_procs.append(proc)
    if _stopping:
        try:
            proc.terminate()
        except OSError:
            pass
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            try:
                proc.kill()
            except OSError:
                pass
            try:
                proc.wait(timeout=1)
            except subprocess.TimeoutExpired:
                pass
        with _active_procs_lock:
            if proc in _active_procs:
                _active_procs.remove(proc)
        return name, -signal.SIGTERM, time.monotonic() - start, ""
    try:
        _, stderr = proc.communicate()
    finally:
        with _active_procs_lock:
            if proc in _active_procs:
                _active_procs.remove(proc)
    elapsed = time.monotonic() - start
    return name, proc.returncode, elapsed, stderr


def terminate_active(signum, _frame):
    global _stopping
    _stopping = True
    # Do not take _active_procs_lock in a signal handler (reentrancy deadlock);
    # list() is an atomic fast copy under the GIL, so a snapshot is safe.
    for proc in list(_active_procs):
        try:
            proc.terminate()
        except OSError:
            pass
    # Hard-exit so ThreadPoolExecutor's shutdown(wait=True)/atexit join cannot
    # block on queued or terminating workers after Ctrl-C/SIGTERM.
    os._exit(128 + signum)


def main() -> int:
    signal.signal(signal.SIGINT, terminate_active)
    signal.signal(signal.SIGTERM, terminate_active)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True, help="Path to unit test binary")
    parser.add_argument(
        "--workers",
        type=int,
        default=DEFAULT_WORKERS,
        help=f"Parallel worker count (default {DEFAULT_WORKERS}, cap {MAX_WORKERS})",
    )
    args = parser.parse_args()

    workers = max(1, min(args.workers, MAX_WORKERS))
    if args.workers > MAX_WORKERS:
        print(
            f"note: capping workers from {args.workers} to {MAX_WORKERS}",
            file=sys.stderr,
        )

    try:
        suites = discover_suites(args.binary)
    except RuntimeError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    # Longest-first scheduling keeps total wall time close to the slowest suite.
    ordered = sorted(
        suites,
        key=lambda name: (-WEIGHTS.get(name, DEFAULT_WEIGHT), name),
    )

    total_start = time.monotonic()
    failures: list[tuple[str, int, str]] = []
    passed = 0

    with ThreadPoolExecutor(max_workers=workers) as pool:
        futures = [pool.submit(run_suite, args.binary, name) for name in ordered]
        for future in as_completed(futures):
            name, returncode, elapsed, stderr = future.result()
            if returncode == 0:
                passed += 1
                print(f"ok {name} ({elapsed:.2f}s)", flush=True)
            else:
                failures.append((name, returncode, stderr))
                print(f"FAIL {name} ({elapsed:.2f}s, exit {returncode})", flush=True)
                if stderr:
                    sys.stderr.write(f"--- {name} stderr ---\n")
                    sys.stderr.write(stderr)
                    if not stderr.endswith("\n"):
                        sys.stderr.write("\n")
                    sys.stderr.flush()

    total_elapsed = time.monotonic() - total_start
    total = len(ordered)
    if failures:
        failed_names = ", ".join(name for name, _, _ in sorted(failures))
        print(
            f"FAIL: {len(failures)}/{total} suite(s) failed in {total_elapsed:.2f}s "
            f"(workers={workers}): {failed_names}",
            file=sys.stderr,
        )
        return 1

    print(
        f"all {passed}/{total} unit suites passed in {total_elapsed:.2f}s "
        f"(workers={workers})",
        file=sys.stderr,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
