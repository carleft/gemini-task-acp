#!/usr/bin/env python3
"""Tee a codex app-server stdio session to a line log.

Point T3 Code's Codex binary at this file, or put it in front of the
prompt-proxy shim. Stdin and stdout are copied unchanged. Each line is
also appended to the log as ``<unix-time> >>`` (client) or ``<<`` (server).
"""

import os
import subprocess
import sys
import threading
import time

REAL = os.environ.get("GEMDEX_CODEX_BIN", os.path.expanduser("~/.cargo/bin/prompt-proxy"))
LOG = os.environ.get("GEMDEX_WIRE_LOG", "/tmp/t3-codex-wire.log")


def pump(src, dst, direction, log):
    while True:
        line = src.readline()
        if not line:
            break
        try:
            dst.write(line)
            dst.flush()
        except BrokenPipeError:
            break
        text = line.decode("utf-8", "replace").rstrip("\n")
        log.write(f"{time.time():.3f} {direction} {text}\n")
        log.flush()


def main():
    os.makedirs(os.path.dirname(LOG) or ".", exist_ok=True)
    with open(LOG, "a", encoding="utf-8") as log:
        log.write(f"{time.time():.3f} ## argv {sys.argv[1:]}\n")
        log.flush()
        proc = subprocess.Popen(
            ["codex", *sys.argv[1:]],
            executable=REAL,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=None,
        )
        inbound = threading.Thread(
            target=pump, args=(sys.stdin.buffer, proc.stdin, ">>", log), daemon=True
        )
        outbound = threading.Thread(
            target=pump, args=(proc.stdout, sys.stdout.buffer, "<<", log), daemon=True
        )
        inbound.start()
        outbound.start()
        code = proc.wait()
        inbound.join(timeout=2)
        outbound.join(timeout=2)
        log.write(f"{time.time():.3f} ## exit {code}\n")
    return code


if __name__ == "__main__":
    try:
        sys.exit(main())
    except BrokenPipeError:
        sys.exit(0)
