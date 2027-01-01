#!/usr/bin/env node
"use strict";

// Configure the gemini-task-acp provider in T3 Code.
//
// Node >= 18 is enough for --help, --dry-run, and file mode. RPC mode needs
// Node >= 22 (global WebSocket) and the local `t3` CLI.

const fs = require("fs");
const os = require("os");
const path = require("path");
const crypto = require("crypto");
const { execFileSync, execFile } = require("child_process");
const {
  DEFAULT_PORT,
  DEFAULT_TIMEOUT_SECONDS,
  DEFAULT_INSTANCE_ID,
  DEFAULT_AGENT_ID,
  isPlainObject,
  isNpxCommandPath,
  isDocumentedNpxFallbackArgs,
  validInstanceId,
  isGeminiTaskAcpInstance,
  isExecutableFile,
  resolveT3,
  checkPortOpen,
  closeActiveWebSocket,
  issueToken,
  revokeSessions,
  applyRpcUpserts,
  waitForSettings,
  waitForProbeSuccess,
} = require("./t3-rpc.js");
const {
  DEFAULT_ACK_TIMEOUT_MS,
  DEFAULT_TTL_SECONDS,
  SETTINGS_PANE_PATH,
  RESULT_FILE,
  SCHEMA_VERSION,
  secureReadJson,
  resolveProviderStateDirectory,
  createRequest: createAccessibilityRequest,
  readResult: readAccessibilityResult,
  waitForAck: waitForAccessibilityAck,
  cleanupOwnRequest: cleanupOwnAccessibilityRequest,
  inspectLauncherSignature,
  printAccessibilityResult,
} = require("./setup-accessibility.js");

const DEFAULT_DISPLAY_NAME = "Gemini";
const AUTH_LABEL = "setup-t3";
const DOCTOR_CHECK_TIMEOUT_MS = 8000;
const KEYCHAIN_CHECK_TIMEOUT_MS = 120000;
const OVERRIDE_GEMINI_ENGLISH_CMD =
  "defaults write com.google.GeminiMacOS AppleLanguages -array en";
// A host Accessibility snapshot is a point-in-time check written by the T3-launched
// provider. Older receipts are reported as stale instead of as a current grant state.
const HOST_ACCESSIBILITY_SNAPSHOT_STALE_AFTER_SECONDS = 24 * 60 * 60;

const USAGE = `Configure the gemini-task-acp provider in T3 Code.

Usage:
  gemini-task-acp setup [--dry-run]

Options:
  --dry-run   Show the chosen mode, restart decision and sanitized instance JSON
              without writing files or issuing tokens
  -h, --help  Show this help

Environment:
  T3CODE_HOME  T3 data directory (default: "$HOME/.t3")
  T3_PORT      T3 local server port, 1..65535 (default: 3773)

Modes:
  Automatically uses rpc when T3 is reachable with Node 22+ and the t3 CLI
  (restarting an already-enabled instance and waiting for the ACP probe);
  otherwise edits userdata/settings.json atomically while T3 is stopped.

Accessibility:
  macOS attributes Accessibility to the responsible process (the T3 launcher).
  In an interactive terminal, setup writes a short-lived one-shot request so
  the T3-launched provider asks macOS for the prompt under T3.

Keychain:
  In an interactive terminal (outside CI), setup requests Keychain access
  when ChatInfo2.store is readable and Keychain access is not yet authorized.
  Choose Always Allow on the "Gemini Safe Storage" prompt.

After setup, enable the T3 entry in System Settings > Privacy & Security >
Accessibility.`;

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

function isInteractiveTty() {
  return Boolean(process.stdin.isTTY && process.stdout.isTTY);
}

function isCiEnvironment(env) {
  const raw = env && typeof env.CI === "string" ? env.CI.trim().toLowerCase() : "";
  return raw !== "" && raw !== "false" && raw !== "0";
}

function resolveLauncherPath(baseDir) {
  return path.resolve(baseDir, "runtime", "launcher", "t3");
}

function parseTimeout(raw, source) {
  const value = Number(raw);
  if (!Number.isFinite(value) || value <= 0) {
    throw new UsageError(`${source} must be a positive number (got ${JSON.stringify(raw)})`);
  }
  return value;
}

function parseArgs(argv, env, legacy) {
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
    noCheck: false,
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
      const value = inlineValue ?? args[++i];
      if (value === undefined || value.startsWith("-")) {
        throw new UsageError(`${arg} requires a value`);
      }
      return value;
    };
    const noInline = () => {
      if (inlineValue !== undefined) throw new UsageError(`${arg} does not take a value`);
    };
    // Only the old "setup t3" spelling accepts the v0.3 setup options.
    if (!legacy && !["--dry-run", "-h", "--help"].includes(arg)) {
      throw new UsageError(arg.startsWith("-") ? `Unknown option: ${arg}` : `Unexpected argument: ${arg}`);
    }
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
        if (!["auto", "file", "rpc"].includes(opts.mode)) {
          throw new UsageError(`--mode must be one of auto, rpc, file (got ${JSON.stringify(opts.mode)})`);
        }
        break;
      case "--no-restart":
        noInline();
        opts.noRestart = true;
        break;
      case "--no-check":
        noInline();
        opts.noCheck = true;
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
  if (!validInstanceId(opts.instanceId)) throw new UsageError("invalid --instance-id");
  if (opts.displayNameExplicit && !opts.displayName.trim()) {
    throw new UsageError("--display-name must not be empty");
  }
  if (opts.commandPath !== null && !opts.commandPath.trim()) {
    throw new UsageError("--command-path must not be empty");
  }
  return opts;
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
      'warning: gemini-task-acp was not found on PATH; using "gemini-task-acp" as config.commandPath.',
  };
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

function buildInstance(existing, opts, commandPath) {
  if (existing !== undefined) {
    const driver = isPlainObject(existing) ? existing.driver : undefined;
    const source =
      isPlainObject(existing) && isPlainObject(existing.config) ? existing.config.source : undefined;
    if (!isPlainObject(existing) || driver !== "acpRegistry" || source !== "local") {
      throw new Error(
        `provider instance "${opts.instanceId}" already exists with driver ${JSON.stringify(driver)} ` +
          `and config.source ${JSON.stringify(source)}; refusing to overwrite it.`
      );
    }
    if (!isGeminiTaskAcpInstance(existing)) {
      const agentId = existing.config.agentId;
      const existingCommandPath = existing.config.commandPath;
      throw new Error(
        `provider instance "${opts.instanceId}" already exists as an unrelated local acpRegistry ` +
          `provider (agentId ${JSON.stringify(agentId)}, commandPath ${JSON.stringify(existingCommandPath)}); ` +
          "refusing to overwrite it."
      );
    }
    const merged = deepClone(existing);
    if (opts.displayNameExplicit) merged.displayName = opts.displayName;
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
  if (opts.mode === "file" && portOpen) {
    throw new Error("T3 Code is running. Refusing to edit settings.json in file mode.");
  }
  if (!portOpen && opts.mode !== "rpc") return "file";
  if (!portOpen) throw new Error(`T3 Code is not listening on 127.0.0.1:${opts.port}`);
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

function writeSettingsFile(settingsPath, settings, instanceId, instance, readMeta = {}) {
  const next = deepClone(settings);
  next.providerInstances = {
    ...(isPlainObject(next.providerInstances) ? next.providerInstances : {}),
    [instanceId]: deepClone(instance),
  };

  const fileMode = readMeta.fileMode ?? 0o600;
  const hasExistingFile = Boolean(readMeta.rawText);

  const dir = path.dirname(settingsPath);
  fs.mkdirSync(dir, { recursive: true });

  let backupPath = null;
  if (hasExistingFile) {
    backupPath = createSecureBackup(settingsPath, readMeta.rawText);
  }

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
    `  - Accessibility: T3 Code (the launcher that spawns gemini-task-acp) needs its own grant in ${SETTINGS_PANE_PATH}; this terminal's grant is separate.`
  );
  console.log(
    '  - Keychain: allow "Gemini Keys" / the "Gemini Safe Storage" prompt with Always Allow (rerun `gemini-task-acp setup` from an interactive terminal).'
  );
  console.log(
    "  - Verify: run `gemini-task-acp doctor` (read-only status check)."
  );
}

function resolveDoctorCandidates(opts, commandPath, env) {
  const override = env && typeof env.GEMINI_TASK_ACP_BIN === "string" ? env.GEMINI_TASK_ACP_BIN.trim() : "";
  if (override) {
    return isExecutableFile(override) ? [override] : [];
  }
  const vendorBin = path.join(__dirname, "..", "vendor", "gemini-task-acp");
  const usableVendor = isExecutableFile(vendorBin) ? vendorBin : null;
  // Only inspect commandPath on disk when it contains a path separator; bare names
  // resolve via PATH, not process.cwd(). Never pick npx or npx cache paths.
  const usableCommandPath =
    typeof commandPath === "string" &&
    commandPath.includes(path.sep) &&
    !isNpxCommandPath(commandPath) &&
    !commandPath.includes(`${path.sep}_npx${path.sep}`) &&
    isExecutableFile(commandPath)
      ? commandPath
      : null;
  // Priority: GEMINI_TASK_ACP_BIN > local non-npx commandPath > bundled vendor binary.
  const ordered = [usableCommandPath, usableVendor];
  const unique = [];
  for (const candidate of ordered) {
    if (candidate && !unique.includes(candidate)) unique.push(candidate);
  }
  return unique;
}

function runReadOnlyDoctor(doctorBin, env, addCleanup) {
  return new Promise((resolve) => {
    let settled = false;
    let removeCleanup = null;
    const finish = (value) => {
      if (settled) return;
      settled = true;
      if (removeCleanup) {
        removeCleanup();
        removeCleanup = null;
      }
      resolve(value);
    };
    const childEnv = {
      ...(env || process.env),
      GEMINI_TASK_ACP_KEYCHAIN_INTERACTION: "0",
    };
    let child;
    try {
      child = execFile(
        doctorBin,
        ["doctor", "--json"],
        {
          env: childEnv,
          timeout: DOCTOR_CHECK_TIMEOUT_MS,
          maxBuffer: 1024 * 1024,
          encoding: "utf8",
          windowsHide: true,
        },
        (err, stdout) => {
          if (err || typeof stdout !== "string" || !stdout.trim()) {
            finish(null);
            return;
          }
          try {
            const parsed = JSON.parse(stdout);
            if (isPlainObject(parsed) && typeof parsed.ready === "boolean") {
              finish(parsed);
              return;
            }
          } catch {}
          finish(null);
        }
      );
    } catch {
      finish(null);
      return;
    }
    if (addCleanup) {
      removeCleanup = addCleanup(() => {
        try {
          child.kill("SIGTERM");
        } catch {}
      });
    }
  });
}

function runAuthorizeKeychain(doctorBin, env, addCleanup, timeoutMs = KEYCHAIN_CHECK_TIMEOUT_MS) {
  return new Promise((resolve) => {
    let settled = false;
    let removeCleanup = null;
    const finish = (value) => {
      if (settled) return;
      settled = true;
      if (removeCleanup) {
        removeCleanup();
        removeCleanup = null;
      }
      resolve(value);
    };
    // Keep normal env (do not force GEMINI_TASK_ACP_KEYCHAIN_INTERACTION=0).
    const childEnv = { ...(env || process.env) };
    let child;
    try {
      child = execFile(
        doctorBin,
        ["authorize-keychain", "--json"],
        {
          env: childEnv,
          timeout: timeoutMs,
          maxBuffer: 1024 * 1024,
          encoding: "utf8",
          windowsHide: true,
        },
        (err, stdout) => {
          if (err && err.killed) {
            finish({
              timedOut: true,
              keychainAuthorized: false,
              decryptVerified: false,
              keystoreState: "timeout",
            });
            return;
          }
          // Parse JSON even on exit code 1 (denied / error).
          if (typeof stdout === "string" && stdout.trim()) {
            try {
              const parsed = JSON.parse(stdout);
              if (isPlainObject(parsed) && typeof parsed.keychainAuthorized === "boolean") {
                finish({
                  ...parsed,
                  timedOut: false,
                });
                return;
              }
            } catch {}
          }
          finish({
            timedOut: false,
            keychainAuthorized: false,
            decryptVerified: false,
            keystoreState: "error",
            error:
              err && err.message
                ? err.message
                : "Keychain authorization did not return valid JSON",
          });
        }
      );
    } catch (err) {
      finish({
        timedOut: false,
        keychainAuthorized: false,
        decryptVerified: false,
        keystoreState: "error",
        error: err && err.message ? err.message : String(err),
      });
      return;
    }
    if (addCleanup) {
      removeCleanup = addCleanup(() => {
        try {
          child.kill("SIGTERM");
        } catch {}
      });
    }
  });
}

function formatSnapshotAge(ageSeconds) {
  if (ageSeconds < 60) return "just now";
  if (ageSeconds < 3600) return `${Math.floor(ageSeconds / 60)}m ago`;
  if (ageSeconds < 86400) return `${Math.floor(ageSeconds / 3600)}h ago`;
  return `${Math.floor(ageSeconds / 86400)}d ago`;
}

function describeHostAccessibility(host, nowMs = Date.now()) {
  if (!isPlainObject(host) || typeof host.trusted !== "boolean") {
    return { state: "missing", trusted: null, ageSeconds: null };
  }
  const updatedAt = host.updatedAt;
  if (typeof updatedAt !== "number" || !Number.isFinite(updatedAt) || updatedAt <= 0) {
    return { state: "unconfirmed", trusted: host.trusted, ageSeconds: null };
  }
  const ageSeconds = Math.max(0, Math.floor(nowMs / 1000) - Math.floor(updatedAt));
  if (ageSeconds > HOST_ACCESSIBILITY_SNAPSHOT_STALE_AFTER_SECONDS) {
    return { state: "stale", trusted: host.trusted, ageSeconds };
  }
  return {
    state: host.trusted ? "trusted" : "untrusted",
    trusted: host.trusted,
    ageSeconds,
  };
}

const HOST_RECEIPT_NONCE_RE = /^[A-Za-z0-9_-]{8,128}$/;

function normalizeHostReceipt(value) {
  if (!isPlainObject(value)) return null;
  if (typeof value.trusted !== "boolean" || typeof value.promptRequested !== "boolean") return null;
  if (
    typeof value.updatedAt !== "number" ||
    !Number.isFinite(value.updatedAt) ||
    value.updatedAt <= 0
  ) {
    return null;
  }
  return {
    trusted: value.trusted,
    promptRequested: value.promptRequested,
    updatedAt: value.updatedAt,
  };
}

// Reads the last provider-written Accessibility receipt in the state directory the provider
// actually uses. Mirrors the Swift result parser so an unreadable or malformed file is "missing".
// Only a final `complete` result is an authorization receipt; `claimed` merely means the
// T3-launched provider picked up the request and the outcome is still unknown.
function readHostAccessibilityReceipt(stateDir) {
  if (!stateDir) return null;
  const parsed = secureReadJson(path.join(stateDir, RESULT_FILE));
  if (!isPlainObject(parsed)) return null;
  if (parsed.schemaVersion !== SCHEMA_VERSION) return null;
  if (parsed.stage !== "complete") return null;
  if (typeof parsed.nonce !== "string" || !HOST_RECEIPT_NONCE_RE.test(parsed.nonce)) return null;
  return normalizeHostReceipt(parsed);
}

// Only a nonce-matched final ack from this run is a verified host receipt. `claimed` progress,
// timeouts and missing timestamps stay unknown instead of being reported as a grant state.
function hostAccessibilityFromAck(ackResult) {
  if (!isPlainObject(ackResult)) return null;
  if (ackResult.stage !== "complete") return null;
  return normalizeHostReceipt(ackResult);
}

function formatNonInteractiveAccessibilityLines(
  stateDir,
  { includeInteractiveHint = false, hostAccessibility } = {},
) {
  const hostReceipt =
    hostAccessibility === undefined ? readHostAccessibilityReceipt(stateDir) : hostAccessibility;
  const hostState = describeHostAccessibility(hostReceipt, Date.now());
  if (hostState.state === "trusted") {
    return [
      `  [ok] Accessibility (T3 host launcher): granted for the T3-launched provider (last recorded ${formatSnapshotAge(hostState.ageSeconds)}).`,
    ];
  }
  const lines = [
    "  [!!] Non-interactive terminal: no Accessibility request was written.",
    `  Enable the T3 entry in ${SETTINGS_PANE_PATH}.`,
  ];
  if (includeInteractiveHint) {
    lines.push(
      "  Run `gemini-task-acp setup` from an interactive terminal to queue a request for the next T3 launch."
    );
  }
  return lines;
}

function formatHostAccessibilityLine(hostState) {
  if (hostState.state === "missing") {
    return "  [next] Accessibility (T3 host launcher): unconfirmed — no T3-launched provider receipt recorded yet; rerun `gemini-task-acp setup` from an interactive terminal and start T3 Code";
  }
  if (hostState.state === "unconfirmed") {
    return `  [next] Accessibility (T3 host launcher): unconfirmed — receipt has no timestamp (last recorded as ${
      hostState.trusted ? "granted" : "not granted"
    }); rerun \`gemini-task-acp setup\` from an interactive terminal and start T3 Code`;
  }
  const age = formatSnapshotAge(hostState.ageSeconds);
  if (hostState.state === "stale") {
    return `  [warn] Accessibility (T3 host launcher): last recorded as ${
      hostState.trusted ? "granted" : "not granted"
    } ${age} (stale) — rerun \`gemini-task-acp setup\` from an interactive terminal and start T3 Code to refresh`;
  }
  if (hostState.state === "trusted") {
    return `  [ok] Accessibility (T3 host launcher): granted for the T3-launched provider (last recorded ${age})`;
  }
  return `  [!!] Accessibility (T3 host launcher): not granted for the T3-launched provider (last recorded ${age}) — rerun \`gemini-task-acp setup\` from an interactive terminal`;
}

function formatDoctorSummaryLines(report, options = {}) {
  const {
    keychainResult = null,
    keychainSkipped = null,
    now = Date.now(),
  } = options;
  const lines = [];
  // Setup entry points always pass the provider-scoped receipt or an explicit null. Only a
  // standalone caller that omits the option may fall back to the terminal doctor snapshot, which
  // describes the terminal environment's state directory rather than the T3-launched provider's.
  const hostReceipt =
    options.hostAccessibility === undefined
      ? report.hostAccessibility
      : isPlainObject(options.hostAccessibility)
        ? options.hostAccessibility
        : null;
  const hostState = describeHostAccessibility(hostReceipt, now);

  lines.push(formatHostAccessibilityLine(hostState));
  if (report.accessibilityTrusted === true) {
    lines.push(
      "  [ok] Accessibility: granted for this terminal/shell process (separate from the T3 launcher's grant)"
    );
  } else {
    lines.push(
      "  [!!] Accessibility: not granted for this terminal/shell process (separate from the T3 launcher's grant)"
    );
  }

  const versionTag =
    typeof report.geminiVersion === "string" && report.geminiVersion.trim()
      ? `v${report.geminiVersion.trim()}`
      : null;
  if (report.geminiInstalled !== true) {
    lines.push("  [!!] Gemini.app: not installed — install, open, and sign in to Gemini.app");
  } else if (report.geminiRunning !== true) {
    lines.push("  [!!] Gemini.app: installed, not running — open Gemini.app and switch to Task mode");
  } else if (report.geminiSignedIn === false) {
    lines.push("  [!!] Gemini.app: running, not signed in — sign in to Gemini.app");
  } else if (report.screenLocked === true) {
    lines.push("  [!!] Gemini.app: screen is locked — unlock your Mac");
  } else if (report.displayAsleep === true) {
    lines.push("  [!!] Gemini.app: display is asleep — wake your display");
  } else if (report.mainWindow !== true) {
    lines.push("  [!!] Gemini.app: running, no readable main window — open the Gemini.app main window");
  } else if (report.taskMode === false) {
    lines.push("  [warn] Gemini.app: running (not in Task mode) — switch Gemini.app to Task mode");
  } else {
    const parts = ["running"];
    if (report.geminiSignedIn === true) parts.push("signed in");
    if (report.taskMode === true) parts.push("Task mode");
    if (versionTag) parts.push(versionTag);
    lines.push(`  [ok] Gemini.app: ${parts.join(", ")}`);
  }

  if (report.storeReadable === true) {
    lines.push("  [ok] Local DB: ChatInfo2.store readable");
  } else {
    lines.push(
      "  [!!] Local DB: ChatInfo2.store not readable — open Gemini.app, sign in, and start a chat, then re-run setup or doctor"
    );
  }

  if (report.geminiUILanguageSupport === "unsupported") {
    const lang =
      typeof report.geminiUILanguage === "string" && report.geminiUILanguage.trim()
        ? report.geminiUILanguage.trim()
        : "non-en/zh-Hans";
    lines.push(
      `  [warn] Gemini UI language: ${lang} (only en/zh-Hans AX labels supported) — run: ${OVERRIDE_GEMINI_ENGLISH_CMD} (then restart Gemini.app)`
    );
  }

  if (
    report.geminiVersionCompatibility === "newer" ||
    report.geminiVersionCompatibility === "older"
  ) {
    const label = versionTag || "installed version";
    const baseline =
      typeof report.geminiVerifiedBaseline === "string" && report.geminiVerifiedBaseline.trim()
        ? ` (${report.geminiVerifiedBaseline.trim()})`
        : "";
    lines.push(
      `  [warn] Gemini version: ${label} is ${report.geminiVersionCompatibility} than verified baseline${baseline}`
    );
  }

  const keychainState =
    isPlainObject(report.keychain) && typeof report.keychain.state === "string"
      ? report.keychain.state
      : null;
  let keychainOk = false;
  let decryptFailed = false;

  if (report.storeReadable !== true) {
    lines.push(
      "  [next] Keychain: skipped because ChatInfo2.store is not readable — open Gemini.app, sign in, and start a chat, then rerun `gemini-task-acp setup` from an interactive terminal."
    );
  } else if (keychainResult) {
    if (keychainResult.timedOut) {
      lines.push(
        `  [!!] Keychain: authorization timed out after ${KEYCHAIN_CHECK_TIMEOUT_MS / 1000}s — rerun \`gemini-task-acp setup\` from an interactive terminal and choose Always Allow on "Gemini Safe Storage".`
      );
    } else if (keychainResult.keychainAuthorized === true) {
      if (keychainResult.decryptVerified === true) {
        keychainOk = true;
        lines.push("  [ok] Keychain: authorized (decrypt verified)");
      } else if (keychainResult.error === "no assistant row") {
        keychainOk = true;
        lines.push("  [warn] Keychain: authorized, no assistant reply available to verify decryption. Start a chat in Gemini.app.");
      } else {
        decryptFailed = true;
        lines.push("  [!!] Keychain: authorized, but decryption failed.");
      }
    } else {
      const detail =
        typeof keychainResult.error === "string" && keychainResult.error.trim()
          ? ` (${keychainResult.error.trim()})`
          : "";
      lines.push(
        `  [!!] Keychain: authorization denied or failed${detail} — rerun \`gemini-task-acp setup\` from an interactive terminal and choose Always Allow on "Gemini Safe Storage".`
      );
    }
  } else if (keychainState === "authorized") {
    keychainOk = true;
    lines.push("  [ok] Keychain: already authorized");
  } else if (keychainSkipped === "ci") {
    lines.push(
      '  [next] Keychain: not prompted in CI — rerun `gemini-task-acp setup` from an interactive terminal and choose Always Allow on "Gemini Safe Storage".'
    );
  } else {
    lines.push(
      '  [next] Keychain: not prompted in non-interactive terminal — rerun `gemini-task-acp setup` from an interactive terminal and choose Always Allow on "Gemini Safe Storage".'
    );
  }

  // The initial doctor snapshot predates interactive authorization. A confirmed host
  // receipt describes the T3-launched provider; the terminal's AX check and terminal
  // doctor readiness do not. Missing, stale or unconfirmed receipts stay unconfirmed.
  const hostConfirmedTrusted = hostState.state === "trusted";
  const providerAccessibilityOk = hostConfirmedTrusted;
  const keychainAuthorized =
    keychainResult?.keychainAuthorized === true || keychainState === "authorized";
  const allReady =
    !decryptFailed &&
    (report.ready === true
      ? hostConfirmedTrusted
      : keychainAuthorized && providerAccessibilityOk &&
        report.geminiInstalled && report.geminiRunning && report.mainWindow &&
        !report.screenLocked && !report.displayAsleep && report.storeReadable &&
        report.geminiSignedIn !== false) &&
    report.taskMode !== false &&
    report.geminiUILanguageSupport !== "unsupported";
  if (decryptFailed) {
    lines.push("  [next] Check Gemini.app sign-in and version compatibility before sending prompts. A read-only doctor check cannot verify decryption.");
  } else if (!allReady) {
    lines.push(
      "  [next] Fix the item(s) above, then run `gemini-task-acp doctor` (read-only)."
    );
  } else if (!keychainOk) {
    lines.push(
      "  [next] Rerun `gemini-task-acp setup` from an interactive terminal to finish Keychain setup."
    );
  }

  return lines;
}

async function printPostSetupCheck(opts, commandPath, env, addCleanup, options = {}) {
  const candidates = resolveDoctorCandidates(opts, commandPath, env);
  for (const doctorBin of candidates) {
    const report = await runReadOnlyDoctor(doctorBin, env, addCleanup);
    if (report) {
      const interactive = isInteractiveTty();
      const ci = isCiEnvironment(env);
      const keychainState =
        isPlainObject(report.keychain) && typeof report.keychain.state === "string"
          ? report.keychain.state
          : null;
      const shouldAuthorizeKeychain =
        interactive &&
        !ci &&
        !opts.dryRun &&
        report.storeReadable === true &&
        keychainState !== "authorized";

      let keychainResult = null;
      let keychainSkipped = null;
      if (shouldAuthorizeKeychain) {
        keychainResult = await runAuthorizeKeychain(doctorBin, env, addCleanup);
      } else if (ci) {
        keychainSkipped = "ci";
      } else if (!interactive) {
        keychainSkipped = "non-interactive";
      }

      console.log("");
      console.log(
        keychainResult !== null
          ? "Quick readiness check:"
          : "Quick readiness check (read-only):"
      );
      for (const line of formatDoctorSummaryLines(report, {
        keychainResult,
        keychainSkipped,
        hostAccessibility: options.hostAccessibility,
      })) {
        console.log(line);
      }
      return;
    }
  }
  printFirstRunReminder();
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

async function execute(opts, env, addCleanup) {
  const interactive = isInteractiveTty() && !isCiEnvironment(env);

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
        "continuing may leave a duplicate provider."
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

  const launcherPath = resolveLauncherPath(opts.baseDir);
  const launcherAvailable = isExecutableFile(launcherPath);
  const providerState = resolveProviderStateDirectory(instance, env);
  for (const warning of providerState.warnings) {
    console.error(`warning: ${warning}`);
  }
  const stateDir = providerState.stateDir;
  const openBin =
    env && typeof env.GEMINI_TASK_ACP_OPEN_BIN === "string" && env.GEMINI_TASK_ACP_OPEN_BIN.trim()
      ? env.GEMINI_TASK_ACP_OPEN_BIN.trim()
      : undefined;

  let signature = null;
  let signatureLoaded = false;
  const loadSignature = () => {
    if (!signatureLoaded) {
      signature = inspectLauncherSignature(launcherPath);
      signatureLoaded = true;
    }
    return signature;
  };

  const printManualGuidance = async () => {
    if (!launcherAvailable) {
      console.log("");
      console.log("Accessibility (T3-launched provider):");
      console.log(`  [!!] T3 launcher not found at ${launcherPath}.`);
      console.log("  Start or install T3 Code first, then rerun `gemini-task-acp setup`.");
      console.log(`  Enable T3 in ${SETTINGS_PANE_PATH}.`);
      return;
    }
    await printAccessibilityResult({
      launcherPath,
      signature: loadSignature(),
      result: { stage: "manual" },
      interactive,
      openBin,
    });
  };

  if (mode === "file") {
    const { backupPath } = writeSettingsFile(
      settingsPath,
      settings,
      opts.instanceId,
      instance,
      read
    );
    console.log("mode: file");
    console.log(`updated ${settingsPath}` + (backupPath ? ` (backup: ${backupPath})` : ""));
    console.log("Start or restart T3 Code to load the gemini-task-acp provider.");

    if (!launcherAvailable) {
      await printManualGuidance();
    } else if (!interactive) {
      const hostAccessibility = readHostAccessibilityReceipt(stateDir);
      console.log("");
      console.log("Accessibility (T3-launched provider):");
      for (const line of formatNonInteractiveAccessibilityLines(stateDir, {
        includeInteractiveHint: true,
        hostAccessibility,
      })) {
        console.log(line);
      }
    } else if (!stateDir) {
      await printManualGuidance();
    } else {
      let queued = null;
      try {
        queued = createAccessibilityRequest({
          stateDir,
          expectedResponsibleExecutable: launcherPath,
        });
      } catch (err) {
        console.error(`warning: failed to write Accessibility request: ${err.message}`);
      }
      if (queued) {
        await printAccessibilityResult({
          launcherPath,
          signature: loadSignature(),
          result: { stage: "queued", ttlSeconds: DEFAULT_TTL_SECONDS },
          interactive,
          openBin,
        });
      } else {
        await printManualGuidance();
      }
    }
    // The provider runs with its own state directory, which may differ from the terminal's
    // GEMINI_TASK_ACP_STATE_DIR and from the terminal doctor snapshot. File mode never waits
    // for an acknowledgement, so only a provider-scoped complete snapshot (or explicit null)
    // may reach the readiness summary.
    const hostAccessibility = readHostAccessibilityReceipt(stateDir);
    if (!opts.noCheck) {
      await printPostSetupCheck(opts, commandPath, env, addCleanup, { hostAccessibility });
    }
    return 0;
  }

  let traceOffset = 0;
  const refreshTraceOffset = () => {
    try {
      traceOffset = fs.statSync(tracePath).size;
    } catch {
      traceOffset = 0;
    }
  };
  refreshTraceOffset();

  let token = null;
  let revoked = false;
  const revokeOnce = () => {
    if (revoked || !token) return;
    revoked = true;
    revokeSessions(t3.bin, AUTH_LABEL);
  };

  let pendingRequest = null;
  let keepPendingRequest = false;
  let removeMarkerCleanup = null;
  let removeRpcCleanup = null;

  const cleanupPendingRequest = () => {
    if (!pendingRequest || keepPendingRequest) return;
    try {
      cleanupOwnAccessibilityRequest({ stateDir, nonce: pendingRequest.nonce });
    } catch {}
    pendingRequest = null;
  };

  const willSpawnProvider = !wasEnabled || shouldRestart;
  const stateDirMissing = interactive && launcherAvailable && willSpawnProvider && !stateDir;
  const shouldRequestAccessibility =
    interactive && launcherAvailable && willSpawnProvider && Boolean(stateDir);

  if (shouldRequestAccessibility) {
    try {
      pendingRequest = createAccessibilityRequest({
        stateDir,
        expectedResponsibleExecutable: launcherPath,
      });
      removeMarkerCleanup = addCleanup(cleanupPendingRequest);
    } catch (err) {
      console.error(`warning: failed to write Accessibility request: ${err.message}`);
      pendingRequest = null;
    }
  }

  removeRpcCleanup = addCleanup(() => {
    closeActiveWebSocket();
    revokeOnce();
  });

  let ackResult = null;
  try {
    token = issueToken(t3.bin, AUTH_LABEL);
    await applyRpcUpserts({
      port: opts.port,
      token,
      t3Version: t3.version,
      instanceId: opts.instanceId,
      instance,
      shouldRestart,
      onBeforeEnable: refreshTraceOffset,
    });
    await waitForSettings(settingsPath, opts.instanceId, commandPath);

    // The temporary RPC auth session is no longer needed once settings are verified. Revoke it
    // before the bounded probe/ack waits and before any System Settings `open` call.
    closeActiveWebSocket();
    revokeOnce();

    let probe = null;
    try {
      if (willSpawnProvider) probe = await waitForProbeSuccess(tracePath, traceOffset, opts.timeout);
    } catch (err) {
      if (pendingRequest) {
        // Print any already-available acknowledgement guidance before rethrowing the probe failure.
        const available = readAccessibilityResult(stateDir, pendingRequest.nonce);
        keepPendingRequest = true;
        if (removeMarkerCleanup) {
          removeMarkerCleanup();
          removeMarkerCleanup = null;
        }
        if (available) {
          await printAccessibilityResult({
            launcherPath,
            signature: loadSignature(),
            result: available,
            ackTimeoutMs: DEFAULT_ACK_TIMEOUT_MS,
            interactive,
            openBin,
          });
        }
      }
      throw err;
    }

    if (pendingRequest) {
      ackResult = await waitForAccessibilityAck({
        stateDir,
        nonce: pendingRequest.nonce,
      });
      // Keep an unclaimed request for its TTL so a later T3 launch can consume it.
      keepPendingRequest = true;
      if (removeMarkerCleanup) {
        removeMarkerCleanup();
        removeMarkerCleanup = null;
      }
    }

    if (pendingRequest && ackResult) {
      await printAccessibilityResult({
        launcherPath,
        signature: loadSignature(),
        result: ackResult,
        ackTimeoutMs: DEFAULT_ACK_TIMEOUT_MS,
        interactive,
        openBin,
      });
    } else if (!launcherAvailable) {
      await printManualGuidance();
    } else if (!interactive) {
      const hostAccessibility = readHostAccessibilityReceipt(stateDir);
      console.log("");
      console.log("Accessibility (T3-launched provider):");
      for (const line of formatNonInteractiveAccessibilityLines(stateDir, { hostAccessibility })) {
        console.log(line);
      }
    } else if (stateDirMissing) {
      await printManualGuidance();
    } else if (shouldRequestAccessibility && !pendingRequest) {
      await printManualGuidance();
    }

    const duration =
      probe && typeof probe.durationMs === "number" ? ` (${Math.round(probe.durationMs)}ms)` : "";
    console.log("mode: rpc");
    if (!willSpawnProvider) {
      console.log(`updated provider instance "${opts.instanceId}" without restarting or probing it`);
    } else if (shouldRestart) {
      console.log(
        `restarted provider instance "${opts.instanceId}" (off -> on); ACP probe Success${duration}`
      );
    } else {
      console.log(`enabled provider instance "${opts.instanceId}"; ACP probe Success${duration}`);
    }
  } catch (err) {
    cleanupPendingRequest();
    throw err;
  } finally {
    closeActiveWebSocket();
    revokeOnce();
    if (removeMarkerCleanup) {
      removeMarkerCleanup();
      removeMarkerCleanup = null;
    }
    if (removeRpcCleanup) {
      removeRpcCleanup();
      removeRpcCleanup = null;
    }
  }
  // A nonce-matched complete ack from this run takes priority. Otherwise only a provider-scoped
  // complete snapshot is allowed; a claimed/timeout ack stays an explicit null (unknown).
  const hostAccessibility = pendingRequest
    ? hostAccessibilityFromAck(ackResult)
    : readHostAccessibilityReceipt(stateDir);
  if (!opts.noCheck) {
    await printPostSetupCheck(opts, commandPath, env, addCleanup, {
      hostAccessibility,
    });
  }
  return 0;
}

async function runSetupT3(argv = process.argv.slice(2), env = process.env, legacy = false) {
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
    return await execute(opts, env, addCleanup);
  } catch (err) {
    console.error(`error: ${err && err.message ? err.message : String(err)}`);
    return 1;
  } finally {
    process.removeListener("SIGINT", onSigint);
  }
}

module.exports = {
  KEYCHAIN_CHECK_TIMEOUT_MS,
  runSetupT3,
  formatDoctorSummaryLines,
  resolveDoctorCandidates,
  runAuthorizeKeychain,
};

if (require.main === module) {
  runSetupT3().then((code) => {
    process.exitCode = code;
  });
}
