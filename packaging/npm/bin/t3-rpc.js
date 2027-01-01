"use strict";

// Shared T3 Code local WebSocket RPC, auth session, and ACP probe helpers.
// Used by `packaging/npm/bin/setup-t3.js`, `packaging/npm/bin/uninstall-t3.js`,
// and `scripts/restart-gemini-task-acp.mjs`.
//
// Node >= 18 is sufficient for non-RPC helpers; RPC functions require Node >= 22
// (global WebSocket) and the local `t3` CLI.

const fs = require("fs");
const os = require("os");
const net = require("net");
const path = require("path");
const crypto = require("crypto");
const { execFileSync } = require("child_process");

const DEFAULT_PORT = 3773;
const DEFAULT_TIMEOUT_SECONDS = 25;
const DEFAULT_INSTANCE_ID = "gemini";
const DEFAULT_AGENT_ID = "gemini-task-acp";
const T3_CLIENT_APP_VERSION_FALLBACK = "0.1.16";
const RESTART_DELAY_MS = 1200;
const RPC_REQUEST_TIMEOUT_MS = 20000;
const RPC_CONNECT_TIMEOUT_MS = 10000;
const SETTINGS_PERSIST_TIMEOUT_MS = 5000;
const SETTINGS_PERSIST_POLL_MS = 250;
const PROBE_POLL_MS = 500;
const T3_CLI_TIMEOUT_MS = 15000;
const WHICH_TIMEOUT_MS = 5000;
const SESSION_ID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function execT3Cli(t3Bin, args, options = {}) {
  const timeout = options.timeout ?? T3_CLI_TIMEOUT_MS;
  try {
    return execFileSync(t3Bin, args, {
      encoding: options.encoding ?? "utf8",
      stdio: options.stdio ?? ["ignore", "pipe", "pipe"],
      timeout,
      env: options.env,
    });
  } catch (err) {
    if (err && (err.killed || err.signal === "SIGTERM" || err.code === "ETIMEDOUT")) {
      const detail = `timed out after ${timeout}ms`;
      const error = new Error(`t3 ${args.join(" ")} ${detail}`);
      error.code = "T3_CLI_TIMEOUT";
      throw error;
    }
    throw err;
  }
}

function isPlainObject(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function isNpxCommandPath(commandPath) {
  return (
    commandPath === "npx" ||
    (typeof commandPath === "string" && commandPath.endsWith("/npx"))
  );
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

function validInstanceId(id) {
  return typeof id === "string" && id.trim() !== "" && id.trim() === id &&
    !Object.hasOwn(Object.prototype, id) && id !== "prototype";
}

function isGeminiTaskAcpInstance(instance, { removing = false, expectedCommandPath } = {}) {
  if (!isPlainObject(instance) || instance.driver !== "acpRegistry") return false;
  const config = instance.config;
  if (!isPlainObject(config) || config.source !== "local") return false;
  const { agentId, commandPath } = config;
  if (agentId !== undefined && agentId !== DEFAULT_AGENT_ID) return false;
  if (expectedCommandPath !== undefined && expectedCommandPath !== commandPath) return false;
  if (isNpxCommandPath(commandPath)) {
    // A label, option value or argument of a different package proves nothing.
    return isDocumentedNpxFallbackArgs(config.commandArgs ?? instance.commandArgs);
  }
  if (commandPath === DEFAULT_AGENT_ID ||
      (typeof commandPath === "string" && commandPath.endsWith("/" + DEFAULT_AGENT_ID))) return true;
  // Old --command-path installations may use a renamed executable. Require
  // positive command evidence before removing any instance.
  return agentId === DEFAULT_AGENT_ID && (!removing || expectedCommandPath !== undefined);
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

function resolveHomeFromEnv(env) {
  if (env && typeof env.HOME === "string" && env.HOME.trim()) return env.HOME.trim();
  return os.homedir();
}

function mergeCliEnv(env = process.env) {
  return {
    ...process.env,
    ...env,
    PATH: typeof env.PATH === "string" ? env.PATH : process.env.PATH || "",
  };
}

function resolveT3(baseDir, env = process.env) {
  const stateFile = path.join(baseDir, "runtime", "service-state.json");
  try {
    const state = JSON.parse(fs.readFileSync(stateFile, "utf8"));
    if (isPlainObject(state) && typeof state.activeVersion === "string" && state.activeVersion) {
      const bin = path.join(baseDir, "runtime", "versions", state.activeVersion, "t3");
      if (isExecutableFile(bin)) return { bin, version: state.activeVersion };
    }
  } catch {}
  const whichEnv = mergeCliEnv(env);
  try {
    const found = execFileSync("which", ["t3"], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
      env: whichEnv,
      timeout: WHICH_TIMEOUT_MS,
    }).trim();
    if (found && isExecutableFile(found)) {
      return { bin: found, version: T3_CLIENT_APP_VERSION_FALLBACK };
    }
  } catch {}
  const local = path.join(resolveHomeFromEnv(env), ".local", "bin", "t3");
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

function findSessionIdForLabel(t3Bin, label, env = process.env) {
  let out;
  try {
    out = execT3Cli(t3Bin, ["auth", "session", "list"], {
      stdio: ["ignore", "pipe", "ignore"],
      env: mergeCliEnv(env),
    });
  } catch {
    return null;
  }
  let sessionId = null;
  const matches = [];
  for (const line of out.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (SESSION_ID_RE.test(trimmed)) {
      sessionId = trimmed;
      continue;
    }
    if (sessionId && line.includes("client:") && line.includes(label)) {
      matches.push(sessionId);
      sessionId = null;
    }
  }
  if (matches.length === 1) return matches[0];
  return null;
}

function issueToken(t3Bin, label, env = process.env) {
  const cliEnv = mergeCliEnv(env);
  const revokeLabel =
    typeof label === "string" && label.trim()
      ? `${label}:${process.pid}:${crypto.randomBytes(4).toString("hex")}`
      : `${process.pid}:${crypto.randomBytes(4).toString("hex")}`;
  let out;
  try {
    out = execT3Cli(t3Bin, [
      "auth",
      "session",
      "issue",
      "--ttl",
      "5m",
      "--token-only",
      "--label",
      revokeLabel,
    ], { env: cliEnv });
  } catch (err) {
    if (err && err.code === "T3_CLI_TIMEOUT") throw err;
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
  const token = lines[lines.length - 1];
  let sessionId = lines.find((line) => SESSION_ID_RE.test(line)) || null;
  if (!sessionId) sessionId = findSessionIdForLabel(t3Bin, revokeLabel, env);
  const revokeKey = sessionId || revokeLabel;
  return { token, sessionId, revokeLabel, revokeKey };
}

function revokeSessions(t3Bin, revokeKey, options = {}) {
  const logPrefix = options.logPrefix || "Revoked temporary T3 auth session";
  const cliEnv = mergeCliEnv(options.env || process.env);
  if (!revokeKey) return;
  if (SESSION_ID_RE.test(revokeKey)) {
    try {
      execT3Cli(t3Bin, ["auth", "session", "revoke", revokeKey], { stdio: "ignore", env: cliEnv });
      console.log(`${logPrefix} ${revokeKey}`);
    } catch {}
    return;
  }
  let out;
  try {
    out = execT3Cli(t3Bin, ["auth", "session", "list"], {
      stdio: ["ignore", "pipe", "ignore"],
      env: cliEnv,
    });
  } catch {
    return;
  }
  let sessionId = null;
  for (const line of out.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (SESSION_ID_RE.test(trimmed)) {
      sessionId = trimmed;
      continue;
    }
    if (sessionId && line.includes("client:") && line.includes(revokeKey)) {
      try {
        execT3Cli(t3Bin, ["auth", "session", "revoke", sessionId], { stdio: "ignore", env: cliEnv });
        console.log(`${logPrefix} ${sessionId}`);
      } catch {}
      sessionId = null;
    }
  }
}

async function withRpcSocket({ port, token, t3Version }, run) {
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

  const sendRequest = (tag, payload) =>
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
      try {
        ws.send(
          JSON.stringify({
            _tag: "Request",
            id,
            tag,
            payload,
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

  try {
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

    return await run({ sendRequest });
  } finally {
    closed = true;
    rejectPending(new Error("WebSocket closed"));
    if (activeWebSocket === ws) activeWebSocket = null;
    try {
      ws.close();
    } catch {}
  }
}

async function applyRpcUpserts({
  port,
  token,
  t3Version,
  instanceId,
  instance,
  shouldRestart,
  onDisabled,
  onBeforeEnable,
  onEnabled,
  failureHint = "re-enable it in T3 settings or rerun setup",
}) {
  let disabled = false;
  try {
    await withRpcSocket({ port, token, t3Version }, async ({ sendRequest }) => {
      const send = (enabled) =>
        sendRequest("server.updateSettings", {
          patch: {},
          providerInstanceMutation: {
            operation: "upsert",
            instanceId,
            instance: { ...instance, enabled },
          },
        });

      const enable = async () => {
        if (typeof onBeforeEnable === "function") onBeforeEnable();
        let on = await send(true);
        if (on && on._tag !== "Success") {
          await sleep(500);
          if (typeof onBeforeEnable === "function") onBeforeEnable();
          on = await send(true);
        }
        if (!on || on._tag !== "Success") {
          throw new Error("failed to enable provider instance: " + JSON.stringify(on));
        }
        if (typeof onEnabled === "function") onEnabled();
      };

      if (shouldRestart) {
        const off = await send(false);
        if (!off || off._tag !== "Success") {
          throw new Error("failed to disable provider instance: " + JSON.stringify(off));
        }
        if (typeof onDisabled === "function") onDisabled();
        disabled = true;
        await sleep(RESTART_DELAY_MS);
        await enable();
        disabled = false;
      } else {
        await enable();
      }
      await sleep(300);
    });
  } catch (err) {
    if (disabled) {
      throw new Error(
        `${err.message} (provider "${instanceId}" may be left disabled; ${failureHint})`
      );
    }
    throw err;
  }
}

async function applyRpcRemove({ port, token, t3Version, instanceId }) {
  await withRpcSocket({ port, token, t3Version }, async ({ sendRequest }) => {
    const res = await sendRequest("server.updateSettings", {
      patch: {},
      providerInstanceMutation: {
        operation: "remove",
        instanceId,
      },
    });
    if (!res || res._tag !== "Success") {
      throw new Error("failed to remove provider instance: " + JSON.stringify(res));
    }
    await sleep(300);
  });
}

async function waitForSettings(settingsPath, instanceId, expectedCommandPath) {
  const deadline = Date.now() + SETTINGS_PERSIST_TIMEOUT_MS;
  let last = null;
  let found = false;
  const checkCommandPath = expectedCommandPath !== undefined;
  while (Date.now() < deadline) {
    try {
      const parsed = JSON.parse(fs.readFileSync(settingsPath, "utf8"));
      const inst =
        isPlainObject(parsed) &&
        isPlainObject(parsed.providerInstances) &&
        Object.prototype.hasOwnProperty.call(parsed.providerInstances, instanceId)
          ? parsed.providerInstances[instanceId]
          : undefined;
      if (inst !== undefined) {
        last = inst;
        found = true;
      }
      if (
        isPlainObject(inst) &&
        inst.enabled === true &&
        (!checkCommandPath ||
          (isPlainObject(inst.config) && inst.config.commandPath === expectedCommandPath))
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
    if (checkCommandPath) {
      throw new Error(
        `settings.json did not persist enabled: true with commandPath ${JSON.stringify(expectedCommandPath)} ` +
          `within ${SETTINGS_PERSIST_TIMEOUT_MS / 1000}s (saw enabled: ${JSON.stringify(enabled)}, ` +
          `commandPath: ${JSON.stringify(commandPath)})`
      );
    }
    throw new Error(
      `settings.json did not persist enabled: true within ${SETTINGS_PERSIST_TIMEOUT_MS / 1000}s ` +
        `(saw enabled: ${JSON.stringify(enabled)})`
    );
  }
  throw new Error(
    `settings.json did not show provider instance "${instanceId}" within ${SETTINGS_PERSIST_TIMEOUT_MS / 1000}s`
  );
}

function projectOverridesStillReferenceInstance(settings, instanceId) {
  if (!isPlainObject(settings.projectSettingsOverrides)) return false;
  for (const override of Object.values(settings.projectSettingsOverrides)) {
    if (
      isPlainObject(override) &&
      isPlainObject(override.providerInstances) &&
      Object.prototype.hasOwnProperty.call(override.providerInstances, instanceId)
    ) {
      return true;
    }
  }
  return false;
}

async function waitForSettingsRemoved(settingsPath, instanceId, options = {}) {
  const deadline = Date.now() + SETTINGS_PERSIST_TIMEOUT_MS;
  while (Date.now() < deadline) {
    let raw;
    try {
      raw = fs.readFileSync(settingsPath, "utf8");
    } catch (err) {
      if (err && err.code === "ENOENT") {
        return { removed: true, overrideCleanupUnverified: false };
      }
      await sleep(SETTINGS_PERSIST_POLL_MS);
      continue;
    }
    try {
      const parsed = JSON.parse(raw);
      if (isPlainObject(parsed)) {
        const hasInstance =
          isPlainObject(parsed.providerInstances) &&
          Object.prototype.hasOwnProperty.call(parsed.providerInstances, instanceId);
        if (!hasInstance) {
          let overrideCleanupUnverified = false;
          try {
            overrideCleanupUnverified = projectOverridesStillReferenceInstance(parsed, instanceId);
          } catch {
            overrideCleanupUnverified = true;
          }
          return { removed: true, overrideCleanupUnverified };
        }
      }
    } catch {}
    await sleep(SETTINGS_PERSIST_POLL_MS);
  }
  throw new Error(
    `settings.json still contains provider instance "${instanceId}" after ${SETTINGS_PERSIST_TIMEOUT_MS / 1000}s`
  );
}

function probeIdentityDecision(parsed, predicate) {
  if (!predicate) return { matches: true, verified: false };
  const expectedInstanceId = predicate.expectedInstanceId;
  const expectedCommandPath = predicate.expectedCommandPath;

  const instanceCandidates = [
    parsed.instanceId,
    parsed.providerInstanceId,
    parsed.payload && parsed.payload.instanceId,
  ].filter((value) => typeof value === "string" && value.trim());

  const commandCandidates = [
    parsed.commandPath,
    parsed.config && parsed.config.commandPath,
    parsed.payload && parsed.payload.commandPath,
  ].filter((value) => typeof value === "string" && value.trim());

  let verified = false;
  if (expectedInstanceId && instanceCandidates.length > 0) {
    if (!instanceCandidates.includes(expectedInstanceId)) {
      return { matches: false, verified: false };
    }
    verified = true;
  }
  if (expectedCommandPath && commandCandidates.length > 0) {
    if (!commandCandidates.includes(expectedCommandPath)) {
      return { matches: false, verified: false };
    }
    verified = true;
  }
  if (
    (expectedInstanceId || expectedCommandPath) &&
    instanceCandidates.length === 0 &&
    commandCandidates.length === 0
  ) {
    return { matches: true, verified: false };
  }
  return { matches: true, verified };
}

function scanTraceProbe(tracePath, traceOffset, predicate) {
  // T3's probeConfiguration span does not include the provider instance id, so
  // match the first Success recorded after the update.
  let size;
  try {
    size = fs.statSync(tracePath).size;
  } catch {
    return { probe: null, nextOffset: traceOffset, verified: false };
  }
  if (size < traceOffset) traceOffset = 0;
  if (size <= traceOffset) return { probe: null, nextOffset: traceOffset, verified: false };
  let fd;
  try {
    fd = fs.openSync(tracePath, "r");
    const buf = Buffer.alloc(size - traceOffset);
    const bytesRead = fs.readSync(fd, buf, 0, buf.length, traceOffset);
    const chunk = buf.subarray(0, bytesRead);
    const lastNewline = chunk.lastIndexOf(0x0a);
    if (lastNewline < 0) return { probe: null, nextOffset: traceOffset, verified: false };
    const nextOffset = traceOffset + lastNewline + 1;
    const complete = chunk.subarray(0, lastNewline).toString("utf8");
    for (const line of complete.split("\n")) {
      if (!line.includes("AcpRegistryProbe.probeConfiguration")) continue;
      try {
        const parsed = JSON.parse(line);
        if (parsed.exit && parsed.exit._tag === "Success") {
          const decision = probeIdentityDecision(parsed, predicate);
          if (decision.matches) {
            return { probe: parsed, nextOffset, verified: decision.verified };
          }
        }
      } catch {}
    }
    return { probe: null, nextOffset, verified: false };
  } catch {
    return { probe: null, nextOffset: traceOffset, verified: false };
  } finally {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {}
    }
  }
}

async function waitForProbeSuccess(tracePath, initialOffset, timeoutSeconds, predicate) {
  let traceOffset = initialOffset;
  const deadline = Date.now() + timeoutSeconds * 1000;
  while (Date.now() < deadline) {
    const scan = scanTraceProbe(tracePath, traceOffset, predicate);
    traceOffset = scan.nextOffset;
    if (scan.probe) {
      return {
        probe: scan.probe,
        verified: scan.verified === true,
        durationMs: scan.probe.durationMs,
      };
    }
    await sleep(PROBE_POLL_MS);
  }
  throw new Error(`ACP probe did not report Success within ${timeoutSeconds}s (see ${tracePath})`);
}

function describeBinaryIdentity(commandPath) {
  if (typeof commandPath !== "string" || !commandPath.trim()) {
    return { commandPath: null, versionLine: null, sha256Prefix: null };
  }
  let resolved = commandPath;
  try {
    if (fs.existsSync(commandPath)) resolved = fs.realpathSync(commandPath);
  } catch {}
  let versionLine = null;
  let sha256Prefix = null;
  try {
    if (fs.existsSync(resolved) && fs.statSync(resolved).isFile()) {
      const hash = crypto.createHash("sha256").update(fs.readFileSync(resolved)).digest("hex");
      sha256Prefix = hash.slice(0, 12);
      try {
        versionLine = execFileSync(resolved, ["--version"], {
          encoding: "utf8",
          stdio: ["ignore", "pipe", "ignore"],
          timeout: 5000,
        })
          .trim()
          .split(/\r?\n/)[0];
      } catch {}
    }
  } catch {}
  return { commandPath: resolved, versionLine, sha256Prefix };
}

module.exports = {
  DEFAULT_PORT,
  DEFAULT_TIMEOUT_SECONDS,
  DEFAULT_INSTANCE_ID,
  DEFAULT_AGENT_ID,
  T3_CLIENT_APP_VERSION_FALLBACK,
  RESTART_DELAY_MS,
  RPC_REQUEST_TIMEOUT_MS,
  RPC_CONNECT_TIMEOUT_MS,
  SETTINGS_PERSIST_TIMEOUT_MS,
  SETTINGS_PERSIST_POLL_MS,
  PROBE_POLL_MS,
  T3_CLI_TIMEOUT_MS,
  sleep,
  isPlainObject,
  isNpxCommandPath,
  validInstanceId,
  isGeminiTaskAcpInstance,
  isDocumentedNpxFallbackArgs,
  isExecutableFile,
  resolveT3,
  checkPortOpen,
  closeActiveWebSocket,
  buildWsUrl,
  issueToken,
  revokeSessions,
  applyRpcUpserts,
  applyRpcRemove,
  waitForSettings,
  waitForSettingsRemoved,
  scanTraceProbe,
  waitForProbeSuccess,
  probeIdentityDecision,
  describeBinaryIdentity,
};
