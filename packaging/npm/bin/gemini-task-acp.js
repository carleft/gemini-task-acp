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
  "Usage: gemini-task-acp setup [--dry-run]",
  "",
  "Configure T3 Code, Keychain, and Accessibility.",
  "",
  'Run "gemini-task-acp setup --help" for details.',
].join("\n");

const UNINSTALL_USAGE = [
  "Usage: gemini-task-acp uninstall [--dry-run]",
  "",
  "Remove the T3 Code integration.",
  "To uninstall the CLI package itself, run: npm uninstall -g gemini-task-acp",
  "",
  'Run "gemini-task-acp uninstall --help" for details.',
].join("\n");

function injectTopLevelHelpLines(text) {
  const isZh = /(?:^|\n)命令[：:]/.test(text);
  const setupLine = isZh
    ? "  setup [--dry-run]      配置 T3 Code、钥匙串与辅助功能"
    : "  setup [--dry-run]      Configure T3 Code, Keychain, and Accessibility";
  const uninstallLine = isZh
    ? "  uninstall [--dry-run]  移除 T3 Code 集成"
    : "  uninstall [--dry-run]  Remove the T3 Code integration";

  const toAdd = [];
  if (!/^\s*setup\b/m.test(text)) toAdd.push(setupLine);
  if (!/^\s*uninstall\b/m.test(text)) toAdd.push(uninstallLine);
  if (toAdd.length === 0) return text;

  const lines = text.split("\n");
  const headerIdx = lines.findIndex((line) => /^(Commands:|命令[：:])$/.test(line.trim()));
  if (headerIdx >= 0) {
    let insertAt = headerIdx + 1;
    while (insertAt < lines.length && lines[insertAt].trim() !== "") {
      insertAt++;
    }
    lines.splice(insertAt, 0, ...toAdd);
    return lines.join("\n");
  }

  const suffix = text.endsWith("\n") ? "" : "\n";
  const header = isZh ? "命令：" : "Commands:";
  return `${text}${suffix}\n${header}\n${toAdd.join("\n")}\n`;
}

if (process.argv[2] === "setup") {
  let setupArgs = process.argv.slice(3);
  const legacy = setupArgs[0] === "t3";
  if (legacy) {
    setupArgs = setupArgs.slice(1);
  } else if (setupArgs.length > 0 && !setupArgs[0].startsWith("-")) {
    console.error('gemini-task-acp: unknown setup target "' + setupArgs[0] + '"');
    console.error("");
    console.error(SETUP_USAGE);
    process.exitCode = 2;
    return;
  }
  Promise.resolve()
    .then(() => require("./setup-t3.js").runSetupT3(setupArgs, process.env, legacy))
    .then((code) => {
      process.exitCode = typeof code === "number" ? code : 0;
    })
    .catch((err) => {
      console.error(
        "gemini-task-acp: setup failed: " +
          (err && err.message ? err.message : String(err))
      );
      process.exitCode = 1;
    });
  return;
}

if (process.argv[2] === "uninstall") {
  let uninstallArgs = process.argv.slice(3);
  const legacy = uninstallArgs[0] === "t3";
  if (legacy) {
    uninstallArgs = uninstallArgs.slice(1);
  } else if (uninstallArgs.length > 0 && !uninstallArgs[0].startsWith("-")) {
    console.error('gemini-task-acp: unknown uninstall target "' + uninstallArgs[0] + '"');
    console.error("");
    console.error(UNINSTALL_USAGE);
    process.exitCode = 2;
    return;
  }
  Promise.resolve()
    .then(() => require("./uninstall-t3.js").runUninstallT3(uninstallArgs, process.env, legacy))
    .then((code) => {
      process.exitCode = typeof code === "number" ? code : 0;
    })
    .catch((err) => {
      console.error(
        "gemini-task-acp: uninstall failed: " +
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

const isTopLevelHelp =
  process.argv.length === 3 &&
  (process.argv[2] === "help" ||
    process.argv[2] === "--help" ||
    process.argv[2] === "-h");

if (isTopLevelHelp) {
  const child = spawn(bin, process.argv.slice(2), {
    stdio: ["inherit", "pipe", "pipe"],
    shell: false,
  });
  let stdout = "";
  let stderr = "";
  child.stdout.setEncoding("utf8");
  child.stderr.setEncoding("utf8");
  child.stdout.on("data", (chunk) => {
    stdout += chunk;
  });
  child.stderr.on("data", (chunk) => {
    stderr += chunk;
  });
  child.on("error", (err) => {
    console.error("gemini-task-acp: failed to start " + bin + ": " + err.message);
    process.exit(1);
  });
  child.on("close", (code, signal) => {
    if (stdout) {
      process.stdout.write(injectTopLevelHelpLines(stdout));
    }
    if (stderr) {
      process.stderr.write(stderr);
    }
    if (signal) {
      process.exit(128 + (os.constants.signals[signal] || 1));
      return;
    }
    process.exit(code == null ? 1 : code);
  });
  return;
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
