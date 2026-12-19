#!/usr/bin/env node
"use strict";

const { spawn } = require("child_process");
const fs = require("fs");
const os = require("os");
const path = require("path");

if (process.platform !== "darwin") {
  console.error(
    "gemini-task-acp: the native binary supports macOS (darwin) only. Current platform: " +
      process.platform
  );
  process.exit(1);
}

const override = process.env.GEMINI_TASK_ACP_BIN;
const bin =
  override && override.trim()
    ? override.trim()
    : path.join(__dirname, "..", "vendor", "gemini-task-acp");

if (!fs.existsSync(bin)) {
  console.error("gemini-task-acp: native binary not found at " + bin);
  console.error(
    "Reinstall with network access so postinstall can download it, or set GEMINI_TASK_ACP_BIN to a local binary."
  );
  process.exit(1);
}

// stdio inherit keeps ACP JSON-RPC on stdin/stdout attached to the caller.
const child = spawn(bin, process.argv.slice(2), {
  stdio: "inherit",
  shell: false,
});

let finished = false;
function finish(code) {
  if (finished) {
    return;
  }
  finished = true;
  process.exit(code);
}

function forward(signal) {
  try {
    child.kill(signal);
  } catch (err) {
    // The child already exited.
  }
}

for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) {
  process.on(signal, () => forward(signal));
}

child.on("error", (err) => {
  console.error("gemini-task-acp: failed to start " + bin + ": " + err.message);
  finish(1);
});

child.on("exit", (code, signal) => {
  if (signal) {
    finish(128 + (os.constants.signals[signal] || 1));
    return;
  }
  finish(code == null ? 1 : code);
});
