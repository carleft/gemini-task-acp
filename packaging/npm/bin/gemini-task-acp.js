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

const SETUP_USAGE = [
  "Usage: gemini-task-acp setup t3 [options]",
  "",
  "Configure the gemini-task-acp provider in T3 Code.",
  "",
  'Run "gemini-task-acp setup t3 --help" for all options.',
].join("\n");

if (process.argv[2] === "setup") {
  const setupArgs = process.argv.slice(3);
  if (setupArgs.length === 0 || setupArgs[0] === "--help" || setupArgs[0] === "-h") {
    console.log(SETUP_USAGE);
    process.exitCode = 0;
    return;
  }
  if (setupArgs[0] !== "t3") {
    console.error('gemini-task-acp: unknown setup target "' + setupArgs[0] + '"');
    console.error("");
    console.error(SETUP_USAGE);
    process.exitCode = 2;
    return;
  }
  Promise.resolve()
    .then(() => require("./setup-t3.js").runSetupT3(setupArgs.slice(1)))
    .then((code) => {
      process.exitCode = typeof code === "number" ? code : 0;
    })
    .catch((err) => {
      console.error(
        "gemini-task-acp: setup t3 failed: " +
          (err && err.message ? err.message : String(err))
      );
      process.exitCode = 1;
    });
  return;
}

const override = process.env.GEMINI_TASK_ACP_BIN;
const bin =
  override && override.trim()
    ? override.trim()
    : path.join(__dirname, "..", "vendor", "gemini-task-acp");

if (!fs.existsSync(bin)) {
  console.error("gemini-task-acp: native binary not found at " + bin);
  console.error(
    "Reinstall gemini-task-acp or set GEMINI_TASK_ACP_BIN to a local binary."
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
