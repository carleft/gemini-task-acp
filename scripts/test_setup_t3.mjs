// Zero-dependency tests for `gemini-task-acp setup`.
//
// Run with: node --test scripts/test_setup_t3.mjs

import { test } from "node:test";
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { spawn, spawnSync } from "node:child_process";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "..");
const SETUP_SCRIPT = path.join(REPO_ROOT, "packaging", "npm", "bin", "setup-t3.js");
const RESTART_SCRIPT = path.join(REPO_ROOT, "scripts", "restart-gemini-task-acp.mjs");
const WRAPPER_SCRIPT = path.join(REPO_ROOT, "packaging", "npm", "bin", "gemini-task-acp.js");
const require = createRequire(import.meta.url);
const accessibilityModule = require(
  path.join(REPO_ROOT, "packaging", "npm", "bin", "setup-accessibility.js"),
);
const COMMAND_PATH = "/opt/homebrew/bin/gemini-task-acp";
const STUB_CMD_DIR = fs.mkdtempSync(path.join(os.tmpdir(), "setup-t3-cmd-"));
const STUB_COMMAND_PATH = path.join(STUB_CMD_DIR, "gemini-task-acp");
fs.writeFileSync(STUB_COMMAND_PATH, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
process.once("exit", () => fs.rmSync(STUB_CMD_DIR, { recursive: true, force: true }));

function withStubCmd(env) {
  const basePath = env.PATH || "/usr/bin:/bin";
  return { ...env, PATH: `${STUB_CMD_DIR}:${basePath}` };
}

function setupEnvAndArgs(args, env) {
  const nextArgs = [];
  let nextEnv = { ...env };
  let hadCommandPath = false;
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === "--base-dir") {
      nextEnv.T3CODE_HOME = args[++i];
    } else if (a === "--port") {
      nextEnv.T3_PORT = args[++i];
    } else if (a === "--command-path") {
      hadCommandPath = true;
      i++;
    } else if (a === "--mode" || a === "--timeout") {
      i++;
    } else {
      nextArgs.push(a);
    }
  }
  if (hadCommandPath) nextEnv = withStubCmd(nextEnv);
  return { args: nextArgs, env: nextEnv };
}
const HAS_WEBSOCKET = typeof WebSocket === "function";
const RPC_SKIP = HAS_WEBSOCKET ? false : "requires Node.js 22+ global WebSocket";
const SESSION_ID = "11111111-1111-4111-8111-111111111111";
const TEMP_TOKEN = "{{SECRET_hb7ny75b}}";

function makeTmp(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "setup-t3-test-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function minimalEnv(home, extraPath, extraEnv = {}) {
  const env = {
    PATH: extraPath ? `${extraPath}:/usr/bin:/bin` : "/usr/bin:/bin",
    HOME: home,
    // Keep non-U2 tests hermetic so they never spawn a host-installed binary.
    GEMINI_TASK_ACP_BIN: "/nonexistent/gemini-task-acp",
  };
  const merged = { ...env, ...extraEnv };
  if (merged.GEMINI_TASK_ACP_BIN === undefined) {
    delete merged.GEMINI_TASK_ACP_BIN;
  }
  return merged;
}

function runNode(script, args, env, timeout = 30000) {
  if (script === SETUP_SCRIPT && !env.__TEST_RAW_ARGS && args.some((a) => a === "--base-dir" || a === "--port" || a === "--mode" || a === "--timeout" || a === "--command-path")) {
    ({ args, env } = setupEnvAndArgs(args, env));
  }
  return spawnSync(process.execPath, [script, ...args], {
    encoding: "utf8",
    env,
    timeout,
  });
}

function runNodeAsync(script, args, env, timeout = 30000) {
  if (script === SETUP_SCRIPT && !env.__TEST_RAW_ARGS && args.some((a) => a === "--base-dir" || a === "--port" || a === "--mode" || a === "--timeout" || a === "--command-path")) {
    ({ args, env } = setupEnvAndArgs(args, env));
  }
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [script, ...args], {
      env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    let settled = false;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      child.kill("SIGKILL");
      reject(new Error(`child timed out after ${timeout}ms: ${args.join(" ")}`));
    }, timeout);
    child.stdout.setEncoding("utf8");
    child.stderr.setEncoding("utf8");
    child.stdout.on("data", (chunk) => {
      stdout += chunk;
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk;
    });
    child.on("error", (err) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      reject(err);
    });
    child.on("close", (status, signal) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve({ status, signal, stdout, stderr });
    });
  });
}

function runNodeTty(script, args, env, timeout = 30000) {
  if (script === SETUP_SCRIPT && !env.__TEST_RAW_ARGS && args.some((a) => a === "--base-dir" || a === "--port" || a === "--mode" || a === "--timeout" || a === "--command-path")) {
    ({ args, env } = setupEnvAndArgs(args, env));
  }
  const res = spawnSync("/usr/bin/script", ["-q", "/dev/null", process.execPath, script, ...args], {
    encoding: "utf8",
    env,
    timeout,
    stdio: ["ignore", "pipe", "pipe"],
  });
  return {
    ...res,
    stdout: cleanTtyOutput(res.stdout),
    stderr: cleanTtyOutput(res.stderr),
  };
}

function runNodeTtyAsync(script, args, env, timeout = 30000) {
  if (script === SETUP_SCRIPT && !env.__TEST_RAW_ARGS && args.some((a) => a === "--base-dir" || a === "--port" || a === "--mode" || a === "--timeout" || a === "--command-path")) {
    ({ args, env } = setupEnvAndArgs(args, env));
  }
  return new Promise((resolve, reject) => {
    const child = spawn(
      "/usr/bin/script",
      ["-q", "/dev/null", process.execPath, script, ...args],
      { env, stdio: ["ignore", "pipe", "pipe"] },
    );
    let stdout = "";
    let stderr = "";
    let settled = false;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      child.kill("SIGKILL");
      reject(new Error(`tty child timed out after ${timeout}ms: ${args.join(" ")}`));
    }, timeout);
    child.stdout.setEncoding("utf8");
    child.stderr.setEncoding("utf8");
    child.stdout.on("data", (chunk) => {
      stdout += chunk;
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk;
    });
    child.on("error", (err) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      reject(err);
    });
    child.on("close", (status, signal) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve({
        status,
        signal,
        stdout: cleanTtyOutput(stdout),
        stderr: cleanTtyOutput(stderr),
      });
    });
  });
}

function cleanTtyOutput(text) {
  return String(text || "").replace(/^\^D[\u0008]*/, "").replace(/\r\n/g, "\n");
}

function makeFakeLauncher(baseDir) {
  const launcherPath = path.join(baseDir, "runtime", "launcher", "t3");
  fs.mkdirSync(path.dirname(launcherPath), { recursive: true });
  fs.writeFileSync(launcherPath, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
  fs.chmodSync(launcherPath, 0o755);
  return launcherPath;
}

function accessibilityPaths(stateDir) {
  return {
    stateDir,
    requestPath: path.join(stateDir, "accessibility-prompt-request.json"),
    resultPath: path.join(stateDir, "accessibility-prompt-result.json"),
  };
}

function listClaimFiles(stateDir) {
  let entries;
  try {
    entries = fs.readdirSync(stateDir);
  } catch {
    return [];
  }
  return entries.filter((name) => name.startsWith(accessibilityModule.CLAIM_FILE_PREFIX));
}

function writeAckResult(stateDir, nonce, { stage, trusted, promptRequested, updatedAt }) {
  const { resultPath } = accessibilityPaths(stateDir);
  fs.mkdirSync(stateDir, { recursive: true, mode: 0o700 });
  fs.writeFileSync(
    resultPath,
    JSON.stringify({
      schemaVersion: 1,
      nonce,
      stage,
      trusted,
      promptRequested,
      updatedAt: updatedAt === undefined ? Math.floor(Date.now() / 1000) : updatedAt,
    }) + "\n",
    "utf8",
  );
  fs.chmodSync(resultPath, 0o600);
}

function settingsPathFor(baseDir) {
  return path.join(baseDir, "userdata", "settings.json");
}

function writeJson(filePath, value) {
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  fs.writeFileSync(filePath, JSON.stringify(value, null, 2) + "\n", "utf8");
}

function readJson(filePath) {
  return JSON.parse(fs.readFileSync(filePath, "utf8"));
}

function getClosedPort() {
  return new Promise((resolve, reject) => {
    const server = net.createServer();
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const { port } = server.address();
      server.close(() => resolve(port));
    });
  });
}

async function startTcpListener(t) {
  const sockets = new Set();
  const server = net.createServer((socket) => {
    sockets.add(socket);
    socket.on("close", () => sockets.delete(socket));
    socket.on("error", () => {});
  });
  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  t.after(
    () =>
      new Promise((resolve) => {
        for (const socket of sockets) socket.destroy();
        server.close(() => resolve());
      }),
  );
  return { port: server.address().port };
}

// ---------------------------------------------------------------------------
// Helpers: mock T3 WebSocket server + stub t3 CLI
// ---------------------------------------------------------------------------

function encodeTextFrame(text) {
  const data = Buffer.from(text, "utf8");
  const len = data.length;
  let header;
  if (len < 126) {
    header = Buffer.from([0x81, len]);
  } else if (len < 65536) {
    header = Buffer.alloc(4);
    header[0] = 0x81;
    header[1] = 126;
    header.writeUInt16BE(len, 2);
  } else {
    header = Buffer.alloc(10);
    header[0] = 0x81;
    header[1] = 127;
    header.writeBigUInt64BE(BigInt(len), 2);
  }
  return Buffer.concat([header, data]);
}

function encodeCloseFrame() {
  return Buffer.from([0x88, 0x00]);
}

function encodePongFrame(payload) {
  return Buffer.concat([Buffer.from([0x8a, payload.length]), payload]);
}

function createFrameParser(onFrame) {
  let buffer = Buffer.alloc(0);
  return (chunk) => {
    buffer = Buffer.concat([buffer, chunk]);
    for (;;) {
      if (buffer.length < 2) return;
      const opcode = buffer[0] & 0x0f;
      const masked = (buffer[1] & 0x80) !== 0;
      let len = buffer[1] & 0x7f;
      let offset = 2;
      if (len === 126) {
        if (buffer.length < 4) return;
        len = buffer.readUInt16BE(2);
        offset = 4;
      } else if (len === 127) {
        if (buffer.length < 10) return;
        len = Number(buffer.readBigUInt64BE(2));
        offset = 10;
      }
      let maskKey = null;
      if (masked) {
        if (buffer.length < offset + 4) return;
        maskKey = buffer.subarray(offset, offset + 4);
        offset += 4;
      }
      if (buffer.length < offset + len) return;
      const payload = Buffer.from(buffer.subarray(offset, offset + len));
      if (masked) {
        for (let i = 0; i < payload.length; i++) {
          payload[i] ^= maskKey[i % 4];
        }
      }
      buffer = buffer.subarray(offset + len);
      onFrame(opcode, payload);
    }
  };
}

function createMockT3Server({
  baseDir,
  initialSettings = {},
  probeDelayMs = 0,
  delayResponseMs = 0,
  staleProbeOnDisable = false,
  suppressEnableProbe = false,
  onUpdateSettings = null,
  onProbeWrite = null,
}) {
  const settingsPath = settingsPathFor(baseDir);
  const tracePath = path.join(baseDir, "userdata", "logs", "server.trace.ndjson");
  const state = {
    settings: JSON.parse(JSON.stringify(initialSettings)),
    requests: [],
    upgrades: [],
    pongs: 0,
    connections: 0,
  };
  const sockets = new Set();
  const timers = new Set();

  const schedule = (fn, ms) => {
    const timer = setTimeout(() => {
      timers.delete(timer);
      fn();
    }, ms);
    timers.add(timer);
  };

  const appendProbe = () => {
    const write = () => {
      if (typeof onProbeWrite === "function") {
        try {
          onProbeWrite();
        } catch {}
      }
      fs.mkdirSync(path.dirname(tracePath), { recursive: true });
      fs.appendFileSync(
        tracePath,
        JSON.stringify({
          name: "AcpRegistryProbe.probeConfiguration",
          exit: { _tag: "Success" },
          durationMs: 12,
        }) + "\n",
        "utf8",
      );
    };
    if (probeDelayMs > 0) schedule(write, probeDelayMs);
    else write();
  };

  const server = http.createServer((req, res) => {
    res.writeHead(404);
    res.end();
  });

  server.on("upgrade", (req, socket) => {
    sockets.add(socket);
    socket.on("close", () => sockets.delete(socket));
    socket.on("error", () => {});
    state.connections++;
    state.upgrades.push({ url: req.url, headers: req.headers });
    const key = req.headers["sec-websocket-key"];
    const accept = crypto
      .createHash("sha1")
      .update(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
      .digest("base64");
    socket.write(
      "HTTP/1.1 101 Switching Protocols\r\n" +
        "Upgrade: websocket\r\n" +
        "Connection: Upgrade\r\n" +
        `Sec-WebSocket-Accept: ${accept}\r\n\r\n`,
    );
    const sendJson = (obj) => {
      if (!socket.destroyed) socket.write(encodeTextFrame(JSON.stringify(obj)));
    };
    const onFrame = (opcode, payload) => {
      if (opcode === 0x8) {
        if (!socket.destroyed) {
          socket.write(encodeCloseFrame());
          socket.end();
        }
        return;
      }
      if (opcode === 0x9) {
        if (!socket.destroyed) socket.write(encodePongFrame(payload));
        return;
      }
      if (opcode !== 0x1) return;
      let msg;
      try {
        msg = JSON.parse(payload.toString("utf8"));
      } catch {
        return;
      }
      if (msg._tag === "Pong") {
        state.pongs++;
        return;
      }
      if (msg._tag === "Request" && msg.tag === "server.updateSettings") {
        state.requests.push(msg);
        const mutation = msg.payload?.providerInstanceMutation || {};
        state.settings.providerInstances = state.settings.providerInstances || {};
        const previousInstance = state.settings.providerInstances[mutation.instanceId];
        const wasAlreadyEnabled =
          previousInstance && typeof previousInstance === "object" && previousInstance.enabled === true;
        state.settings.providerInstances[mutation.instanceId] = mutation.instance;
        fs.mkdirSync(path.dirname(settingsPath), { recursive: true });
        fs.writeFileSync(settingsPath, JSON.stringify(state.settings, null, 2) + "\n", "utf8");
        if (typeof onUpdateSettings === "function") {
          try {
            onUpdateSettings(msg, state);
          } catch {}
        }
        const respond = () => {
          sendJson({ _tag: "Exit", requestId: msg.id, exit: { _tag: "Success" } });
          if (
            staleProbeOnDisable &&
            mutation.instance &&
            mutation.instance.enabled === false
          ) {
            fs.mkdirSync(path.dirname(tracePath), { recursive: true });
            fs.appendFileSync(
              tracePath,
              JSON.stringify({
                name: "AcpRegistryProbe.probeConfiguration",
                exit: { _tag: "Success" },
                durationMs: 999,
              }) + "\n",
              "utf8",
            );
          }
          if (
            !suppressEnableProbe &&
            mutation.instance &&
            mutation.instance.enabled === true &&
            !wasAlreadyEnabled
          ) {
            appendProbe();
          }
        };
        if (delayResponseMs > 0) schedule(respond, delayResponseMs);
        else respond();
        return;
      }
      sendJson({ _tag: "Failure", error: "unsupported request" });
    };
    socket.on("data", createFrameParser(onFrame));
  });

  return {
    state,
    settingsPath,
    tracePath,
    async start() {
      await new Promise((resolve, reject) => {
        server.once("error", reject);
        server.listen(0, "127.0.0.1", resolve);
      });
      return server.address().port;
    },
    async close() {
      for (const timer of timers) clearTimeout(timer);
      timers.clear();
      for (const socket of sockets) socket.destroy();
      await new Promise((resolve) => server.close(() => resolve()));
    },
  };
}

function writeStubT3(stubDir) {
  const logPath = path.join(stubDir, "t3-stub.log");
  const statePath = path.join(stubDir, "t3-stub-state.json");
  const scriptPath = path.join(stubDir, "t3-stub.cjs");
  const script = `"use strict";
const fs = require("fs");
const logPath = ${JSON.stringify(logPath)};
const statePath = ${JSON.stringify(statePath)};
const sessionId = ${JSON.stringify(SESSION_ID)};
const token = ${JSON.stringify(TEMP_TOKEN)};
const args = process.argv.slice(2);
function log(entry) {
  fs.appendFileSync(logPath, JSON.stringify(entry) + "\\n");
}
function readState() {
  try {
    return JSON.parse(fs.readFileSync(statePath, "utf8"));
  } catch {
    return null;
  }
}
if (args[0] === "auth" && args[1] === "session" && args[2] === "issue") {
  const labelIndex = args.indexOf("--label");
  const state = {
    id: sessionId,
    token,
    label: labelIndex >= 0 ? args[labelIndex + 1] : "",
  };
  fs.writeFileSync(statePath, JSON.stringify(state));
  log({ event: "issue", args });
  process.stdout.write(state.token + "\\n");
  process.exit(0);
}
if (args[0] === "auth" && args[1] === "session" && args[2] === "list") {
  const state = readState();
  log({ event: "list", args });
  if (state) {
    process.stdout.write(state.id + "\\n");
    process.stdout.write("  createdAt: 2026-12-24T00:00:00.000Z\\n");
    process.stdout.write("  client: " + state.label + "\\n");
  }
  process.exit(0);
}
if (args[0] === "auth" && args[1] === "session" && args[2] === "revoke") {
  log({ event: "revoke", id: args[3] });
  try {
    fs.unlinkSync(statePath);
  } catch {}
  process.exit(0);
}
log({ event: "other", args });
process.exit(1);
`;
  fs.writeFileSync(scriptPath, script, "utf8");
  const wrapperPath = path.join(stubDir, "t3");
  const wrapper = `#!/bin/sh\nexec "${process.execPath}" "${scriptPath}" "$@"\n`;
  fs.writeFileSync(wrapperPath, wrapper, { mode: 0o755 });
  fs.chmodSync(wrapperPath, 0o755);
  return { binPath: wrapperPath, logPath, statePath, token: TEMP_TOKEN, sessionId: SESSION_ID };
}

function readStubLog(logPath) {
  if (!fs.existsSync(logPath)) return [];
  return fs
    .readFileSync(logPath, "utf8")
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line));
}

async function setupRpcEnv(
  t,
  {
    initialSettings = {},
    probeDelayMs = 0,
    delayResponseMs = 0,
    staleProbeOnDisable = false,
    suppressEnableProbe = false,
    onUpdateSettings = null,
    onProbeWrite = null,
    withLauncher = false,
  } = {},
) {
  const home = makeTmp(t);
  const stubDir = path.join(home, "stub-bin");
  fs.mkdirSync(stubDir, { recursive: true });
  const stub = writeStubT3(stubDir);
  const baseDir = path.join(home, ".t3");
  let launcherPath = null;
  if (withLauncher) {
    launcherPath = makeFakeLauncher(baseDir);
  }
  if (Object.keys(initialSettings).length > 0) {
    writeJson(settingsPathFor(baseDir), initialSettings);
  }
  const mock = createMockT3Server({
    baseDir,
    initialSettings,
    probeDelayMs,
    delayResponseMs,
    staleProbeOnDisable,
    suppressEnableProbe,
    onUpdateSettings,
    onProbeWrite,
  });
  const port = await mock.start();
  t.after(() => mock.close());
  return {
    home,
    baseDir,
    launcherPath,
    port,
    mock,
    stub,
    env: minimalEnv(home, stubDir),
    settingsPath: settingsPathFor(baseDir),
    stateDir: path.join(home, ".config", "gemini-task-acp"),
  };
}

const EXISTING_GEMINI = {
  driver: "acpRegistry",
  displayName: "My Gemini",
  enabled: true,
  config: { agentId: "gemini-task-acp", source: "local", commandPath: "/old/gemini-task-acp" },
  environment: [{ name: "KEEP_ME", value: "1", sensitive: true }],
  commandArgs: ["--verbose"],
  extraKey: "kept",
};

// ---------------------------------------------------------------------------
// CLI: help, validation, dry-run
// ---------------------------------------------------------------------------

test("--help prints minimal usage and exits 0", (t) => {
  const home = makeTmp(t);
  const env = minimalEnv(home);
  for (const flag of ["--help", "-h"]) {
    const res = runNode(SETUP_SCRIPT, [flag], env);
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /Usage:/);
    assert.match(res.stdout, /gemini-task-acp setup \[--dry-run\]/);
    assert.match(res.stdout, /--dry-run/);
    assert.match(res.stdout, /T3CODE_HOME/);
    assert.match(res.stdout, /T3_PORT/);
    assert.match(res.stdout, /Accessibility:/);
    assert.match(res.stdout, /Keychain:/);
    assert.doesNotMatch(
      res.stdout,
      /setup t3|--base-dir|--port|--timeout|--instance-id|--display-name|--command-path|--mode|--no-restart|--no-keychain|--no-check|--reset-accessibility/,
    );
  }
});

test("unknown, invalid, and removed arguments exit with code 2", (t) => {
  const home = makeTmp(t);
  const env = { ...minimalEnv(home), __TEST_RAW_ARGS: "1" };
  const cases = [
    ["--bogus"],
    ["--base-dir", home],
    ["--port", "3773"],
    ["--timeout", "25"],
    ["--instance-id", "gemini"],
    ["--display-name", "Gemini"],
    ["--command-path", COMMAND_PATH],
    ["--mode", "file"],
    ["--mode", "rpc"],
    ["--no-restart"],
    ["--no-keychain"],
    ["--no-check"],
    ["--dry-run=1"],
    ["--reset-accessibility"],
    ["--reset-accessibility", "t3"],
    ["--reset-accessibility-all"],
    ["positional"],
  ];
  for (const args of cases) {
    const res = runNode(SETUP_SCRIPT, args, env);
    assert.equal(res.status, 2, `args=${JSON.stringify(args)} stderr=${res.stderr}`);
    assert.match(res.stderr, /Usage:/, `args=${JSON.stringify(args)}`);
  }
  for (const badPort of ["0", "65536", "abc"]) {
    const res = runNode(SETUP_SCRIPT, ["--dry-run"], minimalEnv(home, null, { T3_PORT: badPort }));
    assert.equal(res.status, 2, `T3_PORT=${badPort} stderr=${res.stderr}`);
    assert.match(res.stderr, /T3_PORT/);
  }
});

test("--dry-run writes nothing and masks sensitive environment values", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const settingsPath = settingsPathFor(baseDir);
  const original = {
    theme: "dark",
    providerInstances: {
      gemini: {
        driver: "acpRegistry",
        displayName: "My Gemini",
        enabled: false,
        config: { agentId: "gemini-task-acp", source: "local", commandPath: "/old/gemini-task-acp" },
        environment: [
          { name: "SECRET_TOKEN", value: "super-secret-value", sensitive: true },
          { name: "PLAIN", value: "plain-value" },
        ],
        commandArgs: ["--foo"],
      },
      other: {
        driver: "acpRegistry",
        displayName: "Other",
        enabled: true,
        config: { agentId: "other", source: "local", commandPath: "/bin/other" },
        environment: [],
      },
    },
  };
  writeJson(settingsPath, original);
  const before = fs.readFileSync(settingsPath, "utf8");
  const port = await getClosedPort();
  const env = minimalEnv(home);

  const res = runNode(
    SETUP_SCRIPT,
    ["--dry-run", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
    env,
  );
  assert.equal(res.status, 0, res.stderr);
  assert.ok(!res.stdout.includes("super-secret-value"));
  assert.ok(!res.stderr.includes("super-secret-value"));
  const out = JSON.parse(res.stdout);
  assert.equal(out.dryRun, true);
  assert.equal(out.mode, "file");
  assert.equal(out.restart, false);
  assert.equal(out.instanceId, "gemini");
  assert.equal(out.settingsPath, settingsPath);
  assert.equal(out.instance.displayName, "My Gemini");
  assert.equal(out.instance.enabled, true);
  assert.deepEqual(out.instance.commandArgs, ["--foo"]);
  assert.deepEqual(out.instance.environment, [
    { name: "SECRET_TOKEN", value: "<redacted>", sensitive: true },
    { name: "PLAIN", value: "plain-value" },
  ]);
  assert.equal(out.instance.config.commandPath, STUB_COMMAND_PATH);
  assert.equal(fs.readFileSync(settingsPath, "utf8"), before);
  assert.deepEqual(fs.readdirSync(path.dirname(settingsPath)), ["settings.json"]);

  // Fresh base dir: dry-run must not create anything.
  const freshBase = path.join(home, "fresh-t3");
  const freshRes = runNode(
    SETUP_SCRIPT,
    ["--dry-run", "--base-dir", freshBase, "--port", String(port), "--command-path", COMMAND_PATH],
    env,
  );
  assert.equal(freshRes.status, 0, freshRes.stderr);
  assert.equal(fs.existsSync(freshBase), false);
  const freshOut = JSON.parse(freshRes.stdout);
  assert.equal(freshOut.mode, "file");
  assert.equal(freshOut.restart, false);
  assert.deepEqual(freshOut.instance, {
    driver: "acpRegistry",
    displayName: "Gemini",
    enabled: true,
    config: { agentId: "gemini-task-acp", source: "local", commandPath: STUB_COMMAND_PATH },
    environment: [],
  });
});

// ---------------------------------------------------------------------------
// File mode
// ---------------------------------------------------------------------------

test("file mode creates a fresh settings.json with the exact default schema", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const settingsPath = settingsPathFor(baseDir);
  const port = await getClosedPort();
  const res = runNode(
    SETUP_SCRIPT,
    ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
    minimalEnv(home),
  );
  assert.equal(res.status, 0, res.stderr);
  assert.deepEqual(readJson(settingsPath), {
    providerInstances: {
      gemini: {
        driver: "acpRegistry",
        displayName: "Gemini",
        enabled: true,
        config: { agentId: "gemini-task-acp", source: "local", commandPath: STUB_COMMAND_PATH },
        environment: [],
      },
    },
  });
  assert.deepEqual(fs.readdirSync(path.dirname(settingsPath)), ["settings.json"]);
  const combined = res.stdout + res.stderr;
  assert.match(combined, /Accessibility/);
  assert.match(combined, /T3 Code/);
  assert.match(combined, /Keychain/);
  assert.match(combined, /Gemini Keys/);
  assert.match(combined, /Gemini Safe Storage/);
  assert.match(combined, /Always Allow/);
  assert.match(res.stdout, /Start or restart T3 Code/);
});

test("file mode update is idempotent, backs up, and preserves existing fields", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const settingsPath = settingsPathFor(baseDir);
  const original = {
    theme: "dark",
    window: { width: 1200 },
    providerInstances: {
      gemini: {
        driver: "acpRegistry",
        displayName: "My Gemini",
        enabled: false,
        config: {
          agentId: "gemini-task-acp",
          source: "local",
          commandPath: "/old/gemini-task-acp",
          extra: "kept",
        },
        environment: [{ name: "FOO", value: "bar", sensitive: true }],
        commandArgs: ["--verbose"],
      },
      other: {
        driver: "acpRegistry",
        displayName: "Other",
        enabled: true,
        config: { agentId: "other", source: "local", commandPath: "/bin/other" },
        environment: [],
      },
    },
  };
  writeJson(settingsPath, original);
  const before = fs.readFileSync(settingsPath, "utf8");
  const port = await getClosedPort();
  const env = minimalEnv(home);
  const baseArgs = [
    "--mode",
    "file",
    "--base-dir",
    baseDir,
    "--port",
    String(port),
    "--command-path",
    "/new/bin/gemini-task-acp",
  ];

  const res = runNode(SETUP_SCRIPT, baseArgs, env);
  assert.equal(res.status, 0, res.stderr);

  const dirEntries = fs.readdirSync(path.dirname(settingsPath));
  const backups = dirEntries.filter((name) => name.startsWith("settings.json.bak-"));
  assert.equal(backups.length, 1, `entries: ${JSON.stringify(dirEntries)}`);
  assert.equal(fs.readFileSync(path.join(path.dirname(settingsPath), backups[0]), "utf8"), before);
  assert.equal(dirEntries.filter((name) => name.includes(".tmp.")).length, 0);

  const updated = readJson(settingsPath);
  assert.equal(updated.theme, "dark");
  assert.deepEqual(updated.window, { width: 1200 });
  assert.deepEqual(updated.providerInstances.other, original.providerInstances.other);
  const inst = updated.providerInstances.gemini;
  assert.equal(inst.displayName, "My Gemini");
  assert.equal(inst.enabled, true);
  assert.deepEqual(inst.environment, [{ name: "FOO", value: "bar", sensitive: true }]);
  assert.deepEqual(inst.commandArgs, ["--verbose"]);
  assert.deepEqual(inst.config, {
    agentId: "gemini-task-acp",
    source: "local",
    commandPath: STUB_COMMAND_PATH,
    extra: "kept",
  });

  // Second run with identical inputs is idempotent.
  const res2 = runNode(SETUP_SCRIPT, baseArgs, env);
  assert.equal(res2.status, 0, res2.stderr);
  assert.deepEqual(readJson(settingsPath), updated);
  const backupsAfter = fs
    .readdirSync(path.dirname(settingsPath))
    .filter((name) => name.startsWith("settings.json.bak-"));
  assert.equal(backupsAfter.length, 2);

});

test("file mode creates 0600 backup when settings.json is 0644 with another provider secret", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const settingsPath = settingsPathFor(baseDir);
  const secret = "other-provider-api-key";
  const original = {
    providerInstances: {
      other: {
        driver: "acpRegistry",
        displayName: "Other",
        enabled: true,
        config: { agentId: "other", source: "local", commandPath: "/bin/other" },
        environment: [{ name: "API_KEY", value: secret, sensitive: true }],
      },
    },
  };
  writeJson(settingsPath, original);
  fs.chmodSync(settingsPath, 0o644);
  const before = fs.readFileSync(settingsPath, "utf8");
  const port = await getClosedPort();
  const env = minimalEnv(home);
  const res = runNode(
    SETUP_SCRIPT,
    [
      "--mode",
      "file",
      "--base-dir",
      baseDir,
      "--port",
      String(port),
      "--command-path",
      STUB_COMMAND_PATH,
    ],
    env,
  );
  assert.equal(res.status, 0, res.stderr);
  const dir = path.dirname(settingsPath);
  const backup = fs.readdirSync(dir).find((name) => name.startsWith("settings.json.bak-"));
  assert.ok(backup);
  assert.equal(fs.statSync(path.join(dir, backup)).mode & 0o777, 0o600);
  assert.equal(fs.readFileSync(path.join(dir, backup), "utf8"), before);
  assert.match(fs.readFileSync(path.join(dir, backup), "utf8"), new RegExp(secret));
});

test("file mode refuses symlinked settings.json", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const real = path.join(home, "real-settings.json");
  writeJson(real, { providerInstances: {} });
  const settingsPath = settingsPathFor(baseDir);
  fs.mkdirSync(path.dirname(settingsPath), { recursive: true });
  fs.symlinkSync(real, settingsPath);
  const port = await getClosedPort();
  const res = runNode(
    SETUP_SCRIPT,
    [
      "--mode",
      "file",
      "--base-dir",
      baseDir,
      "--port",
      String(port),
      "--command-path",
      STUB_COMMAND_PATH,
    ],
    minimalEnv(home),
  );
  assert.notEqual(res.status, 0);
  assert.match(`${res.stderr}${res.stdout}`, /refusing non-regular settings file/i);
});

test("refuses to overwrite an incompatible or unrelated local acpRegistry instance", async (t) => {
  const home = makeTmp(t);
  const port = await getClosedPort();
  const cases = [
    {
      name: "wrong-driver",
      instance: {
        driver: "other",
        displayName: "X",
        enabled: true,
        config: { agentId: "gemini-task-acp", source: "local", commandPath: "/x" },
        environment: [],
      },
    },
    {
      name: "non-local-source",
      instance: {
        driver: "acpRegistry",
        displayName: "X",
        enabled: true,
        config: { agentId: "gemini-task-acp", source: "npm", commandPath: "/x" },
        environment: [],
      },
    },
    {
      name: "unrelated-local",
      instance: {
        driver: "acpRegistry",
        displayName: "Other",
        enabled: true,
        config: {
          agentId: "other-agent",
          source: "local",
          commandPath: "/usr/local/bin/other-agent",
        },
        environment: [],
      },
    },
  ];
  for (const c of cases) {
    const baseDir = path.join(home, c.name);
    const settingsPath = settingsPathFor(baseDir);
    writeJson(settingsPath, { providerInstances: { gemini: c.instance } });
    const before = fs.readFileSync(settingsPath, "utf8");
    const res = runNode(
      SETUP_SCRIPT,
      ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
      minimalEnv(home),
    );
    assert.equal(res.status, 1, `${c.name}: ${res.stderr}`);
    assert.match(res.stderr, /gemini/);
    if (c.name === "unrelated-local") {
      assert.match(res.stderr, /unrelated/i);
      assert.match(res.stderr, /other-agent/);
    }
    assert.equal(fs.readFileSync(settingsPath, "utf8"), before);
    assert.deepEqual(fs.readdirSync(path.dirname(settingsPath)), ["settings.json"]);
  }
});

test("migrating from the npx fallback removes stale commandArgs and preserves custom args", async (t) => {
  const home = makeTmp(t);
  const port = await getClosedPort();
  const env = minimalEnv(home);

  const npxBaseDir = path.join(home, "npx-fallback");
  const npxSettingsPath = settingsPathFor(npxBaseDir);
  writeJson(npxSettingsPath, {
    providerInstances: {
      gemini: {
        driver: "acpRegistry",
        displayName: "Gemini",
        enabled: true,
        config: {
          agentId: "gemini-task-acp",
          source: "local",
          commandPath: "npx",
          commandArgs: ["-y", "gemini-task-acp"],
        },
        environment: [],
      },
    },
  });
  const npxRes = runNode(
    SETUP_SCRIPT,
    [
      "--mode",
      "file",
      "--base-dir",
      npxBaseDir,
      "--port",
      String(port),
      "--command-path",
      "/opt/homebrew/bin/gemini-task-acp",
    ],
    env,
  );
  assert.equal(npxRes.status, 0, npxRes.stderr);
  assert.match(npxRes.stderr, /removed stale (packaged|npx) commandArgs/);
  const migrated = readJson(npxSettingsPath).providerInstances.gemini;
  assert.equal(migrated.config.commandPath, STUB_COMMAND_PATH);
  assert.equal(Object.prototype.hasOwnProperty.call(migrated.config, "commandArgs"), false);
  assert.deepEqual(migrated.config, {
    agentId: "gemini-task-acp",
    source: "local",
    commandPath: STUB_COMMAND_PATH,
  });

  const customBaseDir = path.join(home, "custom-args");
  const customSettingsPath = settingsPathFor(customBaseDir);
  writeJson(customSettingsPath, {
    providerInstances: {
      gemini: {
        driver: "acpRegistry",
        displayName: "Gemini",
        enabled: true,
        config: {
          agentId: "gemini-task-acp",
          source: "local",
          commandPath: "/old/gemini-task-acp",
          commandArgs: ["--custom"],
        },
        environment: [],
      },
    },
  });
  const customRes = runNode(
    SETUP_SCRIPT,
    [
      "--mode",
      "file",
      "--base-dir",
      customBaseDir,
      "--port",
      String(port),
      "--command-path",
      "/opt/homebrew/bin/gemini-task-acp",
    ],
    env,
  );
  assert.equal(customRes.status, 0, customRes.stderr);
  assert.doesNotMatch(customRes.stderr, /removed stale npx commandArgs/);
  const preserved = readJson(customSettingsPath).providerInstances.gemini;
  assert.deepEqual(preserved.config.commandArgs, ["--custom"]);
  assert.equal(preserved.config.commandPath, STUB_COMMAND_PATH);
});

test("refuses to overwrite a corrupt settings.json", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const settingsPath = settingsPathFor(baseDir);
  fs.mkdirSync(path.dirname(settingsPath), { recursive: true });
  fs.writeFileSync(settingsPath, "{ not json", "utf8");
  const port = await getClosedPort();
  const res = runNode(
    SETUP_SCRIPT,
    ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
    minimalEnv(home),
  );
  assert.equal(res.status, 1, res.stderr);
  assert.match(res.stderr, /not valid JSON/i);
  assert.match(res.stderr, /refusing/i);
  assert.equal(fs.readFileSync(settingsPath, "utf8"), "{ not json");
  assert.deepEqual(fs.readdirSync(path.dirname(settingsPath)), ["settings.json"]);
});

test("refuses file mode and auto mode when T3 is listening but RPC is unusable", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const settingsPath = settingsPathFor(baseDir);
  const listener = await startTcpListener(t);
  const env = minimalEnv(home);

  const fileRes = runNode(
    SETUP_SCRIPT,
    [
      "--mode",
      "file",
      "--base-dir",
      baseDir,
      "--port",
      String(listener.port),
      "--command-path",
      COMMAND_PATH,
    ],
    env,
  );
  assert.equal(fileRes.status, 1, fileRes.stderr);
  assert.match(fileRes.stderr, new RegExp(`127\\.0\\.0\\.1:${listener.port}`));
  assert.match(fileRes.stderr, /T3 Code/i);
  assert.match(fileRes.stderr, /Quit T3 Code/);
  assert.equal(fs.existsSync(settingsPath), false);

  // auto: port is open, but no t3 CLI -> RPC unusable -> must abort cleanly.
  const autoRes = runNode(
    SETUP_SCRIPT,
    [
      "--mode",
      "auto",
      "--base-dir",
      baseDir,
      "--port",
      String(listener.port),
      "--command-path",
      COMMAND_PATH,
    ],
    env,
  );
  assert.equal(autoRes.status, 1, autoRes.stderr);
  assert.match(autoRes.stderr, /t3 CLI/);
  assert.match(autoRes.stderr, /Quit T3 Code/);
  assert.equal(fs.existsSync(settingsPath), false);

  // explicit rpc without t3 CLI fails cleanly too.
  const rpcRes = runNode(
    SETUP_SCRIPT,
    [
      "--mode",
      "rpc",
      "--base-dir",
      baseDir,
      "--port",
      String(listener.port),
      "--command-path",
      COMMAND_PATH,
    ],
    env,
  );
  assert.equal(rpcRes.status, 1, rpcRes.stderr);
  assert.match(rpcRes.stderr, /t3 CLI/);
  assert.equal(fs.existsSync(settingsPath), false);
});

test("notes a duplicate when another providerInstances entry already uses gemini-task-acp", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const settingsPath = settingsPathFor(baseDir);
  writeJson(settingsPath, {
    providerInstances: {
      "other-acp": {
        driver: "acpRegistry",
        displayName: "Other",
        enabled: true,
        config: { agentId: "gemini-task-acp", source: "local", commandPath: "/usr/local/bin/gemini-task-acp" },
        environment: [],
      },
      legacy: {
        driver: "acpRegistry",
        displayName: "Legacy",
        enabled: false,
        config: { source: "local", commandPath: "/some/dir/gemini-task-acp" },
        environment: [],
      },
      "npx-fallback": {
        driver: "acpRegistry",
        displayName: "Npx",
        enabled: true,
        config: {
          source: "local",
          commandPath: "npx",
          commandArgs: ["-y", "gemini-task-acp"],
        },
        environment: [],
      },
      unrelated: {
        driver: "acpRegistry",
        displayName: "Unrelated",
        enabled: true,
        config: { agentId: "other", source: "local", commandPath: "/bin/other" },
        environment: [],
      },
    },
  });
  const port = await getClosedPort();
  const res = runNode(
    SETUP_SCRIPT,
    ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
    minimalEnv(home),
  );
  assert.equal(res.status, 0, res.stderr);
  assert.match(res.stderr, /other-acp/);
  assert.match(res.stderr, /legacy/);
  assert.match(res.stderr, /npx-fallback/);
  assert.match(res.stderr, /duplicate/i);
  assert.doesNotMatch(res.stderr, /unrelated/);
  const updated = readJson(settingsPath);
  assert.equal(updated.providerInstances.gemini.enabled, true);
  assert.equal(updated.providerInstances["other-acp"].displayName, "Other");
  assert.equal(updated.providerInstances["npx-fallback"].displayName, "Npx");
});

// ---------------------------------------------------------------------------
// Wrapper dispatch
// ---------------------------------------------------------------------------

test("wrapper dispatches setup directly and accepts silent t3 alias before checking for the vendor binary", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const port = await getClosedPort();
  const env = withStubCmd(minimalEnv(home, null, { T3CODE_HOME: baseDir, T3_PORT: String(port) }));

  for (const args of [["setup", "--help"], ["setup", "-h"], ["setup", "t3", "--help"]]) {
    const res = runNode(WRAPPER_SCRIPT, args, env);
    assert.equal(res.status, 0, `${args.join(" ")}: ${res.stderr}`);
    assert.match(res.stdout, /gemini-task-acp setup \[--dry-run\]/);
    assert.doesNotMatch(res.stdout, /setup t3/);
  }

  const bad = runNode(WRAPPER_SCRIPT, ["setup", "nope"], env);
  assert.equal(bad.status, 2, bad.stderr);
  assert.match(bad.stderr, /unknown setup target/i);
  assert.match(bad.stderr, /Usage: gemini-task-acp setup \[--dry-run\]/);

  const direct = runNode(WRAPPER_SCRIPT, ["setup", "--dry-run"], env);
  const alias = runNode(WRAPPER_SCRIPT, ["setup", "t3", "--dry-run"], env);
  assert.equal(direct.status, 0, direct.stderr);
  assert.equal(alias.status, 0, alias.stderr);
  assert.equal(direct.stdout, alias.stdout);
  const out = JSON.parse(direct.stdout);
  assert.equal(out.mode, "file");
  assert.equal(out.instance.config.commandPath, STUB_COMMAND_PATH);
  assert.equal(fs.existsSync(settingsPathFor(baseDir)), false);
});

test("command-path falls back to gemini-task-acp with a warning when not on PATH", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const port = await getClosedPort();
  const res = runNode(
    SETUP_SCRIPT,
    ["--dry-run"],
    minimalEnv(home, null, { T3CODE_HOME: baseDir, T3_PORT: String(port) }),
  );
  assert.equal(res.status, 0, res.stderr);
  assert.match(res.stderr, /warning:/i);
  assert.match(res.stderr, /gemini-task-acp/);
  assert.equal(JSON.parse(res.stdout).instance.config.commandPath, "gemini-task-acp");
});

test("T3CODE_HOME and T3_PORT configure base directory and port", (t) => {
  const home = makeTmp(t);
  const envBase = path.join(home, "custom-t3");
  const env = withStubCmd(minimalEnv(home, undefined, { T3CODE_HOME: envBase, T3_PORT: "1" }));
  const res = runNode(SETUP_SCRIPT, ["--dry-run"], env);
  assert.equal(res.status, 0, res.stderr);
  const out = JSON.parse(res.stdout);
  assert.equal(out.settingsPath, settingsPathFor(envBase));
  assert.equal(out.mode, "file");

  const badEnv = minimalEnv(home, undefined, { T3_PORT: "not-a-port" });
  const bad = runNode(SETUP_SCRIPT, ["--dry-run"], badEnv);
  assert.equal(bad.status, 2, bad.stderr);
  assert.match(bad.stderr, /T3_PORT/);
});

// ---------------------------------------------------------------------------
// RPC mode (Node >= 22 only)
// ---------------------------------------------------------------------------

test(
  "rpc mode fresh create upserts enabled:true once, verifies settings, waits for probe, revokes session",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    const ctx = await setupRpcEnv(t, { probeDelayMs: 600 });
    const res = await runNodeAsync(
      SETUP_SCRIPT,
      [
        "--mode",
        "rpc",
        "--base-dir",
        ctx.baseDir,
        "--port",
        String(ctx.port),
        "--command-path",
        COMMAND_PATH,
        "--timeout",
        "10",
      ],
      ctx.env,
    );
    assert.equal(res.status, 0, res.stdout + res.stderr);

    assert.equal(ctx.mock.state.connections, 1);
    assert.equal(ctx.mock.state.requests.length, 1);
    const req = ctx.mock.state.requests[0];
    assert.equal(req.tag, "server.updateSettings");
    assert.deepEqual(req.payload.providerInstanceMutation, {
      operation: "upsert",
      instanceId: "gemini",
      instance: {
        driver: "acpRegistry",
        displayName: "Gemini",
        enabled: true,
        config: { agentId: "gemini-task-acp", source: "local", commandPath: STUB_COMMAND_PATH },
        environment: [],
      },
    });

    assert.equal(ctx.mock.state.upgrades.length, 1);
    assert.equal(ctx.mock.state.upgrades[0].headers.authorization, `Bearer ${ctx.stub.token}`);
    assert.match(ctx.mock.state.upgrades[0].url, /^\/ws\?orchestrationProtocol=2/);
    assert.match(ctx.mock.state.upgrades[0].url, /clientAppVersion=/);

    const settings = readJson(ctx.settingsPath);
    assert.equal(settings.providerInstances.gemini.enabled, true);
    assert.equal(settings.providerInstances.gemini.config.commandPath, STUB_COMMAND_PATH);

    const log = readStubLog(ctx.stub.logPath);
    const issue = log.find((entry) => entry.event === "issue");
    assert.ok(issue, "expected auth session issue");
    const issuedLabel = issue.args[issue.args.indexOf("--label") + 1];
    assert.match(issuedLabel, /^setup-t3:\d+:[0-9a-f]+$/);
    assert.ok(
      log.some((entry) => entry.event === "revoke" && entry.id === ctx.stub.sessionId),
      `expected revoke, log=${JSON.stringify(log)}`,
    );

    assert.ok(!(res.stdout + res.stderr).includes(ctx.stub.token));
    assert.match(res.stdout, /ACP probe Success/);
    assert.match(res.stdout, /Accessibility/);
    assert.match(res.stdout, /Gemini Safe Storage/);
  },
);

test(
  "rpc mode toggles an already-enabled instance off -> on and waits for probe",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    const ctx = await setupRpcEnv(t, {
      initialSettings: { providerInstances: { gemini: EXISTING_GEMINI } },
      probeDelayMs: 150,
    });
    const started = Date.now();
    const res = await runNodeAsync(
      SETUP_SCRIPT,
      [
        "--mode",
        "rpc",
        "--base-dir",
        ctx.baseDir,
        "--port",
        String(ctx.port),
        "--command-path",
        "/new/gemini-task-acp",
        "--timeout",
        "10",
      ],
      ctx.env,
    );
    const elapsed = Date.now() - started;
    assert.equal(res.status, 0, res.stdout + res.stderr);
    assert.equal(ctx.mock.state.requests.length, 2);
    const [off, on] = ctx.mock.state.requests;
    assert.equal(off.payload.providerInstanceMutation.instance.enabled, false);
    assert.equal(on.payload.providerInstanceMutation.instance.enabled, true);
    for (const req of [off, on]) {
      const inst = req.payload.providerInstanceMutation.instance;
      assert.equal(req.payload.providerInstanceMutation.operation, "upsert");
      assert.equal(req.payload.providerInstanceMutation.instanceId, "gemini");
      assert.equal(inst.displayName, "My Gemini");
      assert.deepEqual(inst.environment, [{ name: "KEEP_ME", value: "1", sensitive: true }]);
      assert.deepEqual(inst.commandArgs, ["--verbose"]);
      assert.equal(inst.extraKey, "kept");
      assert.equal(inst.config.agentId, "gemini-task-acp");
      assert.equal(inst.config.source, "local");
      assert.equal(inst.config.commandPath, STUB_COMMAND_PATH);
    }
    assert.ok(elapsed >= 1200, `expected the off -> on delay, elapsed=${elapsed}ms`);
    assert.equal(readJson(ctx.settingsPath).providerInstances.gemini.enabled, true);
    const log = readStubLog(ctx.stub.logPath);
    assert.ok(log.some((entry) => entry.event === "revoke" && entry.id === ctx.stub.sessionId));
    assert.ok(!(res.stdout + res.stderr).includes(ctx.stub.token));
    assert.match(res.stdout, /restarted/i);
  },
);

test(
  "rpc mode --dry-run reports mode/restart without tokens, connections, or writes",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    const ctx = await setupRpcEnv(t, {
      initialSettings: { providerInstances: { gemini: EXISTING_GEMINI } },
    });
    const before = fs.readFileSync(ctx.settingsPath, "utf8");

    const res = runNode(
      SETUP_SCRIPT,
      [
        "--dry-run",
        "--base-dir",
        ctx.baseDir,
        "--port",
        String(ctx.port),
        "--command-path",
        "/new/gemini-task-acp",
      ],
      ctx.env,
    );
    assert.equal(res.status, 0, res.stdout + res.stderr);
    const out = JSON.parse(res.stdout);
    assert.equal(out.mode, "rpc");
    assert.equal(out.restart, true);
    assert.equal(out.instance.enabled, true);
    assert.equal(out.instance.environment[0].value, "<redacted>");
    assert.equal(ctx.mock.state.connections, 0);
    assert.equal(ctx.mock.state.requests.length, 0);
    assert.deepEqual(readStubLog(ctx.stub.logPath), []);
    assert.equal(fs.readFileSync(ctx.settingsPath, "utf8"), before);


  },
);

test(
  "SIGINT during an rpc update revokes the temp session and exits 130",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    const ctx = await setupRpcEnv(t, { delayResponseMs: 20000 });
    const child = spawn(
      process.execPath,
      [SETUP_SCRIPT],
      {
        env: withStubCmd({ ...ctx.env, T3CODE_HOME: ctx.baseDir, T3_PORT: String(ctx.port) }),
        stdio: ["ignore", "pipe", "pipe"],
      },
    );
    t.after(() => {
      try {
        child.kill("SIGKILL");
      } catch {}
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

    const deadline = Date.now() + 10000;
    while (Date.now() < deadline && ctx.mock.state.requests.length === 0) {
      await new Promise((resolve) => setTimeout(resolve, 25));
    }
    assert.equal(ctx.mock.state.requests.length, 1, "expected setup to send an upsert");

    child.kill("SIGINT");
    const result = await new Promise((resolve) => {
      child.on("close", (status, signal) => resolve({ status, signal }));
    });
    assert.equal(result.status, 130, `status=${result.status} signal=${result.signal} stderr=${stderr}`);
    const log = readStubLog(ctx.stub.logPath);
    assert.ok(
      log.some((entry) => entry.event === "revoke" && entry.id === ctx.stub.sessionId),
      `expected revoke on SIGINT, log=${JSON.stringify(log)}`,
    );
    assert.ok(!(stdout + stderr).includes(ctx.stub.token));
  },
);

test(
  "rpc mode prefers the runtime from service-state.json and sends its version",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    const ctx = await setupRpcEnv(t, { probeDelayMs: 50 });
    const versionDir = path.join(ctx.baseDir, "runtime", "versions", "0.9.9");
    fs.mkdirSync(versionDir, { recursive: true });
    const runtimeBin = path.join(versionDir, "t3");
    fs.copyFileSync(ctx.stub.binPath, runtimeBin);
    fs.chmodSync(runtimeBin, 0o755);
    writeJson(path.join(ctx.baseDir, "runtime", "service-state.json"), {
      activeVersion: "0.9.9",
    });
    const res = await runNodeAsync(
      SETUP_SCRIPT,
      [
        "--mode",
        "rpc",
        "--base-dir",
        ctx.baseDir,
        "--port",
        String(ctx.port),
        "--command-path",
        COMMAND_PATH,
        "--timeout",
        "10",
      ],
      ctx.env,
    );
    assert.equal(res.status, 0, res.stdout + res.stderr);
    assert.match(ctx.mock.state.upgrades[0].url, /clientAppVersion=0\.9\.9/);
    const log = readStubLog(ctx.stub.logPath);
    assert.ok(log.some((entry) => entry.event === "issue"));
    assert.ok(log.some((entry) => entry.event === "revoke" && entry.id === ctx.stub.sessionId));
  },
);

// ---------------------------------------------------------------------------
// restart-gemini-task-acp.mjs (shared t3-rpc.js consumer)
// ---------------------------------------------------------------------------

test(
  "restart script skips unrelated 'gemini' instance and auto-detects unique gemini-task-acp entry",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    const unrelatedGemini = {
      driver: "acpRegistry",
      displayName: "Official Gemini CLI",
      enabled: true,
      config: { agentId: "gemini-cli", source: "local", commandPath: "/usr/local/bin/gemini" },
    };
    const ctx = await setupRpcEnv(t, {
      initialSettings: {
        providerInstances: {
          gemini: unrelatedGemini,
          acpRegistry_gemini_task_acp: EXISTING_GEMINI,
        },
      },
      probeDelayMs: 50,
    });
    const res = await runNodeAsync(
      RESTART_SCRIPT,
      ["--base-dir", ctx.baseDir, "--port", String(ctx.port), "--timeout", "10"],
      ctx.env,
    );
    assert.equal(res.status, 0, res.stdout + res.stderr);
    assert.equal(ctx.mock.state.requests.length, 2);
    assert.equal(ctx.mock.state.requests[0].payload.providerInstanceMutation.instanceId, "acpRegistry_gemini_task_acp");
    assert.equal(ctx.mock.state.requests[0].payload.providerInstanceMutation.instance.enabled, false);
    assert.equal(ctx.mock.state.requests[1].payload.providerInstanceMutation.instanceId, "acpRegistry_gemini_task_acp");
    assert.equal(ctx.mock.state.requests[1].payload.providerInstanceMutation.instance.enabled, true);
    const log = readStubLog(ctx.stub.logPath);
    assert.ok(log.some((entry) => entry.event === "revoke" && entry.id === ctx.stub.sessionId));
  },
);

test(
  "restart script prefers matching 'gemini' over legacy 'acpRegistry_acp' and trims --instance-id",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    const ctx = await setupRpcEnv(t, {
      initialSettings: {
        providerInstances: {
          acpRegistry_acp: EXISTING_GEMINI,
          gemini: EXISTING_GEMINI,
        },
      },
      probeDelayMs: 50,
    });
    const autoRes = await runNodeAsync(
      RESTART_SCRIPT,
      ["--base-dir", ctx.baseDir, "--port", String(ctx.port), "--timeout", "10"],
      ctx.env,
    );
    assert.equal(autoRes.status, 0, autoRes.stdout + autoRes.stderr);
    assert.equal(ctx.mock.state.requests[0].payload.providerInstanceMutation.instanceId, "gemini");

    const explicitRes = await runNodeAsync(
      RESTART_SCRIPT,
      [
        "--base-dir",
        ctx.baseDir,
        "--port",
        String(ctx.port),
        "--timeout",
        "10",
        "--instance-id",
        " acpRegistry_acp ",
      ],
      ctx.env,
    );
    assert.equal(explicitRes.status, 0, explicitRes.stdout + explicitRes.stderr);
    assert.equal(ctx.mock.state.requests[2].payload.providerInstanceMutation.instanceId, "acpRegistry_acp");
  },
);

test(
  "restart script rejects ambiguous custom instances, prototype keys, and non-object settings.json",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    const ctx = await setupRpcEnv(t, {
      initialSettings: {
        providerInstances: {
          custom_a: EXISTING_GEMINI,
          custom_b: EXISTING_GEMINI,
        },
      },
    });
    const ambiguous = await runNodeAsync(
      RESTART_SCRIPT,
      ["--base-dir", ctx.baseDir, "--port", String(ctx.port), "--timeout", "5"],
      ctx.env,
    );
    assert.equal(ambiguous.status, 1);
    assert.match(ambiguous.stderr, /multiple gemini-task-acp provider instances found/);

    const protoKey = await runNodeAsync(
      RESTART_SCRIPT,
      [
        "--base-dir",
        ctx.baseDir,
        "--port",
        String(ctx.port),
        "--timeout",
        "5",
        "--instance-id",
        "toString",
      ],
      ctx.env,
    );
    assert.equal(protoKey.status, 1);
    assert.match(protoKey.stderr, /not found/);

    fs.writeFileSync(ctx.settingsPath, "null\n", "utf8");
    const nullSettings = await runNodeAsync(
      RESTART_SCRIPT,
      ["--base-dir", ctx.baseDir, "--port", String(ctx.port), "--timeout", "5"],
      ctx.env,
    );
    assert.equal(nullSettings.status, 1);
    assert.match(nullSettings.stderr, /no providerInstances found/);
    assert.equal(ctx.mock.state.requests.length, 0);
  },
);

// ---------------------------------------------------------------------------
// Post-setup read-only doctor quick readiness check (U2)
// ---------------------------------------------------------------------------

function makeDoctorStub(dir, { report, exitCode = 0, rawStdout = null, logPath = null }) {
  const stubPath = path.join(dir, "doctor-stub");
  const script = `#!${process.execPath}
const fs = require("fs");
const args = process.argv.slice(2);
${logPath ? `fs.appendFileSync(${JSON.stringify(logPath)}, JSON.stringify({ args, keychainInteraction: process.env.GEMINI_TASK_ACP_KEYCHAIN_INTERACTION || null }) + "\\n");` : ""}
${
  rawStdout !== null
    ? `process.stdout.write(${JSON.stringify(rawStdout)});`
    : `process.stdout.write(${JSON.stringify(JSON.stringify(report) + "\n")});`
}
process.exit(${exitCode});
`;
  fs.writeFileSync(stubPath, script, { mode: 0o755 });
  return stubPath;
}

test("file mode runs read-only doctor --json and prints ready summary", async (t) => {
  const tmp = makeTmp(t);
  const baseDir = path.join(tmp, ".t3");
  const port = await getClosedPort();
  const logPath = path.join(tmp, "doctor.log");
  const doctorStub = makeDoctorStub(tmp, {
    logPath,
    report: {
      ok: true,
      ready: true,
      accessibilityTrusted: true,
      geminiInstalled: true,
      geminiVersion: "1.159.5.1849",
      geminiVersionCompatibility: "verified",
      geminiVerifiedBaseline: "1.159.4.1815...1.159.5.1849",
      geminiUILanguage: "en",
      geminiUILanguageSupport: "supported",
      geminiRunning: true,
      mainWindow: true,
      taskMode: true,
      geminiSignedIn: true,
      screenLocked: false,
      displayAsleep: false,
      storeReadable: true,
    },
  });

  const res = runNode(
    SETUP_SCRIPT,
    ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
    minimalEnv(tmp, null, { GEMINI_TASK_ACP_BIN: doctorStub }),
  );
  assert.equal(res.status, 0, res.stdout + res.stderr);
  assert.match(res.stdout, /Quick readiness check \(read-only\):/);
  assert.match(res.stdout, /\[ok\] Accessibility: granted/);
  assert.match(res.stdout, /terminal\/shell process/);
  assert.match(res.stdout, /\[ok\] Gemini\.app: running, signed in, Task mode, v1\.159\.5\.1849/);
  assert.match(res.stdout, /\[ok\] Local DB: ChatInfo2\.store readable/);
  assert.match(res.stdout, /\[next\] Keychain: not prompted in non-interactive terminal.*gemini-task-acp setup.*Gemini Safe Storage/);

  const invocations = fs
    .readFileSync(logPath, "utf8")
    .trim()
    .split("\n")
    .map((line) => JSON.parse(line));
  assert.deepEqual(invocations, [{ args: ["doctor", "--json"], keychainInteraction: "0" }]);
});

test("file mode surfaces missing permissions, Task mode, and unsupported UI language hints", async (t) => {
  const tmp = makeTmp(t);
  const baseDir = path.join(tmp, ".t3");
  const port = await getClosedPort();
  const doctorStub = makeDoctorStub(tmp, {
    report: {
      ok: false,
      ready: false,
      accessibilityTrusted: false,
      geminiInstalled: true,
      geminiVersion: "1.160.0.1900",
      geminiVersionCompatibility: "newer",
      geminiVerifiedBaseline: "1.159.4.1815...1.159.5.1849",
      geminiUILanguage: "ja",
      geminiUILanguageSupport: "unsupported",
      geminiRunning: true,
      mainWindow: true,
      taskMode: false,
      geminiSignedIn: true,
      screenLocked: false,
      displayAsleep: false,
      storeReadable: false,
    },
  });

  const res = runNode(
    SETUP_SCRIPT,
    ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
    minimalEnv(tmp, null, { GEMINI_TASK_ACP_BIN: doctorStub }),
  );
  assert.equal(res.status, 0, res.stdout + res.stderr);
  assert.match(res.stdout, /\[!!\] Accessibility: not granted/);
  assert.match(res.stdout, /terminal\/shell process/);
  assert.match(res.stdout, /\[warn\] Gemini\.app: running \(not in Task mode\)/);
  assert.match(res.stdout, /\[!!\] Local DB: ChatInfo2\.store not readable/);
  assert.match(
    res.stdout,
    /\[warn\] Gemini UI language: ja .*defaults write com\.google\.GeminiMacOS AppleLanguages -array en/,
  );
  assert.match(res.stdout, /\[warn\] Gemini version: v1\.160\.0\.1900 is newer than verified baseline/);
  assert.match(res.stdout, /\[next\] Keychain: skipped because ChatInfo2\.store is not readable/);
  assert.match(res.stdout, /\[next\] Fix the item\(s\) above.*gemini-task-acp doctor/);
});

test("--dry-run skips doctor --json, and failing doctor falls back cleanly", async (t) => {
  const tmp = makeTmp(t);
  const baseDir = path.join(tmp, ".t3");
  const port = await getClosedPort();
  const logPath = path.join(tmp, "doctor.log");
  const doctorStub = makeDoctorStub(tmp, {
    logPath,
    report: { ready: true },
  });

  const dryRun = runNode(
    SETUP_SCRIPT,
    [
      "--mode",
      "file",
      "--base-dir",
      baseDir,
      "--port",
      String(port),
      "--command-path",
      COMMAND_PATH,
      "--dry-run",
    ],
    minimalEnv(tmp, null, { GEMINI_TASK_ACP_BIN: doctorStub }),
  );
  assert.equal(dryRun.status, 0, dryRun.stdout + dryRun.stderr);
  assert.equal(JSON.parse(dryRun.stdout).dryRun, true);
  assert.equal(fs.existsSync(logPath), false, "--dry-run must not execute doctor");

  const badStub = makeDoctorStub(tmp, { rawStdout: "not-json\n", exitCode: 1 });
  const fallback = runNode(
    SETUP_SCRIPT,
    ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
    minimalEnv(tmp, null, { GEMINI_TASK_ACP_BIN: badStub }),
  );
  assert.equal(fallback.status, 0, fallback.stdout + fallback.stderr);
  assert.match(fallback.stdout, /First-run reminders:/);
  assert.match(fallback.stdout, /Gemini Safe Storage/);
});

test("ready report with unsupported UI language directs user to fix item above, and bare/npx command paths are not executed from CWD", async (t) => {
  const tmp = makeTmp(t);
  const baseDir = path.join(tmp, ".t3");
  const port = await getClosedPort();
  const doctorStub = makeDoctorStub(tmp, {
    report: {
      ok: true,
      ready: true,
      accessibilityTrusted: true,
      geminiInstalled: true,
      geminiVersion: "1.159.5.1849",
      geminiVersionCompatibility: "verified",
      geminiUILanguage: "zh_TW",
      geminiUILanguageSupport: "unsupported",
      geminiRunning: true,
      mainWindow: true,
      taskMode: true,
      geminiSignedIn: true,
      screenLocked: false,
      displayAsleep: false,
      storeReadable: true,
    },
  });
  const warnRes = runNode(
    SETUP_SCRIPT,
    ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
    minimalEnv(tmp, null, { GEMINI_TASK_ACP_BIN: doctorStub }),
  );
  assert.equal(warnRes.status, 0, warnRes.stdout + warnRes.stderr);
  assert.match(warnRes.stdout, /\[warn\] Gemini UI language: zh_TW/);
  assert.match(warnRes.stdout, /\[next\] Fix the item\(s\) above/);

  // A bare command name must never execute a same-named file from process.cwd().
  const cwdMarker = path.join(tmp, "cwd-ran.txt");
  const fakeCwdBin = path.join(tmp, "gemini-task-acp");
  fs.writeFileSync(
    fakeCwdBin,
    `#!${process.execPath}\nrequire("fs").writeFileSync(${JSON.stringify(cwdMarker)}, "ran");\n`,
    { mode: 0o755 },
  );
  const bareRes = spawnSync(
    process.execPath,
    [SETUP_SCRIPT],
    {
      encoding: "utf8",
      cwd: tmp,
      env: minimalEnv(tmp, null, {
        GEMINI_TASK_ACP_BIN: undefined,
        T3CODE_HOME: baseDir,
        T3_PORT: String(port),
      }),
      timeout: 30000,
    },
  );
  assert.equal(bareRes.status, 0, bareRes.stdout + bareRes.stderr);
  assert.equal(fs.existsSync(cwdMarker), false, "bare command-path must not run file from CWD");

  // npx command-path must never be executed as doctor, even when it is an executable file.
  const npxMarker = path.join(tmp, "npx-ran.txt");
  const fakeNpxBin = path.join(tmp, "npx");
  fs.writeFileSync(
    fakeNpxBin,
    `#!${process.execPath}\nrequire("fs").writeFileSync(${JSON.stringify(npxMarker)}, "ran");\n`,
    { mode: 0o755 },
  );
  const npxRes = runNode(
    SETUP_SCRIPT,
    ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", fakeNpxBin],
    minimalEnv(tmp, null, { GEMINI_TASK_ACP_BIN: undefined }),
  );
  assert.equal(npxRes.status, 0, npxRes.stdout + npxRes.stderr);
  assert.equal(fs.existsSync(npxMarker), false, "npx command-path must not be executed as doctor");
});

test(
  "rpc mode revokes auth token before running read-only doctor --json",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    const ctx = await setupRpcEnv(t, { initialSettings: {} });
    const stubDir = makeTmp(t);
    const revokeSeenPath = path.join(stubDir, "revoke-seen.txt");
    const doctorStub = path.join(stubDir, "doctor-stub");
    const doctorReport = {
      ok: true,
      ready: true,
      accessibilityTrusted: true,
      geminiInstalled: true,
      geminiRunning: true,
      mainWindow: true,
      taskMode: true,
      geminiSignedIn: true,
      screenLocked: false,
      displayAsleep: false,
      storeReadable: true,
    };
    fs.writeFileSync(
      doctorStub,
      `#!${process.execPath}
const fs = require("fs");
const stubLog = fs.existsSync(${JSON.stringify(ctx.stub.logPath)})
  ? fs.readFileSync(${JSON.stringify(ctx.stub.logPath)}, "utf8")
  : "";
fs.writeFileSync(${JSON.stringify(revokeSeenPath)}, stubLog.includes('"event":"revoke"') ? "revoked" : "not-revoked");
process.stdout.write(${JSON.stringify(JSON.stringify(doctorReport) + "\n")});
`,
      { mode: 0o755 },
    );
    const res = await runNodeAsync(
      SETUP_SCRIPT,
      [
        "--mode",
        "rpc",
        "--base-dir",
        ctx.baseDir,
        "--port",
        String(ctx.port),
        "--command-path",
        COMMAND_PATH,
        "--timeout",
        "10",
      ],
      { ...ctx.env, GEMINI_TASK_ACP_BIN: doctorStub },
    );
    assert.equal(res.status, 0, res.stdout + res.stderr);
    assert.match(res.stdout, /ACP probe Success/);
    assert.match(res.stdout, /Quick readiness check \(read-only\):/);
    assert.match(res.stdout, /\[ok\] Accessibility:/);
    assert.match(res.stdout, /Gemini Safe Storage/);
    assert.equal(fs.readFileSync(revokeSeenPath, "utf8"), "revoked");
    const log = readStubLog(ctx.stub.logPath);
    assert.ok(log.some((entry) => entry.event === "revoke" && entry.id === ctx.stub.sessionId));
  },
);

test(
  "rpc restart ignores stale probeConfiguration Success written during disable window",
  { skip: RPC_SKIP, timeout: 45000 },
  async (t) => {
    const initialSettings = {
      providerInstances: {
        gemini: { ...EXISTING_GEMINI, enabled: true },
      },
    };
    const ctx = await setupRpcEnv(t, {
      initialSettings,
      staleProbeOnDisable: true,
      suppressEnableProbe: true,
    });
    const res = await runNodeAsync(
      SETUP_SCRIPT,
      [],
      withStubCmd({ ...ctx.env, T3CODE_HOME: ctx.baseDir, T3_PORT: String(ctx.port) }),
      40000,
    );
    assert.equal(res.status, 1, "must not treat pre-enable probe Success as post-enable probe");
    assert.match(res.stderr, /ACP probe did not report Success/);
  },
);

// ---------------------------------------------------------------------------
// Accessibility request marker, acknowledgement, guidance, and reset
// ---------------------------------------------------------------------------

function makeFakeOpen(dir) {
  const logPath = path.join(dir, "open.log");
  const openPath = path.join(dir, "fake-open");
  fs.writeFileSync(
    openPath,
    `#!${process.execPath}\nrequire("fs").appendFileSync(${JSON.stringify(
      logPath,
    )}, JSON.stringify(process.argv.slice(2)) + "\\n");\n`,
    { mode: 0o755 },
  );
  fs.chmodSync(openPath, 0o755);
  return { openPath, logPath };
}

function readOpenLog(logPath) {
  if (!fs.existsSync(logPath)) return [];
  return fs
    .readFileSync(logPath, "utf8")
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line));
}

test("file mode in a TTY writes a one-shot Accessibility request marker", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const stateDir = path.join(home, ".config", "gemini-task-acp");
  const launcherPath = makeFakeLauncher(baseDir);
  const port = await getClosedPort();
  const env = minimalEnv(home);

  const res = runNodeTty(
    SETUP_SCRIPT,
    ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
    env,
  );
  const output = res.stdout + res.stderr;
  assert.equal(res.status, 0, output);

  const paths = accessibilityPaths(stateDir);
  const request = JSON.parse(fs.readFileSync(paths.requestPath, "utf8"));
  assert.equal(request.schemaVersion, 1);
  assert.match(request.nonce, /^[0-9a-f]{48}$/);
  assert.equal(request.expectedResponsibleExecutable, path.resolve(launcherPath));
  assert.ok(request.expiresAt > Math.floor(Date.now() / 1000) + 600);
  assert.equal(fs.statSync(paths.requestPath).mode & 0o777, 0o600);
  assert.equal(fs.statSync(stateDir).mode & 0o077, 0);
  assert.deepEqual(listClaimFiles(stateDir), []);
  assert.equal(fs.existsSync(paths.resultPath), false);

  assert.match(output, /request queued for the next T3-launched provider/);
  assert.match(output, /launcher: /);
  assert.match(output, /System Settings > Privacy & Security > Accessibility/);
  assert.doesNotMatch(output, /Quick readiness check/);
});

test("file mode outside a TTY writes no Accessibility request marker", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const stateDir = path.join(home, ".config", "gemini-task-acp");
  makeFakeLauncher(baseDir);
  const port = await getClosedPort();
  const env = minimalEnv(home);

  const res = runNode(
    SETUP_SCRIPT,
    ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
    env,
  );
  const output = res.stdout + res.stderr;
  assert.equal(res.status, 0, output);
  assert.equal(fs.existsSync(path.join(stateDir, "accessibility-prompt-request.json")), false);
  assert.match(output, /Non-interactive terminal: no Accessibility request was written/);
  assert.match(output, /System Settings > Privacy & Security > Accessibility/);
});

test("--dry-run in a TTY writes no Accessibility marker and keeps JSON output", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const stateDir = path.join(home, ".config", "gemini-task-acp");
  makeFakeLauncher(baseDir);
  const port = await getClosedPort();
  const env = minimalEnv(home);

  const res = runNodeTty(
    SETUP_SCRIPT,
    [
      "--dry-run",
      "--mode",
      "file",
      "--base-dir",
      baseDir,
      "--port",
      String(port),
      "--command-path",
      COMMAND_PATH,
    ],
    env,
  );
  assert.equal(res.status, 0, res.stdout + res.stderr);
  const out = JSON.parse(res.stdout);
  assert.equal(out.dryRun, true);
  assert.equal(fs.existsSync(stateDir), false);
});

test(
  "rpc mode in a TTY writes the Accessibility marker before updateSettings and auto-opens Settings when promptRequested is true but untrusted",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    const home = makeTmp(t);
    const baseDir = path.join(home, ".t3");
    const stubDir = path.join(home, "stub-bin");
    fs.mkdirSync(stubDir, { recursive: true });
    const stub = writeStubT3(stubDir);
    const launcherPath = makeFakeLauncher(baseDir);
    const stateDir = path.join(home, ".config", "gemini-task-acp");
    const paths = accessibilityPaths(stateDir);
    let requestAtUpdate = null;

    const mock = createMockT3Server({
      baseDir,
      initialSettings: {},
      probeDelayMs: 50,
      onUpdateSettings: (msg) => {
        const inst = msg.payload?.providerInstanceMutation?.instance;
        if (!inst || inst.enabled !== true) return;
        if (!fs.existsSync(paths.requestPath)) return;
        requestAtUpdate = JSON.parse(fs.readFileSync(paths.requestPath, "utf8"));
        fs.unlinkSync(paths.requestPath);
        writeAckResult(stateDir, requestAtUpdate.nonce, {
          stage: "claimed",
          trusted: false,
          promptRequested: false,
        });
        writeAckResult(stateDir, requestAtUpdate.nonce, {
          stage: "complete",
          trusted: false,
          promptRequested: true,
        });
      },
    });
    const port = await mock.start();
    t.after(() => mock.close());

    const { openPath, logPath } = makeFakeOpen(home);
    const env = minimalEnv(home, stubDir, { GEMINI_TASK_ACP_OPEN_BIN: openPath });
    const res = await runNodeTtyAsync(
      SETUP_SCRIPT,
      [
        "--mode",
        "rpc",
        "--base-dir",
        baseDir,
        "--port",
        String(port),
        "--command-path",
        COMMAND_PATH,
        "--timeout",
        "10",
      ],
      env,
    );
    const output = res.stdout + res.stderr;
    assert.equal(res.status, 0, output);
    assert.ok(requestAtUpdate, "marker must exist before server.updateSettings");
    assert.equal(requestAtUpdate.expectedResponsibleExecutable, path.resolve(launcherPath));
    assert.match(output, /prompt was requested for the T3-launched provider/);
    assert.match(output, /Opened System Settings > Privacy & Security > Accessibility/);
    assert.match(output, /ACP probe Success/);
    assert.deepEqual(readOpenLog(logPath), [
      ["x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"],
    ]);
    assert.equal(fs.existsSync(paths.requestPath), false);
    assert.deepEqual(listClaimFiles(stateDir), []);
    assert.equal(fs.existsSync(paths.resultPath), true, "result snapshot must be preserved for doctor");
    assert.equal(JSON.parse(fs.readFileSync(paths.resultPath, "utf8")).nonce, requestAtUpdate.nonce);
    assert.ok(readStubLog(stub.logPath).some((entry) => entry.event === "revoke"));
  },
);

test(
  "rpc mode in a TTY reports a trusted Accessibility acknowledgement without opening Settings",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    let ctxRef = null;
    const ctx = await setupRpcEnv(t, {
      withLauncher: true,
      probeDelayMs: 50,
      onUpdateSettings: (msg) => {
        if (!ctxRef) return;
        const inst = msg.payload?.providerInstanceMutation?.instance;
        if (!inst || inst.enabled !== true) return;
        const paths = accessibilityPaths(ctxRef.stateDir);
        if (!fs.existsSync(paths.requestPath)) return;
        const request = JSON.parse(fs.readFileSync(paths.requestPath, "utf8"));
        fs.unlinkSync(paths.requestPath);
        writeAckResult(ctxRef.stateDir, request.nonce, {
          stage: "complete",
          trusted: true,
          promptRequested: false,
        });
      },
    });
    ctxRef = ctx;
    const { openPath, logPath } = makeFakeOpen(ctx.home);
    const env = { ...ctx.env, GEMINI_TASK_ACP_OPEN_BIN: openPath };
    const res = await runNodeTtyAsync(
      SETUP_SCRIPT,
      [
        "--mode",
        "rpc",
        "--base-dir",
        ctx.baseDir,
        "--port",
        String(ctx.port),
        "--command-path",
        COMMAND_PATH,
        "--timeout",
        "10",
      ],
      env,
    );
    const output = res.stdout + res.stderr;
    assert.equal(res.status, 0, output);
    assert.match(output, /granted for the T3-launched provider/);
    assert.match(output, /ACP probe Success/);
    assert.deepEqual(readOpenLog(logPath), []);
  },
);

test(
  "rpc mode in a TTY bounds the Accessibility acknowledgement wait and leaves the marker for its TTL",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    const ctx = await setupRpcEnv(t, { withLauncher: true, probeDelayMs: 50 });
    const started = Date.now();
    const res = await runNodeTtyAsync(
      SETUP_SCRIPT,
      [
        "--mode",
        "rpc",
        "--base-dir",
        ctx.baseDir,
        "--port",
        String(ctx.port),
        "--command-path",
        COMMAND_PATH,
        "--timeout",
        "10",
      ],
      ctx.env,
    );
    const elapsed = Date.now() - started;
    const output = res.stdout + res.stderr;
    assert.equal(res.status, 0, output);
    assert.ok(elapsed >= 4800, `expected bounded ~5s acknowledgement wait, elapsed=${elapsed}ms`);
    assert.match(output, /not acknowledged within 5s/);
    assert.match(output, /ACP probe Success/);
    const paths = accessibilityPaths(ctx.stateDir);
    assert.equal(fs.existsSync(paths.requestPath), true, "unclaimed marker must remain for its TTL");
  },
);

test("resolveProviderStateDirectory follows the provider environment, not the terminal", () => {
  const home = "/Users/example";
  const providerDir = "/Users/example/custom-state";
  const terminalDir = "/Users/example/terminal-state";
  const instance = (environment) => ({ environment });

  // Provider env override wins over a differing terminal value.
  let res = accessibilityModule.resolveProviderStateDirectory(
    instance([{ name: "GEMINI_TASK_ACP_STATE_DIR", value: providerDir }]),
    { HOME: home, GEMINI_TASK_ACP_STATE_DIR: terminalDir },
  );
  assert.equal(res.stateDir, providerDir);
  assert.equal(res.source, "provider-env");
  assert.deepEqual(res.warnings, []);

  // Terminal-only override is ignored in favor of the provider default; warn without values.
  res = accessibilityModule.resolveProviderStateDirectory(instance([]), {
    HOME: home,
    GEMINI_TASK_ACP_STATE_DIR: terminalDir,
  });
  assert.equal(res.stateDir, path.join(home, ".config", "gemini-task-acp"));
  assert.equal(res.source, "provider-home");
  assert.equal(res.warnings.length, 1);
  assert.doesNotMatch(res.warnings[0], /terminal-state|custom-state|Users/);

  // Provider HOME determines the default state directory.
  res = accessibilityModule.resolveProviderStateDirectory(
    instance([{ name: "HOME", value: "/Users/other" }]),
    { HOME: home },
  );
  assert.equal(res.stateDir, path.join("/Users/other", ".config", "gemini-task-acp"));

  // Terminal override equal to the default is not a mismatch.
  res = accessibilityModule.resolveProviderStateDirectory(instance([]), {
    HOME: home,
    GEMINI_TASK_ACP_STATE_DIR: path.join(home, ".config", "gemini-task-acp"),
  });
  assert.deepEqual(res.warnings, []);

  // Relative or ~ provider state directories are skipped with a warning.
  for (const value of ["relative/state", "~/state"]) {
    res = accessibilityModule.resolveProviderStateDirectory(
      instance([{ name: "GEMINI_TASK_ACP_STATE_DIR", value }]),
      { HOME: home },
    );
    assert.equal(res.stateDir, null, `provider value ${value} must be skipped`);
    assert.equal(res.warnings.length, 1);
  }

  // Empty provider value behaves as unset.
  res = accessibilityModule.resolveProviderStateDirectory(
    instance([{ name: "GEMINI_TASK_ACP_STATE_DIR", value: "  " }]),
    { HOME: home },
  );
  assert.equal(res.stateDir, path.join(home, ".config", "gemini-task-acp"));
});

function existingGeminiWithEnvironment(environment) {
  return {
    driver: "acpRegistry",
    displayName: "Gemini",
    enabled: true,
    config: { agentId: "gemini-task-acp", source: "local", commandPath: STUB_COMMAND_PATH },
    environment,
  };
}

test(
  "file mode in a TTY uses the provider environment state directory over the terminal override",
  async (t) => {
    const home = makeTmp(t);
    const baseDir = path.join(home, ".t3");
    const providerDir = path.join(home, "provider-state");
    const terminalDir = path.join(home, "terminal-state");
    makeFakeLauncher(baseDir);
    writeJson(settingsPathFor(baseDir), {
      providerInstances: {
        gemini: existingGeminiWithEnvironment([
          { name: "GEMINI_TASK_ACP_STATE_DIR", value: providerDir, sensitive: false },
        ]),
      },
    });
    const port = await getClosedPort();
    const env = minimalEnv(home, null, { GEMINI_TASK_ACP_STATE_DIR: terminalDir });

    const res = runNodeTty(
      SETUP_SCRIPT,
      ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
      env,
    );
    const output = res.stdout + res.stderr;
    assert.equal(res.status, 0, output);
    const request = JSON.parse(fs.readFileSync(accessibilityPaths(providerDir).requestPath, "utf8"));
    assert.match(request.nonce, /^[0-9a-f]{48}$/);
    assert.equal(fs.existsSync(path.join(terminalDir, "accessibility-prompt-request.json")), false);
    assert.doesNotMatch(output, /GEMINI_TASK_ACP_STATE_DIR in this terminal is ignored/);
  },
);

test(
  "file mode in a TTY ignores a terminal-only GEMINI_TASK_ACP_STATE_DIR and warns",
  async (t) => {
    const home = makeTmp(t);
    const baseDir = path.join(home, ".t3");
    const terminalDir = path.join(home, "terminal-state");
    makeFakeLauncher(baseDir);
    const port = await getClosedPort();
    const env = minimalEnv(home, null, { GEMINI_TASK_ACP_STATE_DIR: terminalDir });

    const res = runNodeTty(
      SETUP_SCRIPT,
      ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
      env,
    );
    const output = res.stdout + res.stderr;
    assert.equal(res.status, 0, output);
    const defaultPaths = accessibilityPaths(path.join(home, ".config", "gemini-task-acp"));
    assert.equal(
      fs.existsSync(defaultPaths.requestPath),
      true,
      "marker must go to the provider default state directory",
    );
    assert.equal(fs.existsSync(path.join(terminalDir, "accessibility-prompt-request.json")), false);
    assert.match(output, /GEMINI_TASK_ACP_STATE_DIR in this terminal is ignored/);
    assert.doesNotMatch(output, /terminal-state/);
  },
);

test(
  "file mode in a TTY uses the provider environment HOME for the default state directory",
  async (t) => {
    const home = makeTmp(t);
    const baseDir = path.join(home, ".t3");
    const providerHome = path.join(home, "provider-home");
    makeFakeLauncher(baseDir);
    writeJson(settingsPathFor(baseDir), {
      providerInstances: {
        gemini: existingGeminiWithEnvironment([
          { name: "HOME", value: providerHome, sensitive: false },
        ]),
      },
    });
    const port = await getClosedPort();

    const res = runNodeTty(
      SETUP_SCRIPT,
      ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
      minimalEnv(home),
    );
    const output = res.stdout + res.stderr;
    assert.equal(res.status, 0, output);
    const providerPaths = accessibilityPaths(path.join(providerHome, ".config", "gemini-task-acp"));
    assert.equal(fs.existsSync(providerPaths.requestPath), true);
    assert.equal(
      fs.existsSync(path.join(home, ".config", "gemini-task-acp", "accessibility-prompt-request.json")),
      false,
    );
  },
);

test(
  "file mode in a TTY skips the marker for a relative provider GEMINI_TASK_ACP_STATE_DIR",
  async (t) => {
    const home = makeTmp(t);
    const baseDir = path.join(home, ".t3");
    makeFakeLauncher(baseDir);
    writeJson(settingsPathFor(baseDir), {
      providerInstances: {
        gemini: existingGeminiWithEnvironment([
          { name: "GEMINI_TASK_ACP_STATE_DIR", value: "relative/state", sensitive: false },
        ]),
      },
    });
    const port = await getClosedPort();

    const res = runNodeTty(
      SETUP_SCRIPT,
      ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
      minimalEnv(home),
    );
    const output = res.stdout + res.stderr;
    assert.equal(res.status, 0, output);
    assert.match(output, /must be an absolute path/);
    assert.match(output, /no automatic request was delivered/);
    assert.equal(
      fs.existsSync(path.join(home, ".config", "gemini-task-acp", "accessibility-prompt-request.json")),
      false,
    );
  },
);

test(
  "rpc mode waits for the probe before the bounded Accessibility acknowledgement wait",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    let ctxRef = null;
    const ctx = await setupRpcEnv(t, {
      withLauncher: true,
      probeDelayMs: 5500,
      onUpdateSettings: (msg) => {
        if (!ctxRef) return;
        const inst = msg.payload?.providerInstanceMutation?.instance;
        if (!inst || inst.enabled !== true) return;
        const paths = accessibilityPaths(ctxRef.stateDir);
        if (!fs.existsSync(paths.requestPath)) return;
        const request = JSON.parse(fs.readFileSync(paths.requestPath, "utf8"));
        fs.unlinkSync(paths.requestPath);
        writeAckResult(ctxRef.stateDir, request.nonce, {
          stage: "complete",
          trusted: false,
          promptRequested: true,
        });
      },
    });
    ctxRef = ctx;
    const { openPath } = makeFakeOpen(ctx.home);
    const env = { ...ctx.env, GEMINI_TASK_ACP_OPEN_BIN: openPath };
    const started = Date.now();
    const res = await runNodeTtyAsync(
      SETUP_SCRIPT,
      [
        "--mode",
        "rpc",
        "--base-dir",
        ctx.baseDir,
        "--port",
        String(ctx.port),
        "--command-path",
        COMMAND_PATH,
        "--timeout",
        "15",
      ],
      env,
    );
    const elapsed = Date.now() - started;
    const output = res.stdout + res.stderr;
    assert.equal(res.status, 0, output);
    assert.ok(elapsed >= 5400, `expected probe delay before ack, elapsed=${elapsed}ms`);
    assert.match(output, /prompt was requested for the T3-launched provider/);
    assert.doesNotMatch(output, /not acknowledged within/);
  },
);

test(
  "rpc mode prints an available Accessibility acknowledgement before rethrowing a probe failure",
  { skip: RPC_SKIP, timeout: 45000 },
  async (t) => {
    let ctxRef = null;
    const ctx = await setupRpcEnv(t, {
      withLauncher: true,
      suppressEnableProbe: true,
      onUpdateSettings: (msg) => {
        if (!ctxRef) return;
        const inst = msg.payload?.providerInstanceMutation?.instance;
        if (!inst || inst.enabled !== true) return;
        const paths = accessibilityPaths(ctxRef.stateDir);
        if (!fs.existsSync(paths.requestPath)) return;
        const request = JSON.parse(fs.readFileSync(paths.requestPath, "utf8"));
        fs.unlinkSync(paths.requestPath);
        writeAckResult(ctxRef.stateDir, request.nonce, {
          stage: "complete",
          trusted: false,
          promptRequested: true,
        });
      },
    });
    ctxRef = ctx;
    const { openPath } = makeFakeOpen(ctx.home);
    const env = { ...ctx.env, GEMINI_TASK_ACP_OPEN_BIN: openPath };
    const res = await runNodeTtyAsync(
      SETUP_SCRIPT,
      [],
      withStubCmd({ ...env, T3CODE_HOME: ctx.baseDir, T3_PORT: String(ctx.port) }),
      40000,
    );
    const output = res.stdout + res.stderr;
    assert.equal(res.status, 1, output);
    assert.match(output, /ACP probe did not report Success/);
    assert.match(output, /prompt was requested for the T3-launched provider/);
    const log = readStubLog(ctx.stub.logPath);
    assert.ok(log.some((entry) => entry.event === "revoke" && entry.id === ctx.stub.sessionId));
  },
);

test(
  "rpc mode revokes the temporary auth session before waiting for the probe",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    let ctxRef = null;
    let revokeAtProbe = null;
    const ctx = await setupRpcEnv(t, {
      withLauncher: true,
      probeDelayMs: 1500,
      onProbeWrite: () => {
        if (!ctxRef) return;
        const log = readStubLog(ctxRef.stub.logPath);
        revokeAtProbe = log.some(
          (entry) => entry.event === "revoke" && entry.id === ctxRef.stub.sessionId,
        );
      },
    });
    ctxRef = ctx;
    const res = await runNodeTtyAsync(
      SETUP_SCRIPT,
      [
        "--mode",
        "rpc",
        "--base-dir",
        ctx.baseDir,
        "--port",
        String(ctx.port),
        "--command-path",
        COMMAND_PATH,
        "--timeout",
        "10",
      ],
      ctx.env,
    );
    assert.equal(res.status, 0, res.stdout + res.stderr);
    assert.equal(revokeAtProbe, true, "temporary auth session must be revoked before the probe wait");
  },
);

function runTtyWithSigintWhenFileExists(script, args, env, triggerPath, timeout = 30000) {
  if (script === SETUP_SCRIPT && !env.__TEST_RAW_ARGS && args.some((a) => a === "--base-dir" || a === "--port" || a === "--mode" || a === "--timeout" || a === "--command-path")) {
    ({ args, env } = setupEnvAndArgs(args, env));
  }
  const py = `
import json, os, pty, select, signal, sys, time
trigger = sys.argv[1]
cmd = sys.argv[2:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(cmd[0], cmd)
out = b""
sent = False
deadline = time.time() + 25
status = None
while time.time() < deadline:
    if not sent and os.path.exists(trigger):
        try:
            os.kill(pid, signal.SIGINT)
            sent = True
        except OSError:
            pass
    r, _, _ = select.select([fd], [], [], 0.05)
    if r:
        try:
            chunk = os.read(fd, 4096)
        except OSError:
            chunk = b""
        if chunk:
            out += chunk
    done, st = os.waitpid(pid, os.WNOHANG)
    if done:
        status = st
        break
if status is None:
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass
    _, status = os.waitpid(pid, 0)
while True:
    r, _, _ = select.select([fd], [], [], 0.05)
    if not r:
        break
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    out += chunk
sys.stdout.write(json.dumps({"status": os.waitstatus_to_exitcode(status), "output": out.decode("utf-8", "replace")}))
`;
  return new Promise((resolve, reject) => {
    const child = spawn(
      "/usr/bin/python3",
      ["-c", py, triggerPath, process.execPath, script, ...args],
      { env, stdio: ["ignore", "pipe", "pipe"] },
    );
    let stdout = "";
    let stderr = "";
    let settled = false;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      child.kill("SIGKILL");
      reject(new Error(`pty child timed out after ${timeout}ms`));
    }, timeout);
    child.stdout.setEncoding("utf8");
    child.stderr.setEncoding("utf8");
    child.stdout.on("data", (chunk) => {
      stdout += chunk;
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk;
    });
    child.on("error", (err) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      reject(err);
    });
    child.on("close", (status, signal) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try {
        const parsed = JSON.parse(stdout);
        resolve({ status: parsed.status, signal, output: parsed.output, stderr });
      } catch (err) {
        reject(new Error(`unexpected pty helper output: ${stdout} ${stderr}`));
      }
    });
  });
}

test(
  "SIGINT in a TTY removes only the unclaimed Accessibility marker and still revokes the temp session",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    const ctx = await setupRpcEnv(t, { withLauncher: true, delayResponseMs: 20000 });
    const paths = accessibilityPaths(ctx.stateDir);
    const triggerPath = path.join(ctx.home, "sigint-trigger");
    const resultPromise = runTtyWithSigintWhenFileExists(
      SETUP_SCRIPT,
      [
        "--mode",
        "rpc",
        "--base-dir",
        ctx.baseDir,
        "--port",
        String(ctx.port),
        "--command-path",
        COMMAND_PATH,
        "--timeout",
        "10",
      ],
      ctx.env,
      triggerPath,
    );

    const deadline = Date.now() + 8000;
    while (Date.now() < deadline && !fs.existsSync(paths.requestPath)) {
      await new Promise((resolve) => setTimeout(resolve, 25));
    }
    assert.equal(fs.existsSync(paths.requestPath), true, "expected the Accessibility marker before SIGINT");
    fs.writeFileSync(triggerPath, "1", "utf8");

    const res = await resultPromise;
    assert.equal(res.status, 130, res.output);
    assert.equal(fs.existsSync(paths.requestPath), false, "unclaimed marker must be cleaned on SIGINT");
    const log = readStubLog(ctx.stub.logPath);
    assert.ok(
      log.some((entry) => entry.event === "revoke" && entry.id === ctx.stub.sessionId),
      `expected revoke on SIGINT, log=${JSON.stringify(log)}`,
    );
    assert.ok(!res.output.includes(ctx.stub.token));
  },
);

test("request lifecycle ignores old nonces and cleans only own unclaimed markers", async (t) => {
  const home = makeTmp(t);
  const stateDir = path.join(home, "state");
  const paths = accessibilityPaths(stateDir);
  const launcher = "/Users/example/.t3/runtime/launcher/t3";
  const first = accessibilityModule.createRequest({
    stateDir,
    expectedResponsibleExecutable: launcher,
    nonce: "a".repeat(48),
  });
  assert.equal(fs.statSync(paths.requestPath).mode & 0o777, 0o600);
  assert.equal(fs.statSync(stateDir).mode & 0o077, 0);

  assert.equal(accessibilityModule.cleanupOwnRequest({ stateDir, nonce: "b".repeat(48) }), false);
  assert.equal(fs.existsSync(paths.requestPath), true);

  const second = accessibilityModule.createRequest({
    stateDir,
    expectedResponsibleExecutable: launcher,
    nonce: "c".repeat(48),
  });
  writeAckResult(stateDir, first.nonce, {
    stage: "complete",
    trusted: true,
    promptRequested: false,
  });
  const ignored = await accessibilityModule.waitForAck({
    stateDir,
    nonce: second.nonce,
    timeoutMs: 120,
    pollIntervalMs: 20,
  });
  assert.equal(ignored.stage, "timeout");

  writeAckResult(stateDir, second.nonce, {
    stage: "claimed",
    trusted: false,
    promptRequested: false,
  });
  const claimed = await accessibilityModule.waitForAck({
    stateDir,
    nonce: second.nonce,
    timeoutMs: 120,
    pollIntervalMs: 20,
  });
  assert.equal(claimed.stage, "claimed");

  writeAckResult(stateDir, second.nonce, {
    stage: "complete",
    trusted: false,
    promptRequested: true,
  });
  const complete = await accessibilityModule.waitForAck({
    stateDir,
    nonce: second.nonce,
    timeoutMs: 120,
    pollIntervalMs: 20,
  });
  assert.deepEqual(
    {
      stage: complete.stage,
      trusted: complete.trusted,
      promptRequested: complete.promptRequested,
    },
    { stage: "complete", trusted: false, promptRequested: true },
  );

  accessibilityModule.cleanupAckFiles({ stateDir, nonce: first.nonce });
  assert.equal(fs.existsSync(paths.resultPath), true, "nonce mismatch must not delete result");
  accessibilityModule.cleanupAckFiles({ stateDir, nonce: second.nonce });
  assert.equal(fs.existsSync(paths.resultPath), false);

  assert.equal(accessibilityModule.cleanupOwnRequest({ stateDir, nonce: second.nonce }), true);
  assert.equal(fs.existsSync(paths.requestPath), false);

  const [a, b] = await Promise.all([
    Promise.resolve().then(() =>
      accessibilityModule.createRequest({
        stateDir,
        expectedResponsibleExecutable: launcher,
        nonce: "d".repeat(48),
      }),
    ),
    Promise.resolve().then(() =>
      accessibilityModule.createRequest({
        stateDir,
        expectedResponsibleExecutable: launcher,
        nonce: "e".repeat(48),
      }),
    ),
  ]);
  const onDisk = JSON.parse(fs.readFileSync(paths.requestPath, "utf8"));
  assert.ok([a.nonce, b.nonce].includes(onDisk.nonce));
  assert.equal(onDisk.expectedResponsibleExecutable, launcher);
});

test("launcher signature summary reports identifier/team/ad-hoc without authority names", (t) => {
  const adhoc = accessibilityModule.parseCodesignOutput(
    [
      "Executable=/Users/x/.t3/runtime/launcher/t3",
      "Identifier=t3-5555aaaa",
      "Signature=adhoc",
      "TeamIdentifier=not set",
      "Authority=Apple Development: Jane Doe (TEAMID1234)",
      "CDHash=9f49160a1234567890abcdef",
    ].join("\n"),
  );
  assert.equal(adhoc.signature, "adhoc");
  assert.equal(adhoc.identifier, "t3-5555aaaa");
  assert.equal(adhoc.teamIdentifier, null);
  assert.equal(adhoc.cdhash, "9f49160a1234567890abcdef");
  const formattedAdhoc = accessibilityModule.formatLauncherSignature({
    path: "/x/t3",
    exists: true,
    executable: true,
    ...adhoc,
  });
  assert.match(formattedAdhoc, /signature: ad-hoc/);
  assert.match(formattedAdhoc, /identifier: t3-5555aaaa/);
  assert.match(formattedAdhoc, /cdhash: 9f49160a12345678/);
  assert.doesNotMatch(formattedAdhoc, /Jane Doe|Apple Development/);

  const signed = accessibilityModule.parseCodesignOutput(
    [
      "Identifier=dev.local.t3-custom",
      "Signature=0x10000",
      "TeamIdentifier=ARK85ZXQ4Z",
      "Authority=Developer ID Application: Example Corp (ARK85ZXQ4Z)",
      "CDHash=abcdef0123456789",
    ].join("\n"),
  );
  assert.equal(signed.signature, "signed");
  assert.equal(signed.teamIdentifier, "ARK85ZXQ4Z");
  const formattedSigned = accessibilityModule.formatLauncherSignature({
    path: "/x/t3",
    exists: true,
    executable: true,
    ...signed,
  });
  assert.match(formattedSigned, /signature: signed \(team ARK85ZXQ4Z\)/);
  assert.doesNotMatch(formattedSigned, /Example Corp|Developer ID Application/);

  const tmp = makeTmp(t);
  const launcherPath = path.join(tmp, "t3");
  fs.writeFileSync(launcherPath, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
  const inspected = accessibilityModule.inspectLauncherSignature(launcherPath, {
    spawn: () => ({
      status: 0,
      stdout: "",
      stderr: "Identifier=t3-abc\nSignature=adhoc\nTeamIdentifier=not set\nCDHash=1234\n",
    }),
  });
  assert.equal(inspected.signature, "adhoc");
  assert.equal(inspected.identifier, "t3-abc");
});

test("auto-open Settings runs only for promptRequested:true + trusted:false in a TTY", async () => {
  assert.equal(
    accessibilityModule.shouldAutoOpenSettings({
      stage: "complete",
      trusted: false,
      promptRequested: true,
    }),
    true,
  );
  assert.equal(
    accessibilityModule.shouldAutoOpenSettings({
      stage: "complete",
      trusted: true,
      promptRequested: true,
    }),
    false,
  );
  assert.equal(
    accessibilityModule.shouldAutoOpenSettings({
      stage: "complete",
      trusted: false,
      promptRequested: false,
    }),
    false,
  );
  assert.equal(
    accessibilityModule.shouldAutoOpenSettings({
      stage: "claimed",
      trusted: false,
      promptRequested: false,
    }),
    false,
  );

  const calls = [];
  const execFileImpl = (bin, args, opts, cb) => {
    calls.push({ bin, args });
    cb(null, "", "");
  };
  const nonTty = await accessibilityModule.openAccessibilitySettings({
    interactive: false,
    execFileImpl,
  });
  assert.equal(nonTty.opened, false);
  assert.equal(calls.length, 0);

  const opened = await accessibilityModule.openAccessibilitySettings({
    interactive: true,
    execFileImpl,
  });
  assert.equal(opened.opened, true);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].bin, "/usr/bin/open");
  assert.deepEqual(calls[0].args, [
    "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
  ]);

  const failure = await accessibilityModule.openAccessibilitySettings({
    interactive: true,
    execFileImpl: (bin, args, opts, cb) => cb(new Error("open failed")),
  });
  assert.equal(failure.opened, false);
  assert.equal(failure.reason, "open-failed");

  const lines = [];
  await accessibilityModule.printAccessibilityResult({
    launcherPath: "/x/.t3/runtime/launcher/t3",
    signature: {
      path: "/x/.t3/runtime/launcher/t3",
      exists: true,
      executable: true,
      signature: "adhoc",
      identifier: "t3-abc",
      teamIdentifier: null,
      cdhash: "9f49160a12345678",
    },
    result: { stage: "complete", trusted: false, promptRequested: true },
    interactive: true,
    print: (line) => lines.push(line),
    openSettings: async () => ({ opened: false, reason: "open-failed" }),
  });
  const text = lines.join("\n");
  assert.match(text, /prompt was requested/);
  assert.match(text, /Could not open System Settings automatically/);
  assert.match(text, /System Settings > Privacy & Security > Accessibility/);
  assert.match(text, /ad-hoc signed/);
});

// ---------------------------------------------------------------------------
// Keychain authorization flow & doctor binary precedence
// ---------------------------------------------------------------------------

const settingsFileModule = require(
  path.join(REPO_ROOT, "packaging", "npm", "bin", "settings-file.js"),
);
const setupModule = require(
  path.join(REPO_ROOT, "packaging", "npm", "bin", "setup-t3.js"),
);

function makeCombinedBinStub(dir, { report, keychainExitCode = 0, keychainReport = null, keychainRaw = null, logPath = null, delayMs = 0 }) {
  const stubPath = path.join(dir, "combined-stub");
  const script = `#!${process.execPath}
const fs = require("fs");
const args = process.argv.slice(2);
${logPath ? `fs.appendFileSync(${JSON.stringify(logPath)}, JSON.stringify({ args, keychainInteraction: process.env.GEMINI_TASK_ACP_KEYCHAIN_INTERACTION === undefined ? null : process.env.GEMINI_TASK_ACP_KEYCHAIN_INTERACTION }) + "\\n");` : ""}
if (args[0] === "authorize-keychain") {
  const finish = () => {
    ${keychainRaw !== null ? `process.stdout.write(${JSON.stringify(keychainRaw)});` : `process.stdout.write(${JSON.stringify(JSON.stringify(keychainReport) + "\n")});`}
    process.exit(${keychainExitCode});
  };
  if (${delayMs} > 0) setTimeout(finish, ${delayMs});
  else finish();
  return;
}
process.stdout.write(${JSON.stringify(JSON.stringify(report) + "\n")});
process.exit(0);
`;
  fs.writeFileSync(stubPath, script, { mode: 0o755 });
  fs.chmodSync(stubPath, 0o755);
  return stubPath;
}

test("--help omits hidden authorize-keychain, --no-keychain, and doctor --check-decrypt", (t) => {
  const home = makeTmp(t);
  const res = runNode(SETUP_SCRIPT, ["--help"], minimalEnv(home));
  assert.equal(res.status, 0, res.stderr);
  assert.doesNotMatch(res.stdout, /--no-keychain/);
  assert.doesNotMatch(res.stdout, /authorize-keychain/);
  assert.match(res.stdout, /requests Keychain access/);
  assert.doesNotMatch(res.stdout, /doctor --check-decrypt/);
});

test("resolveDoctorCandidates prioritizes GEMINI_TASK_ACP_BIN > local non-npx commandPath > vendor", (t) => {
  const tmp = makeTmp(t);
  const localBin = path.join(tmp, "local", "gemini-task-acp");
  fs.mkdirSync(path.dirname(localBin), { recursive: true });
  fs.writeFileSync(localBin, "#!/bin/sh\nexit 0\n", { mode: 0o755 });

  const overrideBin = path.join(tmp, "override", "gemini-task-acp");
  fs.mkdirSync(path.dirname(overrideBin), { recursive: true });
  fs.writeFileSync(overrideBin, "#!/bin/sh\nexit 0\n", { mode: 0o755 });

  // 1. GEMINI_TASK_ACP_BIN override wins when usable.
  assert.deepEqual(
    setupModule.resolveDoctorCandidates({ commandPath: localBin }, localBin, { GEMINI_TASK_ACP_BIN: overrideBin }),
    [overrideBin],
  );
  // 2. Non-existent override stays empty (hermetic tests).
  assert.deepEqual(
    setupModule.resolveDoctorCandidates({ commandPath: localBin }, localBin, { GEMINI_TASK_ACP_BIN: "/nonexistent/bin" }),
    [],
  );
  // 3. Local non-npx commandPath comes first even when opts.commandPath was null.
  const resolved = setupModule.resolveDoctorCandidates({ commandPath: null }, localBin, {});
  assert.equal(resolved[0], localBin);
  // 4. npx cache path is excluded.
  const npxCacheBin = path.join(tmp, "_npx", "12345", "gemini-task-acp");
  fs.mkdirSync(path.dirname(npxCacheBin), { recursive: true });
  fs.writeFileSync(npxCacheBin, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
  const npxResolved = setupModule.resolveDoctorCandidates({ commandPath: null }, npxCacheBin, {});
  assert.ok(!npxResolved.includes(npxCacheBin));
});

test("TTY file mode invokes authorize-keychain --json with normal env when store is readable and keychain not authorized", async (t) => {
  const tmp = makeTmp(t);
  const baseDir = path.join(tmp, ".t3");
  const port = await getClosedPort();
  const logPath = path.join(tmp, "combined.log");
  const stub = makeCombinedBinStub(tmp, {
    logPath,
    report: {
      ok: true,
      ready: true,
      accessibilityTrusted: true,
      geminiInstalled: true,
      geminiRunning: true,
      mainWindow: true,
      taskMode: true,
      geminiSignedIn: true,
      storeReadable: true,
      keychain: { state: "needs-authorization" },
    },
    keychainExitCode: 0,
    keychainReport: {
      keychainAuthorized: true,
      decryptVerified: true,
      keystoreState: "authorized",
    },
  });

  const res = runNodeTty(
    SETUP_SCRIPT,
    ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
    minimalEnv(tmp, null, { GEMINI_TASK_ACP_BIN: stub }),
  );
  assert.equal(res.status, 0, res.stdout + res.stderr);
  assert.match(res.stdout, /Quick readiness check:/);
  assert.doesNotMatch(res.stdout, /Quick readiness check \(read-only\):/);
  assert.match(res.stdout, /\[ok\] Keychain: authorized \(decrypt verified\)/);
  const calls = fs.readFileSync(logPath, "utf8").trim().split("\n").map((l) => JSON.parse(l));
  assert.deepEqual(calls, [
    { args: ["doctor", "--json"], keychainInteraction: "0" },
    { args: ["authorize-keychain", "--json"], keychainInteraction: null },
  ]);
});

test("TTY file mode skips authorize-keychain when already authorized, CI, or storeReadable is false", async (t) => {
  const tmp = makeTmp(t);
  const baseDir = path.join(tmp, ".t3");
  const port = await getClosedPort();

  // Already authorized
  const logAuth = path.join(tmp, "auth.log");
  const stubAuth = makeCombinedBinStub(tmp, {
    logPath: logAuth,
    report: { ready: true, storeReadable: true, keychain: { state: "authorized" } },
    keychainReport: { keychainAuthorized: true, decryptVerified: true, keystoreState: "authorized" },
  });
  const resAuth = runNodeTty(
    SETUP_SCRIPT,
    ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
    minimalEnv(tmp, null, { GEMINI_TASK_ACP_BIN: stubAuth }),
  );
  assert.equal(resAuth.status, 0, resAuth.stdout + resAuth.stderr);
  assert.match(resAuth.stdout, /\[ok\] Keychain: already authorized/);
  assert.equal(fs.readFileSync(logAuth, "utf8").trim().split("\n").length, 1);

  // CI=true
  makeFakeLauncher(baseDir);
  const logCi = path.join(tmp, "ci.log");
  const stubCi = makeCombinedBinStub(tmp, {
    logPath: logCi,
    report: { ready: true, storeReadable: true, keychain: { state: "unknown" } },
  });
  const resCi = runNodeTty(
    SETUP_SCRIPT,
    ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
    minimalEnv(tmp, null, { GEMINI_TASK_ACP_BIN: stubCi, CI: "true" }),
  );
  assert.equal(resCi.status, 0, resCi.stdout + resCi.stderr);
  assert.match(resCi.stdout, /not prompted in CI/);
  assert.equal(fs.readFileSync(logCi, "utf8").trim().split("\n").length, 1);
  assert.equal(
    fs.existsSync(path.join(tmp, ".config", "gemini-task-acp", "accessibility-prompt-request.json")),
    false,
    "CI=true with a pseudo-TTY must not write the Accessibility request marker",
  );

  // storeReadable: false
  const logStore = path.join(tmp, "store.log");
  const stubStore = makeCombinedBinStub(tmp, {
    logPath: logStore,
    report: { ready: false, storeReadable: false, keychain: { state: "unknown" } },
  });
  const resStore = runNodeTty(
    SETUP_SCRIPT,
    ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
    minimalEnv(tmp, null, { GEMINI_TASK_ACP_BIN: stubStore }),
  );
  assert.equal(resStore.status, 0, resStore.stdout + resStore.stderr);
  assert.match(resStore.stdout, /skipped because ChatInfo2\.store is not readable/);
  assert.equal(fs.readFileSync(logStore, "utf8").trim().split("\n").length, 1);
});

test("runAuthorizeKeychain parses JSON on exit code 1 and reports timeout", async (t) => {
  const tmp = makeTmp(t);
  const deniedStub = makeCombinedBinStub(tmp, {
    report: { ready: true },
    keychainExitCode: 1,
    keychainReport: {
      keychainAuthorized: false,
      decryptVerified: false,
      keystoreState: "denied",
      error: "User denied access",
    },
  });
  const denied = await setupModule.runAuthorizeKeychain(deniedStub, {}, null, 5000);
  assert.equal(denied.timedOut, false);
  assert.equal(denied.keychainAuthorized, false);
  assert.equal(denied.error, "User denied access");

  const timeoutStub = makeCombinedBinStub(tmp, {
    report: { ready: true },
    delayMs: 5000,
    keychainReport: { keychainAuthorized: true, decryptVerified: true, keystoreState: "authorized" },
  });
  const timedOut = await setupModule.runAuthorizeKeychain(timeoutStub, {}, null, 150);
  assert.equal(timedOut.timedOut, true);
  assert.equal(timedOut.keychainAuthorized, false);
  assert.equal(timedOut.keystoreState, "timeout");
});

test("legacy setup t3 flags work only through the alias and preserve the selected instance", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, "legacy");
  const port = await getClosedPort();
  const env = minimalEnv(home);
  const args = ["--base-dir", baseDir, "--port", String(port), "--mode=file", "--timeout", "10",
    "--instance-id=custom", "--display-name", "Custom", "--command-path", STUB_COMMAND_PATH, "--no-check"];
  const res = runNode(WRAPPER_SCRIPT, ["setup", "t3", ...args], env);
  assert.equal(res.status, 0, res.stderr);
  const instances = readJson(settingsPathFor(baseDir)).providerInstances;
  assert.deepEqual(Object.keys(instances), ["custom"]);
  assert.equal(instances.custom.displayName, "Custom");
  assert.equal(instances.custom.config.commandPath, STUB_COMMAND_PATH);
  assert.doesNotMatch(res.stdout, /Quick readiness|Gemini Safe Storage/);
  assert.equal(runNode(WRAPPER_SCRIPT, ["setup", ...args], env).status, 2);
  for (const arg of ["--instance-id=-x", "--command-path=-x"]) {
    assert.equal(runNode(WRAPPER_SCRIPT, ["setup", "t3", arg, "--dry-run"], env).status, 2);
  }
  for (const id of ["__proto__", "constructor", "prototype", " ", "-h", "-x"]) {
    assert.equal(runNode(WRAPPER_SCRIPT, ["setup", "t3", "--instance-id", id, "--dry-run"], env).status, 2);
  }
});

test("legacy --no-restart updates an enabled instance without disable or probe", { skip: RPC_SKIP }, async (t) => {
  const ctx = await setupRpcEnv(t, {
    initialSettings: { providerInstances: { gemini: EXISTING_GEMINI } }, suppressEnableProbe: true,
  });
  const res = await runNodeAsync(WRAPPER_SCRIPT, ["setup", "t3", "--no-restart", "--no-check",
    "--base-dir", ctx.baseDir, "--port", String(ctx.port), "--command-path", STUB_COMMAND_PATH], ctx.env);
  assert.equal(res.status, 0, res.stderr);
  assert.deepEqual(ctx.mock.state.requests.map(r => r.payload.providerInstanceMutation.instance.enabled), [true]);
  assert.doesNotMatch(res.stdout, /probe Success/);
});

test("setup reports missing assistant history separately from failed decryption", () => {
  const report = { ready: false, accessibilityTrusted: true, geminiInstalled: true, geminiRunning: true,
    mainWindow: true, storeReadable: true, keychain: { state: "unauthorized" },
    hostAccessibility: { trusted: true, promptRequested: true, updatedAt: Math.floor(Date.now() / 1000) } };
  const summary = (error, decryptVerified = false) => setupModule.formatDoctorSummaryLines(report, {
    keychainResult: { keychainAuthorized: true, error, decryptVerified },
  }).join("\n");
  assert.match(summary("no assistant row"), /no assistant reply/);
  assert.doesNotMatch(summary("no assistant row"), /decryption failed/);
  assert.match(summary("invalid message"), /decryption failed/);
  assert.match(summary("invalid message"), /\[next\] Check Gemini.app sign-in/);
  assert.doesNotMatch(summary("invalid message"), /invalid message|\[ok\] Keychain/);
  assert.match(summary(null, true), /decrypt verified/);
  assert.doesNotMatch(summary(null, true), /Fix the item/);
});

test("setup summary separates the T3 host receipt from the terminal Accessibility check", () => {
  const now = Date.UTC(2026, 11, 27, 12, 0, 0);
  const nowSeconds = Math.floor(now / 1000);
  const baseReport = {
    ready: false,
    geminiInstalled: true,
    geminiVersion: "1.159.5.1849",
    geminiVersionCompatibility: "verified",
    geminiUILanguage: "en",
    geminiUILanguageSupport: "supported",
    geminiRunning: true,
    mainWindow: true,
    taskMode: true,
    geminiSignedIn: true,
    screenLocked: false,
    displayAsleep: false,
    storeReadable: true,
    keychain: { state: "authorized" },
  };
  const summarize = (hostAccessibility, accessibilityTrusted) =>
    setupModule
      .formatDoctorSummaryLines(
        { ...baseReport, accessibilityTrusted, hostAccessibility },
        { now },
      )
      .join("\n");

  const hostTrustedTerminalUntrusted = summarize(
    { trusted: true, promptRequested: true, updatedAt: nowSeconds - 30 },
    false,
  );
  assert.match(
    hostTrustedTerminalUntrusted,
    /\[ok\] Accessibility \(T3 host launcher\): granted for the T3-launched provider \(last recorded just now\)/,
  );
  assert.match(
    hostTrustedTerminalUntrusted,
    /\[!!\] Accessibility: not granted for this terminal\/shell process \(separate from the T3 launcher's grant\)/,
  );
  assert.doesNotMatch(hostTrustedTerminalUntrusted, /enable T3/i);
  assert.doesNotMatch(hostTrustedTerminalUntrusted, /Fix the item/);

  const hostUntrustedTerminalTrusted = summarize(
    { trusted: false, promptRequested: true, updatedAt: nowSeconds - 30 },
    true,
  );
  assert.match(
    hostUntrustedTerminalTrusted,
    /\[!!\] Accessibility \(T3 host launcher\): not granted for the T3-launched provider \(last recorded just now\)/,
  );
  assert.match(
    hostUntrustedTerminalTrusted,
    /\[ok\] Accessibility: granted for this terminal\/shell process \(separate from the T3 launcher's grant\)/,
  );
  assert.doesNotMatch(hostUntrustedTerminalTrusted, /enable T3/i);

  const noReceipt = summarize(null, false);
  assert.match(noReceipt, /\[next\] Accessibility \(T3 host launcher\): unconfirmed — no T3-launched provider receipt recorded yet/);
  assert.match(noReceipt, /\[!!\] Accessibility: not granted for this terminal\/shell process/);
  assert.doesNotMatch(noReceipt, /enable T3/i);

  const stale = summarize(
    { trusted: true, promptRequested: true, updatedAt: nowSeconds - 2 * 24 * 60 * 60 },
    true,
  );
  assert.match(
    stale,
    /\[warn\] Accessibility \(T3 host launcher\): last recorded as granted 2d ago \(stale\)/,
  );
  assert.doesNotMatch(stale, /\[ok\] Accessibility \(T3 host launcher\)/);
});

test("setup readiness summary does not recommend enabling T3 when the host receipt is trusted but the terminal is untrusted", async (t) => {
  const tmp = makeTmp(t);
  const baseDir = path.join(tmp, ".t3");
  const stateDir = path.join(tmp, ".config", "gemini-task-acp");
  const port = await getClosedPort();
  writeAckResult(stateDir, "c".repeat(48), {
    stage: "complete",
    trusted: true,
    promptRequested: false,
  });
  const doctorStub = makeDoctorStub(tmp, {
    report: {
      ok: false,
      ready: false,
      accessibilityTrusted: false,
      hostAccessibility: null,
      geminiInstalled: true,
      geminiVersion: "1.159.5.1849",
      geminiVersionCompatibility: "verified",
      geminiUILanguage: "en",
      geminiUILanguageSupport: "supported",
      geminiRunning: true,
      mainWindow: true,
      taskMode: true,
      geminiSignedIn: true,
      screenLocked: false,
      displayAsleep: false,
      storeReadable: true,
      keychain: { state: "authorized" },
    },
  });

  const res = runNode(
    SETUP_SCRIPT,
    ["--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
    minimalEnv(tmp, null, { GEMINI_TASK_ACP_BIN: doctorStub }),
  );
  assert.equal(res.status, 0, res.stdout + res.stderr);
  const summary = res.stdout.slice(res.stdout.indexOf("Quick readiness check"));
  assert.match(summary, /\[ok\] Accessibility \(T3 host launcher\): granted/);
  assert.match(summary, /\[!!\] Accessibility: not granted for this terminal\/shell process/);
  assert.doesNotMatch(summary, /enable T3/i);
  assert.doesNotMatch(summary, /Fix the item/);
});

test("setup readiness requires a fresh trusted host receipt even when terminal Accessibility is trusted", () => {
  const now = Date.UTC(2026, 11, 27, 12, 0, 0);
  const nowSeconds = Math.floor(now / 1000);
  const baseReport = {
    ready: true,
    accessibilityTrusted: true,
    geminiInstalled: true,
    geminiRunning: true,
    mainWindow: true,
    taskMode: true,
    geminiSignedIn: true,
    screenLocked: false,
    displayAsleep: false,
    storeReadable: true,
    geminiUILanguageSupport: "supported",
    keychain: { state: "authorized" },
  };
  const summarize = (hostAccessibility) =>
    setupModule
      .formatDoctorSummaryLines(
        { ...baseReport, hostAccessibility },
        { now, keychainResult: { keychainAuthorized: true, decryptVerified: true } },
      )
      .join("\n");

  const cases = [
    ["missing", null],
    ["unconfirmed", { trusted: true, promptRequested: true }],
    ["stale", { trusted: true, promptRequested: true, updatedAt: nowSeconds - 2 * 24 * 60 * 60 }],
  ];
  for (const [label, receipt] of cases) {
    const summary = summarize(receipt);
    assert.match(
      summary,
      /\[ok\] Accessibility: granted for this terminal\/shell process/,
      `${label}: terminal AX is still reported as granted`,
    );
    assert.doesNotMatch(
      summary,
      /\[ok\] Accessibility \(T3 host launcher\)/,
      `${label}: host receipt must not be reported as confirmed`,
    );
    assert.match(
      summary,
      /\[next\] Fix the item\(s\) above/,
      `${label}: provider readiness must stay unconfirmed`,
    );
  }

  const freshTrusted = summarize({
    trusted: true,
    promptRequested: true,
    updatedAt: nowSeconds - 30,
  });
  assert.match(freshTrusted, /\[ok\] Accessibility \(T3 host launcher\): granted/);
  assert.doesNotMatch(freshTrusted, /\[next\] Fix the item\(s\) above/);
});

test("non-interactive file mode drops enable-T3 advice only for a fresh trusted host receipt", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const stateDir = path.join(home, ".config", "gemini-task-acp");
  const { resultPath } = accessibilityPaths(stateDir);
  makeFakeLauncher(baseDir);
  fs.mkdirSync(stateDir, { recursive: true, mode: 0o700 });
  fs.chmodSync(stateDir, 0o700);
  const port = await getClosedPort();
  const env = minimalEnv(home);
  const args = [
    "--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH,
  ];

  writeAckResult(stateDir, "a".repeat(48), {
    stage: "complete",
    trusted: true,
    promptRequested: false,
  });
  const fresh = runNode(SETUP_SCRIPT, args, env);
  const freshOutput = fresh.stdout + fresh.stderr;
  assert.equal(fresh.status, 0, freshOutput);
  assert.match(
    freshOutput,
    /\[ok\] Accessibility \(T3 host launcher\): granted for the T3-launched provider/,
  );
  assert.doesNotMatch(freshOutput, /Enable the T3 entry/);
  assert.doesNotMatch(freshOutput, /no Accessibility request was written/);
  assert.equal(fs.existsSync(path.join(stateDir, "accessibility-prompt-request.json")), false);

  const staleReceipt = {
    schemaVersion: 1,
    nonce: "b".repeat(48),
    stage: "complete",
    trusted: true,
    promptRequested: false,
    updatedAt: Math.floor(Date.now() / 1000) - 2 * 24 * 60 * 60,
  };
  fs.writeFileSync(resultPath, JSON.stringify(staleReceipt) + "\n", "utf8");
  fs.chmodSync(resultPath, 0o600);
  const stale = runNode(SETUP_SCRIPT, args, env);
  const staleOutput = stale.stdout + stale.stderr;
  assert.equal(stale.status, 0, staleOutput);
  assert.match(staleOutput, /Enable the T3 entry/);
  assert.doesNotMatch(staleOutput, /\[ok\] Accessibility \(T3 host launcher\)/);
});

test(
  "rpc mode in a TTY reflects the nonce-matched ack in the readiness summary",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    let ctxRef = null;
    const ctx = await setupRpcEnv(t, {
      withLauncher: true,
      probeDelayMs: 50,
      onUpdateSettings: (msg) => {
        if (!ctxRef) return;
        const inst = msg.payload?.providerInstanceMutation?.instance;
        if (!inst || inst.enabled !== true) return;
        const paths = accessibilityPaths(ctxRef.stateDir);
        if (!fs.existsSync(paths.requestPath)) return;
        const request = JSON.parse(fs.readFileSync(paths.requestPath, "utf8"));
        fs.unlinkSync(paths.requestPath);
        writeAckResult(ctxRef.stateDir, request.nonce, {
          stage: "complete",
          trusted: true,
          promptRequested: false,
        });
      },
    });
    ctxRef = ctx;
    const doctorStub = makeDoctorStub(ctx.home, {
      report: {
        ok: false,
        ready: false,
        accessibilityTrusted: false,
        hostAccessibility: null,
        geminiInstalled: true,
        geminiRunning: true,
        mainWindow: true,
        taskMode: true,
        geminiSignedIn: true,
        screenLocked: false,
        displayAsleep: false,
        storeReadable: true,
        geminiUILanguageSupport: "supported",
        keychain: { state: "authorized" },
      },
    });
    const env = { ...ctx.env, GEMINI_TASK_ACP_BIN: doctorStub };
    const res = await runNodeTtyAsync(
      SETUP_SCRIPT,
      [
        "--mode",
        "rpc",
        "--base-dir",
        ctx.baseDir,
        "--port",
        String(ctx.port),
        "--command-path",
        COMMAND_PATH,
        "--timeout",
        "10",
      ],
      env,
    );
    const output = res.stdout + res.stderr;
    assert.equal(res.status, 0, output);
    const summary = output.slice(output.indexOf("Quick readiness check"));
    assert.match(
      summary,
      /\[ok\] Accessibility \(T3 host launcher\): granted for the T3-launched provider/,
    );
    assert.doesNotMatch(summary, /\[next\] Accessibility \(T3 host launcher\): unconfirmed/);
    assert.doesNotMatch(summary, /\[next\] Fix the item\(s\) above/);
  },
);

function hostReceiptDoctorReport(hostAccessibility) {
  return {
    ok: false,
    ready: false,
    accessibilityTrusted: true,
    hostAccessibility,
    geminiInstalled: true,
    geminiVersion: "1.159.5.1849",
    geminiVersionCompatibility: "verified",
    geminiUILanguage: "en",
    geminiUILanguageSupport: "supported",
    geminiRunning: true,
    mainWindow: true,
    taskMode: true,
    geminiSignedIn: true,
    screenLocked: false,
    displayAsleep: false,
    storeReadable: true,
    keychain: { state: "authorized" },
  };
}

function providerEnvironmentStateDir(providerDir) {
  return {
    providerInstances: {
      gemini: existingGeminiWithEnvironment([
        { name: "GEMINI_TASK_ACP_STATE_DIR", value: providerDir, sensitive: false },
      ]),
    },
  };
}

test("file mode reads the provider-scoped receipt instead of the terminal doctor snapshot", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const terminalDir = path.join(home, "terminal-state");
  const providerDir = path.join(home, "provider-state");
  makeFakeLauncher(baseDir);
  writeJson(settingsPathFor(baseDir), providerEnvironmentStateDir(providerDir));
  const nowSeconds = Math.floor(Date.now() / 1000);
  writeAckResult(terminalDir, "a".repeat(48), {
    stage: "complete",
    trusted: true,
    promptRequested: false,
  });
  const doctorStub = makeDoctorStub(home, {
    report: hostReceiptDoctorReport({
      trusted: true,
      promptRequested: true,
      updatedAt: nowSeconds - 5,
    }),
  });
  const port = await getClosedPort();
  const env = minimalEnv(home, null, {
    GEMINI_TASK_ACP_STATE_DIR: terminalDir,
    GEMINI_TASK_ACP_BIN: doctorStub,
  });
  const args = [
    "--mode",
    "file",
    "--base-dir",
    baseDir,
    "--port",
    String(port),
    "--command-path",
    COMMAND_PATH,
  ];

  // Terminal directory A and the terminal doctor report both say granted; provider B says no.
  writeAckResult(providerDir, "b".repeat(48), {
    stage: "complete",
    trusted: false,
    promptRequested: true,
  });
  const untrusted = runNode(SETUP_SCRIPT, args, env);
  const untrustedOut = untrusted.stdout + untrusted.stderr;
  assert.equal(untrusted.status, 0, untrustedOut);
  assert.doesNotMatch(untrustedOut, /\[ok\] Accessibility \(T3 host launcher\): granted/);
  assert.match(
    untrustedOut,
    /\[!!\] Accessibility \(T3 host launcher\): not granted for the T3-launched provider \(last recorded just now\)/,
  );
  assert.match(untrustedOut, /Enable the T3 entry/);

  // Provider B is fresh complete trusted -> granted.
  writeAckResult(providerDir, "c".repeat(48), {
    stage: "complete",
    trusted: true,
    promptRequested: false,
  });
  const trusted = runNode(SETUP_SCRIPT, args, env);
  const trustedOut = trusted.stdout + trusted.stderr;
  assert.equal(trusted.status, 0, trustedOut);
  assert.match(
    trustedOut,
    /\[ok\] Accessibility \(T3 host launcher\): granted for the T3-launched provider \(last recorded just now\)/,
  );
  assert.doesNotMatch(trustedOut, /Enable the T3 entry/);

  // Missing receipt in B stays unconfirmed even though the terminal doctor reports granted.
  fs.unlinkSync(accessibilityPaths(providerDir).resultPath);
  const missing = runNode(SETUP_SCRIPT, args, env);
  const missingOut = missing.stdout + missing.stderr;
  assert.equal(missing.status, 0, missingOut);
  assert.match(
    missingOut,
    /\[next\] Accessibility \(T3 host launcher\): unconfirmed — no T3-launched provider receipt recorded yet/,
  );
  assert.doesNotMatch(missingOut, /\[ok\] Accessibility \(T3 host launcher\): granted/);
  assert.match(missingOut, /Enable the T3 entry/);

  // Stale receipt in B is reported as stale, never as a current grant.
  writeAckResult(providerDir, "d".repeat(48), {
    stage: "complete",
    trusted: true,
    promptRequested: false,
    updatedAt: nowSeconds - 2 * 24 * 60 * 60,
  });
  const stale = runNode(SETUP_SCRIPT, args, env);
  const staleOut = stale.stdout + stale.stderr;
  assert.equal(stale.status, 0, staleOut);
  assert.match(
    staleOut,
    /\[warn\] Accessibility \(T3 host launcher\): last recorded as granted 2d ago \(stale\)/,
  );
  assert.doesNotMatch(staleOut, /\[ok\] Accessibility \(T3 host launcher\): granted/);
  assert.match(staleOut, /Enable the T3 entry/);
});

test(
  "rpc mode without a current ack reads the provider-scoped receipt",
  { skip: RPC_SKIP, timeout: 60000 },
  async (t) => {
    const providerDir = path.join(makeTmp(t), "provider-state");
    const ctx = await setupRpcEnv(t, {
      withLauncher: true,
      probeDelayMs: 50,
      initialSettings: providerEnvironmentStateDir(providerDir),
    });
    const terminalDir = path.join(ctx.home, "terminal-state");
    const nowSeconds = Math.floor(Date.now() / 1000);
    writeAckResult(terminalDir, "a".repeat(48), {
      stage: "complete",
      trusted: true,
      promptRequested: false,
    });
    const doctorStub = makeDoctorStub(ctx.home, {
      report: hostReceiptDoctorReport({
        trusted: true,
        promptRequested: true,
        updatedAt: nowSeconds - 5,
      }),
    });
    const env = {
      ...ctx.env,
      GEMINI_TASK_ACP_STATE_DIR: terminalDir,
      GEMINI_TASK_ACP_BIN: doctorStub,
    };
    const args = [
      "--mode",
      "rpc",
      "--base-dir",
      ctx.baseDir,
      "--port",
      String(ctx.port),
      "--command-path",
      COMMAND_PATH,
      "--timeout",
      "10",
    ];

    writeAckResult(providerDir, "b".repeat(48), {
      stage: "complete",
      trusted: false,
      promptRequested: true,
    });
    const untrusted = await runNodeAsync(SETUP_SCRIPT, args, env);
    const untrustedOut = untrusted.stdout + untrusted.stderr;
    assert.equal(untrusted.status, 0, untrustedOut);
    assert.doesNotMatch(untrustedOut, /\[ok\] Accessibility \(T3 host launcher\): granted/);
    assert.match(
      untrustedOut,
      /\[!!\] Accessibility \(T3 host launcher\): not granted for the T3-launched provider \(last recorded just now\)/,
    );

    writeAckResult(providerDir, "c".repeat(48), {
      stage: "complete",
      trusted: true,
      promptRequested: false,
    });
    const trusted = await runNodeAsync(SETUP_SCRIPT, args, env);
    const trustedOut = trusted.stdout + trusted.stderr;
    assert.equal(trusted.status, 0, trustedOut);
    assert.match(
      trustedOut,
      /\[ok\] Accessibility \(T3 host launcher\): granted for the T3-launched provider \(last recorded just now\)/,
    );
    assert.doesNotMatch(trustedOut, /Enable the T3 entry/);

    fs.unlinkSync(accessibilityPaths(providerDir).resultPath);
    const missing = await runNodeAsync(SETUP_SCRIPT, args, env);
    const missingOut = missing.stdout + missing.stderr;
    assert.equal(missing.status, 0, missingOut);
    assert.match(
      missingOut,
      /\[next\] Accessibility \(T3 host launcher\): unconfirmed — no T3-launched provider receipt recorded yet/,
    );
    assert.doesNotMatch(missingOut, /\[ok\] Accessibility \(T3 host launcher\): granted/);

    writeAckResult(providerDir, "d".repeat(48), {
      stage: "complete",
      trusted: true,
      promptRequested: false,
      updatedAt: nowSeconds - 2 * 24 * 60 * 60,
    });
    const stale = await runNodeAsync(SETUP_SCRIPT, args, env);
    const staleOut = stale.stdout + stale.stderr;
    assert.equal(stale.status, 0, staleOut);
    assert.match(
      staleOut,
      /\[warn\] Accessibility \(T3 host launcher\): last recorded as granted 2d ago \(stale\)/,
    );
    assert.doesNotMatch(staleOut, /\[ok\] Accessibility \(T3 host launcher\): granted/);
    assert.match(staleOut, /Enable the T3 entry/);
  },
);

test(
  "rpc mode in a TTY treats a claimed ack as unconfirmed, never granted or denied",
  { skip: RPC_SKIP, timeout: 60000 },
  async (t) => {
    for (const trusted of [true, false]) {
      const providerDir = path.join(makeTmp(t), "provider-state");
      let ctxRef = null;
      const ctx = await setupRpcEnv(t, {
        withLauncher: true,
        probeDelayMs: 50,
        initialSettings: providerEnvironmentStateDir(providerDir),
        onUpdateSettings: (msg) => {
          if (!ctxRef) return;
          const inst = msg.payload?.providerInstanceMutation?.instance;
          if (!inst || inst.enabled !== true) return;
          const paths = accessibilityPaths(providerDir);
          if (!fs.existsSync(paths.requestPath)) return;
          const request = JSON.parse(fs.readFileSync(paths.requestPath, "utf8"));
          fs.unlinkSync(paths.requestPath);
          writeAckResult(providerDir, request.nonce, {
            stage: "claimed",
            trusted,
            promptRequested: false,
          });
        },
      });
      ctxRef = ctx;
      const terminalDir = path.join(ctx.home, "terminal-state");
      writeAckResult(terminalDir, "a".repeat(48), {
        stage: "complete",
        trusted: true,
        promptRequested: false,
      });
      const doctorStub = makeDoctorStub(ctx.home, {
        report: hostReceiptDoctorReport({
          trusted: true,
          promptRequested: true,
          updatedAt: Math.floor(Date.now() / 1000) - 5,
        }),
      });
      const env = {
        ...ctx.env,
        GEMINI_TASK_ACP_STATE_DIR: terminalDir,
        GEMINI_TASK_ACP_BIN: doctorStub,
      };
      const res = await runNodeTtyAsync(
        SETUP_SCRIPT,
        [
          "--mode",
          "rpc",
          "--base-dir",
          ctx.baseDir,
          "--port",
          String(ctx.port),
          "--command-path",
          COMMAND_PATH,
          "--timeout",
          "10",
        ],
        env,
      );
      const output = res.stdout + res.stderr;
      assert.equal(res.status, 0, output);
      assert.match(
        output,
        /request delivered to the T3-launched provider; final result is unconfirmed/,
      );
      assert.doesNotMatch(output, /permission is still needed/);
      assert.doesNotMatch(output, /\[ok\] Accessibility \(T3 host launcher\): granted/);
      assert.doesNotMatch(output, /\[!!\] Accessibility \(T3 host launcher\): not granted/);
      const summary = output.slice(output.indexOf("Quick readiness check"));
      assert.match(summary, /\[next\] Accessibility \(T3 host launcher\): unconfirmed/);
      assert.match(summary, /\[next\] Fix the item\(s\) above/);
    }
  },
);

test("a claimed receipt on disk stays unconfirmed until a complete receipt is written", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const providerDir = path.join(home, "provider-state");
  makeFakeLauncher(baseDir);
  writeJson(settingsPathFor(baseDir), providerEnvironmentStateDir(providerDir));
  const doctorStub = makeDoctorStub(home, {
    report: hostReceiptDoctorReport({
      trusted: true,
      promptRequested: true,
      updatedAt: Math.floor(Date.now() / 1000) - 5,
    }),
  });
  const port = await getClosedPort();
  const env = minimalEnv(home, null, { GEMINI_TASK_ACP_BIN: doctorStub });
  const args = [
    "--mode",
    "file",
    "--base-dir",
    baseDir,
    "--port",
    String(port),
    "--command-path",
    COMMAND_PATH,
  ];

  for (const trusted of [true, false]) {
    writeAckResult(providerDir, "e".repeat(48), {
      stage: "claimed",
      trusted,
      promptRequested: false,
    });
    const claimed = runNode(SETUP_SCRIPT, args, env);
    const claimedOut = claimed.stdout + claimed.stderr;
    assert.equal(claimed.status, 0, claimedOut);
    assert.doesNotMatch(claimedOut, /\[ok\] Accessibility \(T3 host launcher\): granted/);
    assert.doesNotMatch(claimedOut, /\[!!\] Accessibility \(T3 host launcher\): not granted/);
    assert.match(claimedOut, /\[next\] Accessibility \(T3 host launcher\): unconfirmed/);
  }

  writeAckResult(providerDir, "e".repeat(48), {
    stage: "complete",
    trusted: true,
    promptRequested: false,
  });
  const completeTrusted = runNode(SETUP_SCRIPT, args, env);
  const completeTrustedOut = completeTrusted.stdout + completeTrusted.stderr;
  assert.equal(completeTrusted.status, 0, completeTrustedOut);
  assert.match(
    completeTrustedOut,
    /\[ok\] Accessibility \(T3 host launcher\): granted for the T3-launched provider/,
  );

  writeAckResult(providerDir, "e".repeat(48), {
    stage: "complete",
    trusted: false,
    promptRequested: true,
  });
  const completeUntrusted = runNode(SETUP_SCRIPT, args, env);
  const completeUntrustedOut = completeUntrusted.stdout + completeUntrusted.stderr;
  assert.equal(completeUntrusted.status, 0, completeUntrustedOut);
  assert.match(
    completeUntrustedOut,
    /\[!!\] Accessibility \(T3 host launcher\): not granted for the T3-launched provider/,
  );
});

test(
  "rpc mode in a TTY reports granted after a claimed ack transitions to complete",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    const providerDir = path.join(makeTmp(t), "provider-state");
    let ctxRef = null;
    const ctx = await setupRpcEnv(t, {
      withLauncher: true,
      probeDelayMs: 50,
      initialSettings: providerEnvironmentStateDir(providerDir),
      onUpdateSettings: (msg) => {
        if (!ctxRef) return;
        const inst = msg.payload?.providerInstanceMutation?.instance;
        if (!inst || inst.enabled !== true) return;
        const paths = accessibilityPaths(providerDir);
        if (!fs.existsSync(paths.requestPath)) return;
        const request = JSON.parse(fs.readFileSync(paths.requestPath, "utf8"));
        fs.unlinkSync(paths.requestPath);
        writeAckResult(providerDir, request.nonce, {
          stage: "claimed",
          trusted: true,
          promptRequested: false,
        });
        setTimeout(() => {
          try {
            writeAckResult(providerDir, request.nonce, {
              stage: "complete",
              trusted: true,
              promptRequested: false,
            });
          } catch {}
        }, 300);
      },
    });
    ctxRef = ctx;
    const doctorStub = makeDoctorStub(ctx.home, {
      report: hostReceiptDoctorReport(null),
    });
    const env = { ...ctx.env, GEMINI_TASK_ACP_BIN: doctorStub };
    const res = await runNodeTtyAsync(
      SETUP_SCRIPT,
      [
        "--mode",
        "rpc",
        "--base-dir",
        ctx.baseDir,
        "--port",
        String(ctx.port),
        "--command-path",
        COMMAND_PATH,
        "--timeout",
        "10",
      ],
      env,
    );
    const output = res.stdout + res.stderr;
    assert.equal(res.status, 0, output);
    assert.match(
      output,
      /\[ok\] Accessibility \(T3 host launcher\): granted for the T3-launched provider/,
    );
    assert.doesNotMatch(output, /final result is unconfirmed/);
  },
);

test("resolveDefaultBaseDir honors injected HOME and T3CODE_HOME", () => {
  const home = "/tmp/p14-home";
  assert.equal(setupModule.resolveDefaultBaseDir({ HOME: home }), path.join(home, ".t3"));
  assert.equal(
    setupModule.resolveDefaultBaseDir({ HOME: home, T3CODE_HOME: "/tmp/custom-t3" }),
    "/tmp/custom-t3",
  );
  assert.equal(setupModule.resolveDefaultBaseDir({ HOME: home, T3CODE_HOME: "   " }), "");
});

test("whitespace-only T3CODE_HOME is rejected at CLI parse", (t) => {
  const home = makeTmp(t);
  const res = runNode(SETUP_SCRIPT, [], minimalEnv(home, null, { T3CODE_HOME: "   " }));
  assert.notEqual(res.status, 0, res.stdout + res.stderr);
  assert.match(res.stderr, /--base-dir must not be empty/);
});

test("readSettingsFile refuses hardlinked settings.json", (t) => {
  const dir = makeTmp(t);
  const primary = path.join(dir, "settings-primary.json");
  const settingsPath = path.join(dir, "settings.json");
  fs.writeFileSync(primary, '{"providerInstances":{}}\n', { mode: 0o600 });
  fs.linkSync(primary, settingsPath);
  assert.throws(
    () => settingsFileModule.readSettingsFile(settingsPath),
    /refusing hardlinked settings file/,
  );
});

test("readSettingsFile accepts paths under /tmp on macOS", (t) => {
  if (process.platform !== "darwin") return;
  const dir = path.join(
    "/tmp",
    `gemini-task-acp-p14-${process.pid}-${Date.now()}`,
  );
  fs.mkdirSync(dir, { recursive: true });
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const settingsPath = path.join(dir, "settings.json");
  fs.writeFileSync(settingsPath, '{"providerInstances":{}}\n', { mode: 0o600 });
  const read = settingsFileModule.readSettingsFile(settingsPath);
  assert.equal(read.existed, true);
});

test("atomicWriteSettingsText refuses concurrent settings.json creation", (t) => {
  const dir = makeTmp(t);
  const settingsPath = path.join(dir, "settings.json");
  fs.mkdirSync(dir, { recursive: true });
  const readMeta = { existed: false, settings: {} };
  fs.writeFileSync(settingsPath, '{"providerInstances":{"other":{}}}\n', { mode: 0o600 });
  assert.throws(
    () =>
      settingsFileModule.atomicWriteSettingsText(
        settingsPath,
        '{"providerInstances":{}}\n',
        readMeta,
      ),
    /created concurrently/,
  );
});

test("settings lock is exclusive and reacquires after release", (t) => {
  const dir = makeTmp(t);
  const lockA = settingsFileModule.acquireSettingsLock(dir);
  assert.throws(() => settingsFileModule.acquireSettingsLock(dir), /held at/);
  lockA.release();
  const lockB = settingsFileModule.acquireSettingsLock(dir);
  lockB.release();
});

test("atomicWriteSettingsText does not rollback over an external post-publish edit", (t) => {
  const home = makeTmp(t);
  const settingsPath = path.join(home, "settings.json");
  fs.mkdirSync(home, { recursive: true });
  fs.writeFileSync(settingsPath, '{"providerInstances":{}}\n', { mode: 0o600 });
  const read = settingsFileModule.readSettingsFile(settingsPath);
  settingsFileModule.atomicWriteSettingsText(
    settingsPath,
    '{"providerInstances":{"bridge":{}}}\n',
    read,
  );
  fs.writeFileSync(settingsPath, '{"providerInstances":{"external":{}}}\n', { mode: 0o600 });
  assert.throws(
    () =>
      settingsFileModule.atomicWriteSettingsText(
        settingsPath,
        '{"providerInstances":{"bridge":{}}}\n',
        read,
      ),
    /changed since|post-write verification failed|failed to write/,
  );
  const after = fs.readFileSync(settingsPath, "utf8");
  assert.match(after, /"external"/);
});

test("resolveCommandPath uses injected PATH", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "setup-t3-path-"));
  const binary = path.join(dir, "gemini-task-acp");
  fs.writeFileSync(binary, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
  try {
    const resolved = setupModule.resolveCommandPath(null, { PATH: dir, HOME: "/tmp" });
    assert.equal(resolved.commandPath, binary);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("file mode rejects concurrent external settings.json edits without clobbering", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const settingsPath = settingsPathFor(baseDir);
  writeJson(settingsPath, {
    providerInstances: {
      other: { driver: "acpRegistry", enabled: true, config: { source: "local" } },
    },
  });
  const read = setupModule.readSettingsFile(settingsPath);
  const external = JSON.stringify(
    {
      providerInstances: {
        external: { driver: "acpRegistry", enabled: true, config: { source: "local" } },
      },
    },
    null,
    2,
  ) + "\n";
  fs.writeFileSync(settingsPath, external, "utf8");
  const instance = {
    driver: "acpRegistry",
    displayName: "Gemini",
    enabled: true,
    config: {
      agentId: "gemini-task-acp",
      source: "local",
      commandPath: STUB_COMMAND_PATH,
    },
    environment: [],
  };
  assert.throws(
    () => setupModule.writeSettingsFile(settingsPath, read.settings, "gemini", instance, read),
    /changed since it was read/i,
  );
  assert.equal(fs.readFileSync(settingsPath, "utf8"), external);
});

test("ensureStateDirectory preserves 0755 and rejects 0777", () => {
  const dir755 = fs.mkdtempSync(path.join(os.tmpdir(), "p02-state-755-"));
  const dir777 = fs.mkdtempSync(path.join(os.tmpdir(), "p02-state-777-"));
  fs.chmodSync(dir755, 0o755);
  fs.chmodSync(dir777, 0o777);
  try {
    accessibilityModule.ensureStateDirectory(dir755);
    assert.equal(fs.statSync(dir755).mode & 0o777, 0o755);
    assert.throws(
      () => accessibilityModule.ensureStateDirectory(dir777),
      /refusing group\/world-writable/,
    );
    assert.equal(fs.statSync(dir777).mode & 0o777, 0o777);
  } finally {
    fs.rmSync(dir755, { recursive: true, force: true });
    fs.rmSync(dir777, { recursive: true, force: true });
  }
});
