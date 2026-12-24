#!/usr/bin/env node
"use strict";

// Configure the gemini-task-acp provider in T3 Code.
//
// Node >= 18 is enough for --help, --dry-run, and file mode. RPC mode needs
// Node >= 22 (global WebSocket) and the local `t3` CLI.

const fs = require("fs");
const os = require("os");
const net = require("net");
const path = require("path");
const crypto = require("crypto");
const { execFileSync } = require("child_process");

const DEFAULT_PORT = 3773;
const DEFAULT_TIMEOUT_SECONDS = 25;
const DEFAULT_INSTANCE_ID = "gemini";
const DEFAULT_DISPLAY_NAME = "Gemini";
const DEFAULT_AGENT_ID = "gemini-task-acp";
const MODES = ["auto", "rpc", "file"];
const AUTH_LABEL = "setup-t3";
const T3_CLIENT_APP_VERSION_FALLBACK = "0.1.16";
const RESTART_DELAY_MS = 1200;
const RPC_REQUEST_TIMEOUT_MS = 20000;
const RPC_CONNECT_TIMEOUT_MS = 10000;
const SETTINGS_PERSIST_TIMEOUT_MS = 5000;
const SETTINGS_PERSIST_POLL_MS = 250;
const PROBE_POLL_MS = 500;

const USAGE = `Configure the gemini-task-acp provider in T3 Code.

Usage:
  gemini-task-acp setup t3 [options]

Options:
  --base-dir DIR        T3 data directory (default: "$T3CODE_HOME" or "$HOME/.t3")
  --port PORT           T3 local server port, 1..65535 (default: "$T3_PORT" or 3773)
  --timeout SECONDS     Seconds to wait for the ACP probe (default: 25)
  --instance-id ID      Provider instance key (default: "gemini")
  --display-name NAME   Provider label; default "Gemini" for a new instance,
                        existing displayName is preserved on update
  --command-path PATH   Path to gemini-task-acp (default: resolved via "which",
                        falls back to "gemini-task-acp" with a warning)
  --mode auto|rpc|file  How to apply the settings (default: auto)
  --no-restart          In rpc mode, do not toggle an already-enabled instance
                        off/on (skips the restart toggle and ACP re-probe)
  --dry-run             Show the chosen mode, restart decision and sanitized
                        instance JSON without writing files or issuing tokens
  -h, --help            Show this help

Modes:
  auto   Use rpc when T3 is reachable with Node 22+ and the t3 CLI; use file
         when T3 is not running.
  rpc    Update the running T3 server over its local WebSocket RPC. Toggles
         off/on to restart when the instance was already enabled, verifies
         settings.json, then waits for the ACP probe to report Success.
  file   Edit userdata/settings.json atomically while T3 is stopped.

After setup, grant macOS Accessibility to the host app (e.g. T3 Code) and
allow Keychain access for "Gemini Keys" / the "Gemini Safe Storage" prompt.`;

class UsageError extends Error {}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function isPlainObject(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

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

function parseTimeout(raw, source) {
  const value = Number(raw);
  if (!Number.isFinite(value) || value <= 0) {
    throw new UsageError(`${source} must be a positive number (got ${JSON.stringify(raw)})`);
  }
  return value;
}

function parseArgs(argv, env) {
  const opts = {
    baseDir: env.T3CODE_HOME || path.join(os.homedir(), ".t3"),
    port: DEFAULT_PORT,
    timeout: DEFAULT_TIMEOUT_SECONDS,
    instanceId: DEFAULT_INSTANCE_ID,
    displayName: DEFAULT_DISPLAY_NAME,
    displayNameExplicit: false,
    commandPath: null,
    mode: "auto",
    noRestart: false,
    dryRun: false,
    help: false,
  };
  const envPort = (env.T3_PORT || "").trim();
  if (envPort) opts.port = parsePort(envPort, "T3_PORT");

  const args = argv.slice();
  for (let i = 0; i < args.length; i++) {
    let arg = args[i];
    let inlineValue;
    if (arg.startsWith("--") && arg.includes("=")) {
      const eq = arg.indexOf("=");
      inlineValue = arg.slice(eq + 1);
      arg = arg.slice(0, eq);
    }
    const take = () => {
      if (inlineValue !== undefined) return inlineValue;
      const value = args[++i];
      if (value === undefined || value.startsWith("--")) {
        throw new UsageError(`${arg} requires a value`);
      }
      return value;
    };
    const noInline = () => {
      if (inlineValue !== undefined) throw new UsageError(`${arg} does not take a value`);
    };
    switch (arg) {
      case "-h":
      case "--help":
        opts.help = true;
        return opts;
      case "--base-dir":
        opts.baseDir = take();
        break;
      case "--port":
        opts.port = parsePort(take(), "--port");
        break;
      case "--timeout":
        opts.timeout = parseTimeout(take(), "--timeout");
        break;
      case "--instance-id":
        opts.instanceId = take();
        break;
      case "--display-name":
        opts.displayName = take();
        opts.displayNameExplicit = true;
        break;
      case "--command-path":
        opts.commandPath = take();
        break;
      case "--mode":
        opts.mode = take();
        if (!MODES.includes(opts.mode)) {
          throw new UsageError(`--mode must be one of auto, rpc, file (got ${JSON.stringify(opts.mode)})`);
        }
        break;
      case "--no-restart":
        noInline();
        opts.noRestart = true;
        break;
      case "--dry-run":
        noInline();
        opts.dryRun = true;
        break;
      default:
        throw new UsageError(
          arg.startsWith("-") ? `Unknown argument: ${arg}` : `Unexpected argument: ${arg}`
        );
    }
  }
  if (!opts.baseDir || !opts.baseDir.trim()) throw new UsageError("--base-dir must not be empty");
  if (!opts.instanceId || !opts.instanceId.trim()) throw new UsageError("--instance-id must not be empty");
  if (opts.displayNameExplicit && !opts.displayName.trim()) {
    throw new UsageError("--display-name must not be empty");
  }
  if (opts.commandPath !== null && !opts.commandPath.trim()) {
    throw new UsageError("--command-path must not be empty");
  }
  return opts;
}

function isExecutableFile(filePath) {
  try {
    const stat = fs.statSync(filePath);
    if (!stat.isFile()) return false;
    fs.accessSync(filePath, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

function resolveCommandPath(flagValue) {
  if (flagValue !== null) return { commandPath: flagValue, warning: null };
  try {
    const found = execFileSync("which", ["gemini-task-acp"], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
    if (found) return { commandPath: found, warning: null };
  } catch {}
  return {
    commandPath: DEFAULT_AGENT_ID,
    warning:
      'warning: gemini-task-acp was not found on PATH; using "gemini-task-acp" as config.commandPath ' +
      "(pass --command-path to set the full path).",
  };
}

function resolveT3(baseDir) {
  const stateFile = path.join(baseDir, "runtime", "service-state.json");
  try {
    const state = JSON.parse(fs.readFileSync(stateFile, "utf8"));
    if (isPlainObject(state) && typeof state.activeVersion === "string" && state.activeVersion) {
      const bin = path.join(baseDir, "runtime", "versions", state.activeVersion, "t3");
      if (isExecutableFile(bin)) return { bin, version: state.activeVersion };
    }
  } catch {}
  try {
    const found = execFileSync("which", ["t3"], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
    if (found && isExecutableFile(found)) {
      return { bin: found, version: T3_CLIENT_APP_VERSION_FALLBACK };
    }
  } catch {}
  const local = path.join(os.homedir(), ".local", "bin", "t3");
  if (isExecutableFile(local)) return { bin: local, version: T3_CLIENT_APP_VERSION_FALLBACK };
  return null;
}

function checkPortOpen(port, timeoutMs = 600) {
  return new Promise((resolve) => {
    const socket = net.connect({ host: "127.0.0.1", port });
    let done = false;
    const finish = (open) => {
      if (done) return;
      done = true;
      socket.removeAllListeners();
      socket.destroy();
      resolve(open);
    };
    socket.setTimeout(timeoutMs);
    socket.once("connect", () => finish(true));
    socket.once("timeout", () => finish(false));
    socket.once("error", () => finish(false));
  });
}

function readSettingsFile(settingsPath) {
  let raw;
  try {
    raw = fs.readFileSync(settingsPath, "utf8");
  } catch (err) {
    if (err && err.code === "ENOENT") return { existed: false, settings: {} };
    throw new Error(`failed to read ${settingsPath}: ${err.message}`);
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
  return { existed: true, settings: parsed };
}

function isNpxCommandPath(commandPath) {
  return (
    commandPath === "npx" ||
    (typeof commandPath === "string" && commandPath.endsWith("/npx"))
  );
}

function isGeminiTaskAcpInstance(instance) {
  if (!isPlainObject(instance)) return false;
  const config = isPlainObject(instance.config) ? instance.config : {};
  if (config.agentId === DEFAULT_AGENT_ID) return true;
  const commandPath = config.commandPath;
  if (commandPath === DEFAULT_AGENT_ID) return true;
  if (typeof commandPath === "string" && commandPath.endsWith("/" + DEFAULT_AGENT_ID)) return true;
  if (isNpxCommandPath(commandPath)) {
    const args = Array.isArray(config.commandArgs)
      ? config.commandArgs
      : Array.isArray(instance.commandArgs)
        ? instance.commandArgs
        : [];
    if (args.includes(DEFAULT_AGENT_ID)) return true;
  }
  return false;
}

function isDocumentedNpxFallbackArgs(commandArgs) {
  if (!Array.isArray(commandArgs) || commandArgs.length === 0) return false;
  if (!commandArgs.every((arg) => typeof arg === "string")) return false;
  if (commandArgs.length === 1) return commandArgs[0] === DEFAULT_AGENT_ID;
  if (commandArgs.length === 2) {
    return (
      (commandArgs[0] === "-y" || commandArgs[0] === "--yes") &&
      commandArgs[1] === DEFAULT_AGENT_ID
    );
  }
  return false;
}

function buildInstance(existing, opts, commandPath) {
  if (existing !== undefined) {
    const driver = isPlainObject(existing) ? existing.driver : undefined;
    const source =
      isPlainObject(existing) && isPlainObject(existing.config) ? existing.config.source : undefined;
    if (!isPlainObject(existing) || driver !== "acpRegistry" || source !== "local") {
      throw new Error(
        `provider instance "${opts.instanceId}" already exists with driver ${JSON.stringify(driver)} ` +
          `and config.source ${JSON.stringify(source)}; refusing to overwrite it. ` +
          "Pass a different --instance-id."
      );
    }
    if (!isGeminiTaskAcpInstance(existing)) {
      const agentId = existing.config.agentId;
      const existingCommandPath = existing.config.commandPath;
      throw new Error(
        `provider instance "${opts.instanceId}" already exists as an unrelated local acpRegistry ` +
          `provider (agentId ${JSON.stringify(agentId)}, commandPath ${JSON.stringify(existingCommandPath)}); ` +
          "refusing to overwrite it. Pass a different --instance-id."
      );
    }
    const merged = deepClone(existing);
    merged.enabled = true;
    merged.config = { ...merged.config };
    merged.config.agentId = merged.config.agentId || DEFAULT_AGENT_ID;
    merged.config.source = "local";
    const previousCommandPath = merged.config.commandPath;
    if (
      isNpxCommandPath(previousCommandPath) &&
      !isNpxCommandPath(commandPath) &&
      isDocumentedNpxFallbackArgs(merged.config.commandArgs)
    ) {
      delete merged.config.commandArgs;
      console.error(
        `note: removed stale npx commandArgs from existing instance "${opts.instanceId}" ` +
          `(commandPath is now ${JSON.stringify(commandPath)}).`
      );
    }
    merged.config.commandPath = commandPath;
    if (opts.displayNameExplicit) merged.displayName = opts.displayName;
    return merged;
  }
  return {
    driver: "acpRegistry",
    displayName: opts.displayName,
    enabled: true,
    config: {
      agentId: DEFAULT_AGENT_ID,
      source: "local",
      commandPath,
    },
    environment: [],
  };
}

function findDuplicateInstances(instances, currentId) {
  const ids = [];
  for (const [key, inst] of Object.entries(instances || {})) {
    if (key === currentId || !isPlainObject(inst)) continue;
    if (isGeminiTaskAcpInstance(inst)) ids.push(key);
  }
  return ids;
}

function sanitizeInstance(instance) {
  const copy = deepClone(instance);
  if (Array.isArray(copy.environment)) {
    copy.environment = copy.environment.map((entry) => {
      if (isPlainObject(entry) && entry.sensitive === true) {
        return { ...entry, value: "<redacted>" };
      }
      return entry;
    });
  }
  return copy;
}

function chooseMode(opts, { portOpen, hasWebSocket, t3 }) {
  if (opts.mode === "rpc") {
    if (!hasWebSocket) {
      throw new Error(
        `rpc mode requires Node.js 22+ with global WebSocket (current: ${process.version}); ` +
          "upgrade Node.js, or quit T3 Code and rerun with --mode file."
      );
    }
    if (!t3) {
      throw new Error(
        "rpc mode requires the t3 CLI (checked " +
          `${path.join(opts.baseDir, "runtime", "service-state.json")}, "which t3", and ~/.local/bin/t3).`
      );
    }
    return "rpc";
  }
  if (opts.mode === "file") {
    if (portOpen) {
      throw new Error(
        `T3 Code appears to be running on 127.0.0.1:${opts.port}; refusing to edit settings.json while ` +
          "T3 is running. Quit T3 Code and rerun, or use --mode rpc (requires Node.js 22+ and the t3 CLI)."
      );
    }
    return "file";
  }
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
    `T3 Code is listening on 127.0.0.1:${opts.port}, but RPC setup is unavailable: ${reasons.join("; ")}. ` +
      "Quit T3 Code and rerun to use file mode, or use Node.js 22+ with the t3 CLI available."
  );
}

function makeBackupPath(settingsPath) {
  const stamp = new Date().toISOString().replace(/[-:.]/g, "");
  const base = `${settingsPath}.bak-${stamp}`;
  if (!fs.existsSync(base)) return base;
  for (let n = 1; ; n++) {
    const candidate = `${base}-${n}`;
    if (!fs.existsSync(candidate)) return candidate;
  }
}

function writeSettingsFile(settingsPath, settings, instanceId, instance) {
  const next = deepClone(settings);
  next.providerInstances = {
    ...(isPlainObject(next.providerInstances) ? next.providerInstances : {}),
    [instanceId]: deepClone(instance),
  };

  let fileMode = 0o600;
  let hasExistingFile = false;
  try {
    fileMode = fs.statSync(settingsPath).mode & 0o777;
    hasExistingFile = true;
  } catch {}

  const dir = path.dirname(settingsPath);
  fs.mkdirSync(dir, { recursive: true });

  let backupPath = null;
  if (hasExistingFile) {
    backupPath = makeBackupPath(settingsPath);
    fs.copyFileSync(settingsPath, backupPath);
  }

  const tmpPath = path.join(
    dir,
    `settings.json.tmp.${process.pid}.${crypto.randomBytes(6).toString("hex")}`
  );
  const text = JSON.stringify(next, null, 2) + "\n";
  let fd;
  try {
    fd = fs.openSync(tmpPath, "wx", fileMode);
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
    if (backupPath) {
      try {
        fs.unlinkSync(backupPath);
      } catch {}
    }
    throw new Error(`failed to write ${settingsPath}: ${err.message}`);
  }
  return { backupPath };
}

function printFirstRunReminder() {
  console.log("");
  console.log("First-run reminders:");
  console.log(
    "  - Accessibility: in System Settings > Privacy & Security > Accessibility, enable the host app (e.g. T3 Code)."
  );
  console.log(
    '  - Keychain: allow "Gemini Keys" / the "Gemini Safe Storage" prompt with Always Allow.'
  );
}

// ---------------------------------------------------------------------------
// RPC mode (Node >= 22 global WebSocket)
// ---------------------------------------------------------------------------

let activeWebSocket = null;

function closeActiveWebSocket() {
  if (activeWebSocket) {
    try {
      activeWebSocket.close();
    } catch {}
    activeWebSocket = null;
  }
}

function buildWsUrl(port, t3Version) {
  return (
    `ws://127.0.0.1:${port}/ws?orchestrationProtocol=2` +
    "&clientCapabilities=settingsSecretReferences%2ChttpUsageLimitSources" +
    "&frameParts=1&ackWindow=4&clientSurface=desktop" +
    `&clientAppVersion=${encodeURIComponent(t3Version)}` +
    "&clientDeviceType=desktop&clientOs=macos&connectionMethod=direct"
  );
}

function issueToken(t3Bin) {
  let out;
  try {
    out = execFileSync(
      t3Bin,
      ["auth", "session", "issue", "--ttl", "5m", "--token-only", "--label", AUTH_LABEL],
      { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }
    );
  } catch (err) {
    const detail = err && err.stderr ? String(err.stderr).trim() : "";
    throw new Error(
      `failed to issue a T3 auth session via ${t3Bin}` +
        (detail ? `: ${detail}` : ` (exit ${err && err.status})`)
    );
  }
  const lines = out
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter(Boolean);
  if (!lines.length) throw new Error("t3 auth session issue produced no token");
  return lines[lines.length - 1];
}

function revokeSessions(t3Bin, label) {
  let out;
  try {
    out = execFileSync(t3Bin, ["auth", "session", "list"], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    });
  } catch {
    return;
  }
  const ids = [];
  let sessionId = null;
  for (const line of out.split(/\r?\n/)) {
    const match = line
      .trim()
      .match(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
    if (match) {
      sessionId = match[0];
      continue;
    }
    if (sessionId && line.includes("client:") && line.includes(label)) {
      ids.push(sessionId);
      sessionId = null;
    }
  }
  for (const id of new Set(ids)) {
    try {
      execFileSync(t3Bin, ["auth", "session", "revoke", id], { stdio: "ignore" });
      console.log(`Revoked temporary T3 auth session ${id}`);
    } catch {}
  }
}

async function applyRpcUpserts({ port, token, t3Version, instanceId, instance, shouldRestart }) {
  const url = buildWsUrl(port, t3Version);
  let ws;
  try {
    ws = new WebSocket(url, { headers: { Authorization: `Bearer ${token}` } });
  } catch (err) {
    throw new Error(`failed to open WebSocket to 127.0.0.1:${port}: ${err.message}`);
  }
  activeWebSocket = ws;

  let nextId = 1;
  const pending = new Map();
  let closed = false;

  const rejectPending = (error) => {
    for (const [id, entry] of pending) {
      clearTimeout(entry.timer);
      pending.delete(id);
      entry.reject(error);
    }
  };

  const send = (enabled) =>
    new Promise((resolve, reject) => {
      if (closed) {
        reject(new Error("WebSocket is closed"));
        return;
      }
      const id = nextId++;
      const timer = setTimeout(() => {
        if (pending.has(id)) {
          pending.delete(id);
          reject(new Error(`request ${id} timed out`));
        }
      }, RPC_REQUEST_TIMEOUT_MS);
      pending.set(id, { resolve, reject, timer });
      const payloadInstance = { ...instance, enabled };
      try {
        ws.send(
          JSON.stringify({
            _tag: "Request",
            id,
            tag: "server.updateSettings",
            payload: {
              patch: {},
              providerInstanceMutation: {
                operation: "upsert",
                instanceId,
                instance: payloadInstance,
              },
            },
            headers: [],
          })
        );
      } catch (err) {
        clearTimeout(timer);
        pending.delete(id);
        reject(err);
      }
    });

  ws.addEventListener("message", (ev) => {
    let msg;
    try {
      msg = JSON.parse(ev.data);
    } catch {
      return;
    }
    if (msg._tag === "Ping") {
      try {
        ws.send(JSON.stringify({ _tag: "Pong" }));
      } catch {}
      return;
    }
    if (msg._tag === "Exit" && pending.has(msg.requestId)) {
      const entry = pending.get(msg.requestId);
      pending.delete(msg.requestId);
      clearTimeout(entry.timer);
      entry.resolve(msg.exit);
    }
  });
  ws.addEventListener("close", () => {
    closed = true;
    rejectPending(new Error("WebSocket closed unexpectedly"));
  });
  ws.addEventListener("error", () => {
    if (closed) return;
    closed = true;
    rejectPending(
      new Error(`WebSocket connection failed (is the T3 server running on port ${port}?)`)
    );
  });

  await new Promise((resolve, reject) => {
    let settled = false;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      try {
        ws.close();
      } catch {}
      reject(new Error(`WebSocket connection timed out after 10s (port ${port})`));
    }, RPC_CONNECT_TIMEOUT_MS);
    ws.addEventListener(
      "open",
      () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        resolve();
      },
      { once: true }
    );
    ws.addEventListener(
      "error",
      () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        reject(
          new Error(`WebSocket connection failed (is the T3 server running on port ${port}?)`)
        );
      },
      { once: true }
    );
    ws.addEventListener(
      "close",
      () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        reject(
          new Error(`WebSocket closed before opening (is the T3 server running on port ${port}?)`)
        );
      },
      { once: true }
    );
  });

  const enable = async () => {
    let on = await send(true);
    if (on && on._tag !== "Success") {
      await sleep(500);
      on = await send(true);
    }
    if (!on || on._tag !== "Success") {
      throw new Error("failed to enable provider instance: " + JSON.stringify(on));
    }
  };

  let disabled = false;
  try {
    if (shouldRestart) {
      const off = await send(false);
      if (!off || off._tag !== "Success") {
        throw new Error("failed to disable provider instance: " + JSON.stringify(off));
      }
      disabled = true;
      await sleep(RESTART_DELAY_MS);
      await enable();
      disabled = false;
    } else {
      await enable();
    }
    await sleep(300);
  } catch (err) {
    if (disabled) {
      throw new Error(
        `${err.message} (provider "${instanceId}" may be left disabled; ` +
          "re-enable it in T3 settings or rerun setup)"
      );
    }
    throw err;
  } finally {
    closed = true;
    rejectPending(new Error("WebSocket closed"));
    if (activeWebSocket === ws) activeWebSocket = null;
    try {
      ws.close();
    } catch {}
  }
}

async function waitForSettings(settingsPath, instanceId, expectedCommandPath) {
  const deadline = Date.now() + SETTINGS_PERSIST_TIMEOUT_MS;
  let last = null;
  let found = false;
  while (Date.now() < deadline) {
    try {
      const parsed = JSON.parse(fs.readFileSync(settingsPath, "utf8"));
      const inst =
        isPlainObject(parsed) && isPlainObject(parsed.providerInstances)
          ? parsed.providerInstances[instanceId]
          : undefined;
      if (inst !== undefined) {
        last = inst;
        found = true;
      }
      if (
        isPlainObject(inst) &&
        inst.enabled === true &&
        isPlainObject(inst.config) &&
        inst.config.commandPath === expectedCommandPath
      ) {
        return inst;
      }
    } catch {}
    await sleep(SETTINGS_PERSIST_POLL_MS);
  }
  if (found) {
    const enabled = isPlainObject(last) ? last.enabled : undefined;
    const commandPath =
      isPlainObject(last) && isPlainObject(last.config) ? last.config.commandPath : undefined;
    throw new Error(
      `settings.json did not persist enabled: true with commandPath ${JSON.stringify(expectedCommandPath)} ` +
        `within ${SETTINGS_PERSIST_TIMEOUT_MS / 1000}s (saw enabled: ${JSON.stringify(enabled)}, ` +
        `commandPath: ${JSON.stringify(commandPath)})`
    );
  }
  throw new Error(
    `settings.json did not show provider instance "${instanceId}" within ${SETTINGS_PERSIST_TIMEOUT_MS / 1000}s`
  );
}

function scanTraceProbe(tracePath, traceOffset) {
  // T3's probeConfiguration span does not include the provider instance id, so
  // match the first Success recorded after the update.
  let size;
  try {
    size = fs.statSync(tracePath).size;
  } catch {
    return { probe: null, nextOffset: traceOffset };
  }
  if (size < traceOffset) traceOffset = 0;
  if (size <= traceOffset) return { probe: null, nextOffset: traceOffset };
  let fd;
  try {
    fd = fs.openSync(tracePath, "r");
    const buf = Buffer.alloc(size - traceOffset);
    const bytesRead = fs.readSync(fd, buf, 0, buf.length, traceOffset);
    const chunk = buf.subarray(0, bytesRead);
    const lastNewline = chunk.lastIndexOf(0x0a);
    if (lastNewline < 0) return { probe: null, nextOffset: traceOffset };
    const nextOffset = traceOffset + lastNewline + 1;
    const complete = chunk.subarray(0, lastNewline).toString("utf8");
    for (const line of complete.split("\n")) {
      if (!line.includes("AcpRegistryProbe.probeConfiguration")) continue;
      try {
        const parsed = JSON.parse(line);
        if (parsed.exit && parsed.exit._tag === "Success") {
          return { probe: parsed, nextOffset };
        }
      } catch {}
    }
    return { probe: null, nextOffset };
  } catch {
    return { probe: null, nextOffset: traceOffset };
  } finally {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {}
    }
  }
}

async function waitForProbeSuccess(tracePath, initialOffset, timeoutSeconds) {
  let traceOffset = initialOffset;
  const deadline = Date.now() + timeoutSeconds * 1000;
  while (Date.now() < deadline) {
    const scan = scanTraceProbe(tracePath, traceOffset);
    traceOffset = scan.nextOffset;
    if (scan.probe) return scan.probe;
    await sleep(PROBE_POLL_MS);
  }
  throw new Error(`ACP probe did not report Success within ${timeoutSeconds}s (see ${tracePath})`);
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

async function execute(opts, setCleanup) {
  const { commandPath, warning } = resolveCommandPath(opts.commandPath);
  if (warning) console.error(warning);

  const settingsPath = path.join(opts.baseDir, "userdata", "settings.json");
  const tracePath = path.join(opts.baseDir, "userdata", "logs", "server.trace.ndjson");

  const read = readSettingsFile(settingsPath);
  const settings = read.settings;
  const instances = isPlainObject(settings.providerInstances) ? settings.providerInstances : {};
  const hasExisting = Object.prototype.hasOwnProperty.call(instances, opts.instanceId);
  const existing = hasExisting ? instances[opts.instanceId] : undefined;

  const instance = buildInstance(existing, opts, commandPath);

  const duplicateIds = findDuplicateInstances(instances, opts.instanceId);
  for (const id of duplicateIds) {
    console.error(
      `note: provider instance "${id}" already appears to configure gemini-task-acp; ` +
        "continuing may leave a duplicate provider (pass --instance-id to pick which entry to update)."
    );
  }

  const portOpen = await checkPortOpen(opts.port);
  const hasWebSocket = typeof WebSocket === "function";
  const t3 = resolveT3(opts.baseDir);
  const mode = chooseMode(opts, { portOpen, hasWebSocket, t3 });

  const wasEnabled = hasExisting && isPlainObject(existing) && existing.enabled === true;
  const shouldRestart = mode === "rpc" && wasEnabled && !opts.noRestart;

  if (opts.dryRun) {
    const summary = {
      dryRun: true,
      mode,
      instanceId: opts.instanceId,
      settingsPath,
      restart: shouldRestart,
      instance: sanitizeInstance(instance),
    };
    if (duplicateIds.length) summary.duplicateInstanceIds = duplicateIds;
    console.log(JSON.stringify(summary, null, 2));
    return 0;
  }

  if (mode === "file") {
    const { backupPath } = writeSettingsFile(settingsPath, settings, opts.instanceId, instance);
    console.log("mode: file");
    console.log(`updated ${settingsPath}` + (backupPath ? ` (backup: ${backupPath})` : ""));
    console.log("Start or restart T3 Code to load the gemini-task-acp provider.");
    printFirstRunReminder();
    return 0;
  }

  if (!portOpen) {
    throw new Error(
      `no T3 server is listening on 127.0.0.1:${opts.port}; start T3 Code first or rerun with --mode file.`
    );
  }

  let traceOffset = 0;
  try {
    traceOffset = fs.statSync(tracePath).size;
  } catch {}

  let token = null;
  let revoked = false;
  const revokeOnce = () => {
    if (revoked || !token) return;
    revoked = true;
    revokeSessions(t3.bin, AUTH_LABEL);
  };
  setCleanup(() => {
    closeActiveWebSocket();
    revokeOnce();
  });

  try {
    token = issueToken(t3.bin);
    await applyRpcUpserts({
      port: opts.port,
      token,
      t3Version: t3.version,
      instanceId: opts.instanceId,
      instance,
      shouldRestart,
    });
    await waitForSettings(settingsPath, opts.instanceId, commandPath);
    const skipProbe = wasEnabled && opts.noRestart;
    const probe = skipProbe ? null : await waitForProbeSuccess(tracePath, traceOffset, opts.timeout);
    const duration =
      probe && typeof probe.durationMs === "number" ? ` (${Math.round(probe.durationMs)}ms)` : "";
    console.log("mode: rpc");
    if (shouldRestart) {
      console.log(
        `restarted provider instance "${opts.instanceId}" (off -> on); ACP probe Success${duration}`
      );
    } else if (wasEnabled && opts.noRestart) {
      console.log(
        `updated provider instance "${opts.instanceId}" ` +
          "(restart and ACP re-probe skipped via --no-restart); settings.json verified"
      );
    } else {
      console.log(`enabled provider instance "${opts.instanceId}"; ACP probe Success${duration}`);
    }
    printFirstRunReminder();
    return 0;
  } finally {
    closeActiveWebSocket();
    revokeOnce();
  }
}

async function runSetupT3(argv = process.argv.slice(2), env = process.env) {
  let opts;
  try {
    opts = parseArgs(argv, env);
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

  let activeCleanup = null;
  const onSigint = () => {
    try {
      if (activeCleanup) activeCleanup();
    } catch {}
    process.exit(130);
  };
  process.once("SIGINT", onSigint);
  try {
    return await execute(opts, (cleanup) => {
      activeCleanup = cleanup;
    });
  } catch (err) {
    console.error(`error: ${err && err.message ? err.message : String(err)}`);
    return 1;
  } finally {
    process.removeListener("SIGINT", onSigint);
  }
}

module.exports = { runSetupT3 };

if (require.main === module) {
  runSetupT3().then((code) => {
    process.exitCode = code;
  });
}
