"use strict";

// One-shot Accessibility prompt request/acknowledgement helpers for `gemini-task-acp setup`.
//
// TCC attributes Accessibility to the responsible process (the T3 launcher), not to
// gemini-task-acp. setup therefore writes a short-lived request file; the T3-launched
// gemini-task-acp ACP process claims it, verifies its ancestor chain, and asks macOS for the
// prompt under T3's responsible process. This module never grants Accessibility and never
// modifies TCC.

const fs = require("fs");
const os = require("os");
const path = require("path");
const crypto = require("crypto");
const { spawnSync, execFile } = require("child_process");

const REQUEST_FILE = "accessibility-prompt-request.json";
const CLAIM_FILE_PREFIX = "accessibility-prompt-request.claimed.";
const RESULT_FILE = "accessibility-prompt-result.json";
const SCHEMA_VERSION = 1;
const DEFAULT_TTL_SECONDS = 900;
const DEFAULT_ACK_TIMEOUT_MS = 5000;
const DEFAULT_ACK_POLL_MS = 100;
const MAX_JSON_BYTES = 16 * 1024;
const SETTINGS_PANE_URL =
  "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility";
const SETTINGS_PANE_PATH = "System Settings > Privacy & Security > Accessibility";
const DEFAULT_CODESIGN_BIN = "/usr/bin/codesign";
const DEFAULT_OPEN_BIN = "/usr/bin/open";
const NONCE_RE = /^[A-Za-z0-9_-]{8,128}$/;

const defaultSleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function isPlainObject(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function stateDirectory(env = process.env) {
  const override =
    env && typeof env.GEMINI_TASK_ACP_STATE_DIR === "string"
      ? env.GEMINI_TASK_ACP_STATE_DIR.trim()
      : "";
  if (override) return path.resolve(override);
  const home =
    env && typeof env.HOME === "string" && env.HOME.trim() ? env.HOME.trim() : os.homedir();
  return path.join(home, ".config", "gemini-task-acp");
}

function providerEnvironmentValues(instance) {
  const values = new Map();
  if (!isPlainObject(instance) || !Array.isArray(instance.environment)) return values;
  for (const entry of instance.environment) {
    if (!isPlainObject(entry) || typeof entry.name !== "string") continue;
    const name = entry.name.trim();
    if (!name || typeof entry.value !== "string") continue;
    values.set(name, entry.value.trim());
  }
  return values;
}

// Resolves the state directory the T3-launched provider will actually use. The provider does not
// inherit the terminal's environment, so a terminal-only GEMINI_TASK_ACP_STATE_DIR is ignored.
function resolveProviderStateDirectory(instance, env = process.env) {
  const warnings = [];
  const providerEnv = providerEnvironmentValues(instance);
  const terminalHome =
    env && typeof env.HOME === "string" && env.HOME.trim() ? env.HOME.trim() : os.homedir();

  let providerHome = terminalHome;
  const providerHomeRaw = providerEnv.get("HOME") || "";
  if (providerHomeRaw) {
    if (path.isAbsolute(providerHomeRaw)) {
      providerHome = providerHomeRaw;
    } else {
      warnings.push(
        "provider environment HOME is not an absolute path; using the terminal HOME for the default Accessibility state directory"
      );
    }
  }

  const providerOverride = providerEnv.get("GEMINI_TASK_ACP_STATE_DIR") || "";
  if (providerOverride) {
    if (!path.isAbsolute(providerOverride)) {
      warnings.push(
        "provider environment GEMINI_TASK_ACP_STATE_DIR must be an absolute path (T3's working directory differs from this terminal); skipping the Accessibility request marker"
      );
      return { stateDir: null, source: "provider-invalid", warnings };
    }
    return { stateDir: path.resolve(providerOverride), source: "provider-env", warnings };
  }

  const defaultDir = path.join(providerHome, ".config", "gemini-task-acp");
  const terminalOverride =
    env && typeof env.GEMINI_TASK_ACP_STATE_DIR === "string"
      ? env.GEMINI_TASK_ACP_STATE_DIR.trim()
      : "";
  if (terminalOverride) {
    let resolvedTerminal = null;
    try {
      resolvedTerminal = path.resolve(terminalOverride);
    } catch {}
    if (resolvedTerminal !== defaultDir) {
      warnings.push(
        "GEMINI_TASK_ACP_STATE_DIR in this terminal is ignored: the T3-launched provider does not inherit it. Using the provider's default state directory; set GEMINI_TASK_ACP_STATE_DIR in the T3 provider environment to override it."
      );
    }
  }
  return { stateDir: defaultDir, source: "provider-home", warnings };
}

function ensureStateDirectory(stateDir) {
  let st = null;
  try {
    st = fs.lstatSync(stateDir);
  } catch (err) {
    if (!err || err.code !== "ENOENT") {
      throw new Error(`cannot inspect state directory ${stateDir}: ${err.message}`);
    }
  }
  if (st) {
    if (st.isSymbolicLink()) {
      throw new Error(`refusing symlink state directory: ${stateDir}`);
    }
    if (!st.isDirectory()) {
      throw new Error(`state directory is not a directory: ${stateDir}`);
    }
    if (typeof process.getuid === "function" && st.uid !== process.getuid()) {
      throw new Error(`state directory is not owned by the current user: ${stateDir}`);
    }
    if ((st.mode & 0o022) !== 0) {
      throw new Error(`refusing group/world-writable state directory: ${stateDir}`);
    }
    return;
  }
  fs.mkdirSync(path.dirname(stateDir), { recursive: true });
  try {
    fs.mkdirSync(stateDir, { mode: 0o700 });
    fs.chmodSync(stateDir, 0o700);
  } catch (err) {
    if (!err || err.code !== "EEXIST") {
      throw err;
    }
    ensureStateDirectory(stateDir);
  }
}

function secureReadJson(filePath, { maxBytes = MAX_JSON_BYTES } = {}) {
  let fd;
  try {
    const st = fs.lstatSync(filePath);
    if (st.isSymbolicLink() || !st.isFile()) return null;
    if (typeof process.getuid === "function" && st.uid !== process.getuid()) return null;
    if ((st.mode & 0o077) !== 0) return null;
    if (st.size > maxBytes) return null;
    const flags = fs.constants.O_RDONLY | (fs.constants.O_NOFOLLOW || 0);
    fd = fs.openSync(filePath, flags);
    const fst = fs.fstatSync(fd);
    if (!fst.isFile()) return null;
    if (typeof process.getuid === "function" && fst.uid !== process.getuid()) return null;
    if ((fst.mode & 0o077) !== 0) return null;
    if (fst.size > maxBytes) return null;
    const buffer = Buffer.alloc(fst.size);
    let offset = 0;
    while (offset < buffer.length) {
      const read = fs.readSync(fd, buffer, offset, buffer.length - offset, offset);
      if (read <= 0) break;
      offset += read;
    }
    const text = buffer.subarray(0, offset).toString("utf8");
    return JSON.parse(text);
  } catch {
    return null;
  } finally {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {}
    }
  }
}

function atomicWriteJson(filePath, value, mode = 0o600) {
  const dir = path.dirname(filePath);
  const tmpPath = path.join(
    dir,
    `.${path.basename(filePath)}.tmp.${process.pid}.${crypto.randomBytes(6).toString("hex")}`
  );
  let fd;
  try {
    try {
      const existing = fs.lstatSync(filePath);
      if (existing.isSymbolicLink() || !existing.isFile()) {
        throw new Error(`refusing to overwrite non-regular settings target: ${filePath}`);
      }
      if (typeof process.getuid === "function" && existing.uid !== process.getuid()) {
        throw new Error(`refusing to overwrite foreign-owned settings target: ${filePath}`);
      }
      if (existing.nlink > 1) {
        throw new Error(`refusing to overwrite hardlinked settings target: ${filePath}`);
      }
    } catch (err) {
      if (!err || err.code !== "ENOENT") {
        throw err;
      }
    }
    const flags =
      fs.constants.O_WRONLY |
      fs.constants.O_CREAT |
      fs.constants.O_EXCL |
      (fs.constants.O_NOFOLLOW || 0);
    fd = fs.openSync(tmpPath, flags, mode);
    fs.fchmodSync(fd, mode);
    fs.writeFileSync(fd, JSON.stringify(value) + "\n", "utf8");
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    fd = undefined;
    fs.renameSync(tmpPath, filePath);
  } catch (err) {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {}
    }
    try {
      fs.unlinkSync(tmpPath);
    } catch {}
    throw err;
  }
}

function unlinkIfExists(filePath) {
  try {
    fs.unlinkSync(filePath);
  } catch {}
}

function createRequest({
  stateDir,
  expectedResponsibleExecutable,
  ttlSeconds = DEFAULT_TTL_SECONDS,
  now = Date.now,
  nonce = null,
} = {}) {
  if (
    typeof expectedResponsibleExecutable !== "string" ||
    !expectedResponsibleExecutable.startsWith("/") ||
    expectedResponsibleExecutable.length > 4096 ||
    /[\0\r\n]/.test(expectedResponsibleExecutable)
  ) {
    throw new Error("expectedResponsibleExecutable must be an absolute path");
  }
  if (!Number.isFinite(ttlSeconds) || ttlSeconds <= 0) {
    throw new Error("ttlSeconds must be positive");
  }
  ensureStateDirectory(stateDir);
  const requestNonce = nonce || crypto.randomBytes(24).toString("hex");
  if (!NONCE_RE.test(requestNonce)) {
    throw new Error("invalid nonce");
  }
  const expiresAt = Math.floor(now() / 1000) + Math.floor(ttlSeconds);
  // Clear the shared result file from an earlier request so a stale result can never be matched.
  // Per-consumer claim files are created and unlinked by the Swift consumer.
  unlinkIfExists(path.join(stateDir, RESULT_FILE));
  const requestPath = path.join(stateDir, REQUEST_FILE);
  atomicWriteJson(
    requestPath,
    {
      schemaVersion: SCHEMA_VERSION,
      nonce: requestNonce,
      expectedResponsibleExecutable,
      expiresAt,
    },
    0o600
  );
  return { nonce: requestNonce, expiresAt, requestPath, stateDir };
}

function readResult(stateDir, nonce) {
  const parsed = secureReadJson(path.join(stateDir, RESULT_FILE));
  if (!isPlainObject(parsed)) return null;
  if (parsed.schemaVersion !== SCHEMA_VERSION) return null;
  if (parsed.nonce !== nonce) return null;
  if (parsed.stage !== "claimed" && parsed.stage !== "complete") return null;
  if (typeof parsed.trusted !== "boolean" || typeof parsed.promptRequested !== "boolean") {
    return null;
  }
  return {
    stage: parsed.stage,
    trusted: parsed.trusted,
    promptRequested: parsed.promptRequested,
    updatedAt: parsed.updatedAt,
  };
}

async function waitForAck({
  stateDir,
  nonce,
  timeoutMs = DEFAULT_ACK_TIMEOUT_MS,
  pollIntervalMs = DEFAULT_ACK_POLL_MS,
  now = Date.now,
  sleep = defaultSleep,
} = {}) {
  const deadline = now() + Math.max(0, timeoutMs);
  let claimed = null;
  for (;;) {
    const result = readResult(stateDir, nonce);
    if (result) {
      if (result.stage === "complete") return result;
      claimed = result;
    }
    const remaining = deadline - now();
    if (remaining <= 0) break;
    await sleep(Math.max(1, Math.min(pollIntervalMs, remaining)));
  }
  if (claimed) return claimed;
  return { stage: "timeout", trusted: false, promptRequested: false };
}

function cleanupOwnRequest({ stateDir, nonce } = {}) {
  const requestPath = path.join(stateDir, REQUEST_FILE);
  const parsed = secureReadJson(requestPath);
  if (!isPlainObject(parsed) || parsed.nonce !== nonce) return false;
  try {
    fs.unlinkSync(requestPath);
    return true;
  } catch {
    return false;
  }
}

function cleanupAckFiles({ stateDir, nonce } = {}) {
  const filePath = path.join(stateDir, RESULT_FILE);
  const parsed = secureReadJson(filePath);
  if (isPlainObject(parsed) && parsed.nonce === nonce) {
    unlinkIfExists(filePath);
  }
}

// ---------------------------------------------------------------------------
// Launcher signature summary (never prints certificate authority names)
// ---------------------------------------------------------------------------

function parseCodesignOutput(text) {
  const info = {};
  for (const line of String(text || "").split(/\r?\n/)) {
    const idx = line.indexOf("=");
    if (idx <= 0) continue;
    const key = line.slice(0, idx).trim();
    const value = line.slice(idx + 1).trim();
    if (key === "Identifier") info.identifier = value || null;
    else if (key === "TeamIdentifier") {
      info.teamIdentifier = value && value !== "not set" ? value : null;
    } else if (key === "Signature") info.signature = value.toLowerCase();
    else if (key === "CDHash") info.cdhash = value || null;
  }
  let signature = "unsigned";
  if (info.signature === "adhoc") signature = "adhoc";
  else if (info.teamIdentifier || info.signature) signature = "signed";
  return {
    signature,
    identifier: info.identifier || null,
    teamIdentifier: info.teamIdentifier || null,
    cdhash: info.cdhash || null,
  };
}

function inspectLauncherSignature(
  launcherPath,
  { spawn = spawnSync, codesignBin = DEFAULT_CODESIGN_BIN } = {}
) {
  const base = {
    path: launcherPath || null,
    exists: false,
    executable: false,
    signature: "missing",
    identifier: null,
    teamIdentifier: null,
    cdhash: null,
  };
  if (!launcherPath) return base;
  let st;
  try {
    st = fs.statSync(launcherPath);
  } catch {
    return base;
  }
  base.exists = st.isFile();
  if (!base.exists) return base;
  try {
    fs.accessSync(launcherPath, fs.constants.X_OK);
    base.executable = true;
  } catch {}
  let res;
  try {
    res = spawn(codesignBin, ["-dv", "--verbose=2", launcherPath], {
      encoding: "utf8",
      timeout: 5000,
    });
  } catch {
    return { ...base, signature: "unknown" };
  }
  const output = `${res && res.stdout ? res.stdout : ""}\n${res && res.stderr ? res.stderr : ""}`;
  const parsed = parseCodesignOutput(output);
  if (res && res.status === 0) return { ...base, ...parsed };
  if (!parsed.identifier) return { ...base, signature: "unsigned" };
  return { ...base, ...parsed };
}

function formatLauncherSignature(sig) {
  if (!sig || !sig.path) return null;
  if (!sig.exists) return `launcher: ${sig.path} (missing)`;
  const parts = [];
  if (sig.identifier) parts.push(`identifier: ${sig.identifier}`);
  if (sig.signature === "adhoc") parts.push("signature: ad-hoc");
  else if (sig.signature === "signed") {
    parts.push(`signature: signed${sig.teamIdentifier ? ` (team ${sig.teamIdentifier})` : ""}`);
  } else {
    parts.push(`signature: ${sig.signature}`);
  }
  if (sig.cdhash) parts.push(`cdhash: ${sig.cdhash.slice(0, 16)}`);
  return `launcher: ${sig.path} (${parts.join(", ")})`;
}

// ---------------------------------------------------------------------------
// Guidance and System Settings pane
// ---------------------------------------------------------------------------

function shouldAutoOpenSettings(result) {
  return Boolean(
    result &&
      result.stage === "complete" &&
      result.promptRequested === true &&
      result.trusted === false
  );
}

function formatAccessibilityGuidance({
  launcherPath,
  signature,
  result,
  ackTimeoutMs = DEFAULT_ACK_TIMEOUT_MS,
} = {}) {
  const lines = [];
  const sigLine = formatLauncherSignature(signature);
  if (sigLine) lines.push(`  ${sigLine}`);
  if (signature && signature.signature === "adhoc") {
    lines.push(
      "  note: the T3 launcher is ad-hoc signed; rebuilding or updating T3 changes its code identity and can invalidate the Accessibility grant."
    );
    lines.push(
      "  For a stable grant, sign the external custom T3 launcher with a fixed Apple Development identity (see CONTRIBUTING.md)."
    );
  }

  const stage = result && result.stage ? result.stage : "timeout";
  if (stage === "complete" && result.trusted === true) {
    lines.push(
      `  [ok] Accessibility: granted for the T3-launched provider (responsible process: ${
        launcherPath || "unknown"
      }).`
    );
    return lines;
  }

  if (stage === "complete" && result.promptRequested === true && result.trusted === false) {
    lines.push(
      "  [!!] Accessibility: the macOS prompt was requested for the T3-launched provider, but permission is still not granted."
    );
    lines.push(
      `  If a prompt appeared, enable the T3 entry in ${SETTINGS_PANE_PATH}.`
    );
    lines.push(
      "  If no prompt appeared, a stale or mismatched T3 Accessibility entry may exist:"
    );
    lines.push("    1. Quit T3.");
    lines.push(`    2. Open ${SETTINGS_PANE_PATH}.`);
    lines.push(
      "    3. Remove the old T3/`t3` entry with the minus button (this may affect official T3's grant)."
    );
    lines.push(
      "    4. Relaunch T3 and rerun `gemini-task-acp setup`; enable the new T3 entry."
    );
    lines.push(
      "  If no T3 entry exists, add the launcher with the plus button or rely on the next T3-launched request."
    );
    return lines;
  }

  if (stage === "manual") {
    lines.push("  [!!] Accessibility: no automatic request was delivered.");
    lines.push(
      `  Enable the T3 entry (not gemini-task-acp, Gemini, or your terminal) in ${SETTINGS_PANE_PATH}.`
    );
    lines.push(
      "  Quit T3, remove any stale T3/`t3` entry with the minus button, relaunch T3, and rerun `gemini-task-acp setup`."
    );
    return lines;
  }

  if (stage === "claimed") {
    lines.push(
      "  [..] Accessibility: request delivered to the T3-launched provider; final result is unconfirmed — still waiting for the T3-launched provider to report it."
    );
    lines.push(
      "  Wait for the T3-launched provider to finish its Accessibility check, then run `gemini-task-acp doctor` to confirm the final result."
    );
    return lines;
  }

  if (stage === "complete") {
    lines.push("  [!!] Accessibility: not granted for the T3-launched provider.");
  } else if (stage === "queued") {
    lines.push(
      "  [..] Accessibility: request queued for the next T3-launched provider."
    );
    lines.push(
      `  Start T3 Code to receive the request (valid for ${
        result.ttlSeconds || DEFAULT_TTL_SECONDS
      } seconds).`
    );
  } else {
    lines.push(
      `  [!!] Accessibility: request was written but not acknowledged within ${Math.round(
        ackTimeoutMs / 100
      ) / 10}s.`
    );
    lines.push(
      "  Start or restart T3 Code so the T3-launched provider can receive the request."
    );
  }
  lines.push(
    `  Enable the T3 entry (not gemini-task-acp, Gemini, or your terminal) in ${SETTINGS_PANE_PATH}.`
  );
  lines.push(
    "  If no prompt appears, a stale/mismatched T3 entry may exist: quit T3, remove the old T3/`t3` entry with the minus button, relaunch T3, and rerun setup."
  );
  return lines;
}

function openAccessibilitySettings({
  interactive,
  execFileImpl = execFile,
  openBin = DEFAULT_OPEN_BIN,
  timeoutMs = 5000,
} = {}) {
  return new Promise((resolve) => {
    if (!interactive) {
      resolve({ opened: false, reason: "non-interactive" });
      return;
    }
    try {
      execFileImpl(openBin, [SETTINGS_PANE_URL], { timeout: timeoutMs }, (err) => {
        if (err) {
          resolve({
            opened: false,
            reason: "open-failed",
            error: err.message || String(err),
          });
          return;
        }
        resolve({ opened: true });
      });
    } catch (err) {
      resolve({
        opened: false,
        reason: "open-failed",
        error: err && err.message ? err.message : String(err),
      });
    }
  });
}

async function printAccessibilityResult({
  launcherPath,
  signature,
  result,
  ackTimeoutMs = DEFAULT_ACK_TIMEOUT_MS,
  interactive,
  print = console.log,
  openBin = DEFAULT_OPEN_BIN,
  openSettings = openAccessibilitySettings,
} = {}) {
  print("");
  print("Accessibility (T3-launched provider):");
  for (const line of formatAccessibilityGuidance({
    launcherPath,
    signature,
    result,
    ackTimeoutMs,
  })) {
    print(line);
  }
  if (!shouldAutoOpenSettings(result)) return;
  if (!interactive) {
    print(`  Open ${SETTINGS_PANE_PATH} manually.`);
    return;
  }
  const opened = await openSettings({ interactive: true, openBin });
  if (opened && opened.opened) {
    print(`  Opened ${SETTINGS_PANE_PATH}.`);
  } else {
    print(`  Could not open System Settings automatically. Open ${SETTINGS_PANE_PATH} manually.`);
  }
}

module.exports = {
  REQUEST_FILE,
  CLAIM_FILE_PREFIX,
  RESULT_FILE,
  SCHEMA_VERSION,
  DEFAULT_TTL_SECONDS,
  DEFAULT_ACK_TIMEOUT_MS,
  DEFAULT_ACK_POLL_MS,
  MAX_JSON_BYTES,
  SETTINGS_PANE_URL,
  SETTINGS_PANE_PATH,
  DEFAULT_CODESIGN_BIN,
  DEFAULT_OPEN_BIN,
  stateDirectory,
  resolveProviderStateDirectory,
  ensureStateDirectory,
  secureReadJson,
  createRequest,
  readResult,
  waitForAck,
  cleanupOwnRequest,
  cleanupAckFiles,
  parseCodesignOutput,
  inspectLauncherSignature,
  formatLauncherSignature,
  shouldAutoOpenSettings,
  formatAccessibilityGuidance,
  openAccessibilitySettings,
  printAccessibilityResult,
};
