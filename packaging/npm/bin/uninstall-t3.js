#!/usr/bin/env node
"use strict";

// Remove the gemini-task-acp provider integration from T3 Code.
//
// Node >= 18 is enough for --help, --dry-run, and file mode. RPC mode needs
// Node >= 22 (global WebSocket) and the local `t3` CLI.

const fs = require("fs");
const os = require("os");
const path = require("path");
const crypto = require("crypto");
const {
  DEFAULT_PORT,
  DEFAULT_INSTANCE_ID,
  isPlainObject,
  validInstanceId,
  isGeminiTaskAcpInstance,
  resolveT3,
  checkPortOpen,
  closeActiveWebSocket,
  issueToken,
  revokeSessions,
  applyRpcRemove,
  waitForSettingsRemoved,
} = require("./t3-rpc.js");

const AUTH_LABEL = "uninstall-t3";

const USAGE = `Remove the gemini-task-acp provider integration from T3 Code.

This only removes the T3 client integration. To uninstall the CLI package, run:
  npm uninstall -g gemini-task-acp

Usage:
  gemini-task-acp uninstall [--dry-run]

Options:
  --dry-run   Show the planned removal without writing files or issuing tokens
  -h, --help  Show this help

Environment:
  T3CODE_HOME  T3 data directory (default: "$HOME/.t3")
  T3_PORT      T3 local server port, 1..65535 (default: 3773)

Modes:
  Automatically uses rpc when T3 is reachable with Node 22+ and the t3 CLI;
  otherwise edits userdata/settings.json atomically while T3 is stopped.

Preserved:
  npm package, other T3 settings/providers, Keychain items, Accessibility grants,
  ~/.config/gemini-task-acp/ config/logs, and existing chats.`;

class UsageError extends Error {}

function deepClone(value) {
  return JSON.parse(JSON.stringify(value));
}

function parsePort(raw, source) {
  const value = Number(raw);
  if (!Number.isInteger(value) || value < 1 || value > 65535) {
    throw new UsageError(`${source} must be an integer in 1..65535 (got ${JSON.stringify(raw)})`);
  }
  return value;
}

function parseArgs(argv, env, legacy) {
  const opts = {
    baseDir: env.T3CODE_HOME || path.join(os.homedir(), ".t3"),
    port: DEFAULT_PORT,
    instanceId: DEFAULT_INSTANCE_ID,
    dryRun: false,
    help: false,
  };
  const envPort = (env.T3_PORT || "").trim();
  if (envPort) opts.port = parsePort(envPort, "T3_PORT");

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    const option = legacy && /^(--instance-id|--command-path)(?:=(.*))?$/.exec(arg);
    if (option) {
      const value = option[2] ?? argv[++i];
      if (!value?.trim() || value.startsWith("-")) throw new UsageError(`${option[1]} requires a value`);
      if (option[1] === "--instance-id") {
        if (!validInstanceId(value)) throw new UsageError("invalid --instance-id");
        opts.instanceId = value;
      } else {
        opts.expectedCommandPath = value;
      }
      continue;
    }
    switch (arg) {
      case "-h":
      case "--help":
        opts.help = true;
        return opts;
      case "--dry-run":
        opts.dryRun = true;
        break;
      default:
        throw new UsageError(
          arg.startsWith("-") ? `Unknown option: ${arg}` : `Unexpected argument: ${arg}`
        );
    }
  }
  if (!opts.baseDir || !opts.baseDir.trim()) {
    throw new UsageError("T3CODE_HOME must not be empty");
  }
  return opts;
}

function readSettingsFile(settingsPath) {
  const parent = path.dirname(settingsPath);
  try {
    const pst = fs.lstatSync(parent);
    if (pst.isSymbolicLink()) {
      throw new Error(`refusing symlink parent directory for settings: ${parent}`);
    }
  } catch (err) {
    if (!err || err.code !== "ENOENT") throw err;
  }
  const settingsMaxBytes = 16 * 1024 * 1024;
  let raw;
  let fileMode = 0o600;
  try {
    const st = fs.lstatSync(settingsPath);
    if (st.isSymbolicLink() || !st.isFile()) {
      throw new Error(`refusing non-regular settings file: ${settingsPath}`);
    }
    if (typeof process.getuid === "function" && st.uid !== process.getuid()) {
      throw new Error(`refusing foreign-owned settings file: ${settingsPath}`);
    }
    fileMode = st.mode & 0o777;
    const flags =
      fs.constants.O_RDONLY |
      (fs.constants.O_NOFOLLOW || 0) |
      (fs.constants.O_NONBLOCK || 0);
    const fd = fs.openSync(settingsPath, flags);
    try {
      const fst = fs.fstatSync(fd);
      if (!fst.isFile() || (typeof process.getuid === "function" && fst.uid !== process.getuid())) {
        throw new Error(`refusing non-regular settings file: ${settingsPath}`);
      }
      if (fst.size > settingsMaxBytes) {
        throw new Error(`refusing oversized settings file: ${settingsPath}`);
      }
      raw = fs.readFileSync(fd, "utf8");
      fileMode = fst.mode & 0o777;
    } finally {
      fs.closeSync(fd);
    }
  } catch (err) {
    if (err && err.code === "ENOENT") return { existed: false, settings: {} };
    throw err instanceof Error && err.message.startsWith("refusing")
      ? err
      : new Error(`failed to read ${settingsPath}: ${err.message}`);
  }
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch (err) {
    throw new Error(`existing ${settingsPath} is not valid JSON (${err.message}); refusing to modify it.`);
  }
  if (!isPlainObject(parsed)) {
    throw new Error(`existing ${settingsPath} does not contain a JSON object; refusing to modify it.`);
  }
  if (parsed.providerInstances !== undefined && !isPlainObject(parsed.providerInstances)) {
    throw new Error(
      `existing ${settingsPath} has a non-object "providerInstances" value; refusing to modify it.`
    );
  }
  return { existed: true, settings: parsed, rawText: raw, fileMode };
}

function findMatchingProjectOverrides(settings, instanceId) {
  const matched = [];
  if (!isPlainObject(settings.projectSettingsOverrides)) return matched;
  for (const [projectKey, override] of Object.entries(settings.projectSettingsOverrides)) {
    if (
      isPlainObject(override) &&
      isPlainObject(override.providerInstances) &&
      Object.prototype.hasOwnProperty.call(override.providerInstances, instanceId)
    ) {
      matched.push(projectKey);
    }
  }
  return matched;
}

function chooseMode(opts, { portOpen, hasWebSocket, t3 }) {
  if (!portOpen) return "file";
  const reasons = [];
  if (!hasWebSocket) {
    reasons.push(`Node.js 22+ with global WebSocket is required (current: ${process.version})`);
  }
  if (!t3) {
    reasons.push("the t3 CLI was not found");
  }
  if (reasons.length === 0) return "rpc";
  throw new Error(
    `T3 Code is listening on 127.0.0.1:${opts.port}, but RPC uninstall is unavailable: ${reasons.join("; ")}. ` +
      "Quit T3 Code and rerun to use file mode, or use Node.js 22+ with the t3 CLI available."
  );
}

function createSecureBackup(settingsPath, rawText) {
  const stamp = new Date().toISOString().replace(/[-:.]/g, "");
  const base = `${settingsPath}.bak-${stamp}`;
  for (let n = 0; ; n++) {
    const candidate = n === 0 ? base : `${base}-${n}`;
    try {
      const flags =
        fs.constants.O_WRONLY |
        fs.constants.O_CREAT |
        fs.constants.O_EXCL |
        (fs.constants.O_NOFOLLOW || 0);
      const fd = fs.openSync(candidate, flags, 0o600);
      try {
        fs.fchmodSync(fd, 0o600);
        fs.writeFileSync(fd, rawText, "utf8");
        fs.fsyncSync(fd);
      } catch (writeErr) {
        try {
          fs.unlinkSync(candidate);
        } catch (_unlinkErr) {
          // ignore cleanup errors
        }
        throw writeErr;
      } finally {
        fs.closeSync(fd);
      }
      return candidate;
    } catch (err) {
      if (err && err.code === "EEXIST") continue;
      throw err;
    }
  }
}

function writeSettingsWithoutInstance(settingsPath, settings, instanceId, readMeta = {}) {
  const next = deepClone(settings);
  if (isPlainObject(next.providerInstances)) {
    delete next.providerInstances[instanceId];
  }
  const removedOverrides = [];
  if (isPlainObject(next.projectSettingsOverrides)) {
    for (const [projectKey, override] of Object.entries(next.projectSettingsOverrides)) {
      if (
        isPlainObject(override) &&
        isPlainObject(override.providerInstances) &&
        Object.prototype.hasOwnProperty.call(override.providerInstances, instanceId)
      ) {
        delete override.providerInstances[instanceId];
        removedOverrides.push(projectKey);
      }
    }
  }

  const fileMode = readMeta.fileMode ?? 0o600;
  if (!readMeta.rawText) {
    throw new Error(`missing existing settings at ${settingsPath}`);
  }

  const dir = path.dirname(settingsPath);
  const backupPath = createSecureBackup(settingsPath, readMeta.rawText);

  const tmpPath = path.join(
    dir,
    `settings.json.tmp.${process.pid}.${crypto.randomBytes(6).toString("hex")}`
  );
  const text = JSON.stringify(next, null, 2) + "\n";
  let fd;
  try {
    const flags =
      fs.constants.O_WRONLY |
      fs.constants.O_CREAT |
      fs.constants.O_EXCL |
      (fs.constants.O_NOFOLLOW || 0);
    fd = fs.openSync(tmpPath, flags, fileMode);
    fs.fchmodSync(fd, fileMode);
    fs.writeFileSync(fd, text, "utf8");
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    fd = undefined;
    fs.renameSync(tmpPath, settingsPath);
  } catch (err) {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {}
    }
    try {
      fs.unlinkSync(tmpPath);
    } catch {}
    try {
      fs.unlinkSync(backupPath);
    } catch {}
    throw new Error(`failed to write ${settingsPath}: ${err.message}`);
  }
  return { backupPath, removedOverrides };
}

function printPreservedNote() {
  console.log("");
  console.log("Preserved:");
  console.log("  - npm package (to uninstall the CLI package, run: npm uninstall -g gemini-task-acp)");
  console.log("  - other T3 settings and provider instances");
  console.log("  - Keychain entries and Accessibility permissions");
  console.log("  - ~/.config/gemini-task-acp/ config and logs");
  console.log("  - existing chats");
}

async function execute(opts, addCleanup) {
  const settingsPath = path.join(opts.baseDir, "userdata", "settings.json");
  const read = readSettingsFile(settingsPath);
  const settings = read.settings;
  const instances = isPlainObject(settings.providerInstances) ? settings.providerInstances : {};
  const hasInstance =
    read.existed && Object.prototype.hasOwnProperty.call(instances, opts.instanceId);

  if (!read.existed || !hasInstance) {
    if (opts.dryRun) {
      console.log(
        JSON.stringify(
          {
            dryRun: true,
            removed: false,
            reason: "absent",
            instanceId: opts.instanceId,
            settingsPath,
          },
          null,
          2
        )
      );
      return 0;
    }
    console.log(
      `Provider instance "${opts.instanceId}" is not configured in ${settingsPath}; nothing to remove.`
    );
    printPreservedNote();
    return 0;
  }

  const existing = instances[opts.instanceId];
  if (!isGeminiTaskAcpInstance(existing, { removing: true, expectedCommandPath: opts.expectedCommandPath })) {
    const driver = isPlainObject(existing) ? existing.driver : undefined;
    const config = isPlainObject(existing) && isPlainObject(existing.config) ? existing.config : {};
    throw new Error(
      `provider instance "${opts.instanceId}" is not a gemini-task-acp instance ` +
        `(driver ${JSON.stringify(driver)}, agentId ${JSON.stringify(config.agentId)}, ` +
        `commandPath ${JSON.stringify(config.commandPath)}); refusing to remove it.`
    );
  }

  const overrideKeys = findMatchingProjectOverrides(settings, opts.instanceId);
  const portOpen = await checkPortOpen(opts.port);
  const hasWebSocket = typeof WebSocket === "function";
  const t3 = resolveT3(opts.baseDir);
  const mode = chooseMode(opts, { portOpen, hasWebSocket, t3 });

  if (opts.dryRun) {
    const summary = {
      dryRun: true,
      mode,
      instanceId: opts.instanceId,
      settingsPath,
      removeProviderInstance: true,
      removeProjectOverrides: overrideKeys,
    };
    console.log(JSON.stringify(summary, null, 2));
    return 0;
  }

  if (mode === "file") {
    const { backupPath, removedOverrides } = writeSettingsWithoutInstance(
      settingsPath,
      settings,
      opts.instanceId,
      read
    );
    console.log("mode: file");
    console.log(
      `removed provider instance "${opts.instanceId}" from ${settingsPath}` +
        (backupPath ? ` (backup: ${backupPath})` : "")
    );
    if (removedOverrides.length > 0) {
      console.log(`removed projectSettingsOverrides entries for: ${removedOverrides.join(", ")}`);
    }
    printPreservedNote();
    return 0;
  }

  let token = null;
  let revoked = false;
  const revokeOnce = () => {
    if (revoked || !token) return;
    revoked = true;
    revokeSessions(t3.bin, AUTH_LABEL);
  };
  const removeRpcCleanup = addCleanup(() => {
    closeActiveWebSocket();
    revokeOnce();
  });

  try {
    token = issueToken(t3.bin, AUTH_LABEL);
    await applyRpcRemove({
      port: opts.port,
      token,
      t3Version: t3.version,
      instanceId: opts.instanceId,
    });
    await waitForSettingsRemoved(settingsPath, opts.instanceId);
    console.log("mode: rpc");
    console.log(`removed provider instance "${opts.instanceId}" from T3 Code`);
    printPreservedNote();
    return 0;
  } finally {
    closeActiveWebSocket();
    revokeOnce();
    if (removeRpcCleanup) removeRpcCleanup();
  }
}

async function runUninstallT3(argv = process.argv.slice(2), env = process.env, legacy = false) {
  let opts;
  try {
    opts = parseArgs(argv, env, legacy);
  } catch (err) {
    console.error(`error: ${err.message}`);
    console.error("");
    console.error(USAGE);
    return 2;
  }
  if (opts.help) {
    console.log(USAGE);
    return 0;
  }

  const cleanups = new Set();
  const addCleanup = (fn) => {
    cleanups.add(fn);
    return () => cleanups.delete(fn);
  };
  const runCleanups = () => {
    for (const fn of [...cleanups].reverse()) {
      try {
        fn();
      } catch {}
    }
  };
  const onSigint = () => {
    runCleanups();
    process.exit(130);
  };
  process.once("SIGINT", onSigint);
  try {
    return await execute(opts, addCleanup);
  } catch (err) {
    console.error(`error: ${err && err.message ? err.message : String(err)}`);
    return 1;
  } finally {
    process.removeListener("SIGINT", onSigint);
  }
}

module.exports = { runUninstallT3, USAGE };

if (require.main === module) {
  runUninstallT3().then((code) => {
    process.exitCode = code;
  });
}
