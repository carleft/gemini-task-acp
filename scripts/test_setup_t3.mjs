// Zero-dependency tests for `gemini-task-acp setup t3`.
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
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "..");
const SETUP_SCRIPT = path.join(REPO_ROOT, "packaging", "npm", "bin", "setup-t3.js");
const RESTART_SCRIPT = path.join(REPO_ROOT, "scripts", "restart-gemini-task-acp.mjs");
const WRAPPER_SCRIPT = path.join(REPO_ROOT, "packaging", "npm", "bin", "gemini-task-acp.js");
const COMMAND_PATH = "/opt/homebrew/bin/gemini-task-acp";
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
  return spawnSync(process.execPath, [script, ...args], {
    encoding: "utf8",
    env,
    timeout,
  });
}

function runNodeAsync(script, args, env, timeout = 30000) {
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
  } = {},
) {
  const home = makeTmp(t);
  const stubDir = path.join(home, "stub-bin");
  fs.mkdirSync(stubDir, { recursive: true });
  const stub = writeStubT3(stubDir);
  const baseDir = path.join(home, ".t3");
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
  });
  const port = await mock.start();
  t.after(() => mock.close());
  return {
    home,
    baseDir,
    port,
    mock,
    stub,
    env: minimalEnv(home, stubDir),
    settingsPath: settingsPathFor(baseDir),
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

test("--help prints usage and exits 0", (t) => {
  const home = makeTmp(t);
  const env = minimalEnv(home);
  for (const flag of ["--help", "-h"]) {
    const res = runNode(SETUP_SCRIPT, [flag], env);
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /Usage:/);
    assert.match(res.stdout, /setup t3/);
    assert.match(res.stdout, /--mode auto\|rpc\|file/);
    assert.match(res.stdout, /--no-restart/);
    assert.match(res.stdout, /--no-check/);
    assert.match(res.stdout, /--dry-run/);
    assert.match(res.stdout, /--instance-id/);
    assert.match(res.stdout, /--display-name/);
    assert.match(res.stdout, /--command-path/);
  }
});

test("unknown or invalid arguments exit with code 2", (t) => {
  const home = makeTmp(t);
  const env = minimalEnv(home);
  const cases = [
    ["--bogus"],
    ["--mode", "nope"],
    ["--port", "0"],
    ["--port", "65536"],
    ["--port", "abc"],
    ["--timeout", "0"],
    ["--timeout", "-5"],
    ["--instance-id", ""],
    ["--dry-run=1"],
    ["positional"],
  ];
  for (const args of cases) {
    const res = runNode(SETUP_SCRIPT, args, env);
    assert.equal(res.status, 2, `args=${JSON.stringify(args)} stderr=${res.stderr}`);
    assert.match(res.stderr, /Usage:/, `args=${JSON.stringify(args)}`);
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
  assert.equal(out.instance.config.commandPath, COMMAND_PATH);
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
    config: { agentId: "gemini-task-acp", source: "local", commandPath: COMMAND_PATH },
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
        config: { agentId: "gemini-task-acp", source: "local", commandPath: COMMAND_PATH },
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
    commandPath: "/new/bin/gemini-task-acp",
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

  // Explicit --display-name overrides the preserved value.
  const res3 = runNode(SETUP_SCRIPT, [...baseArgs, "--display-name", "Gemini 2"], env);
  assert.equal(res3.status, 0, res3.stderr);
  assert.equal(readJson(settingsPath).providerInstances.gemini.displayName, "Gemini 2");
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
    assert.match(res.stderr, /--instance-id/);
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
  assert.match(npxRes.stderr, /removed stale npx commandArgs/);
  const migrated = readJson(npxSettingsPath).providerInstances.gemini;
  assert.equal(migrated.config.commandPath, "/opt/homebrew/bin/gemini-task-acp");
  assert.equal(Object.prototype.hasOwnProperty.call(migrated.config, "commandArgs"), false);
  assert.deepEqual(migrated.config, {
    agentId: "gemini-task-acp",
    source: "local",
    commandPath: "/opt/homebrew/bin/gemini-task-acp",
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
  assert.equal(preserved.config.commandPath, "/opt/homebrew/bin/gemini-task-acp");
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
        config: { agentId: "something-else", source: "local", commandPath: "/some/dir/gemini-task-acp" },
        environment: [],
      },
      "npx-fallback": {
        driver: "acpRegistry",
        displayName: "Npx",
        enabled: true,
        config: {
          agentId: "something-else",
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

test("wrapper dispatches setup subcommand before checking for the vendor binary", async (t) => {
  const home = makeTmp(t);
  const env = minimalEnv(home);
  const baseDir = path.join(home, ".t3");
  const port = await getClosedPort();

  for (const args of [["setup"], ["setup", "--help"], ["setup", "-h"]]) {
    const res = runNode(WRAPPER_SCRIPT, args, env);
    assert.equal(res.status, 0, `${args.join(" ")}: ${res.stderr}`);
    assert.match(res.stdout, /Usage: gemini-task-acp setup t3/);
  }

  const bad = runNode(WRAPPER_SCRIPT, ["setup", "nope"], env);
  assert.equal(bad.status, 2, bad.stderr);
  assert.match(bad.stderr, /unknown setup target/i);
  assert.match(bad.stderr, /Usage: gemini-task-acp setup t3/);

  const help = runNode(WRAPPER_SCRIPT, ["setup", "t3", "--help"], env);
  assert.equal(help.status, 0, help.stderr);
  assert.match(help.stdout, /Usage:/);

  const dry = runNode(
    WRAPPER_SCRIPT,
    ["setup", "t3", "--dry-run", "--base-dir", baseDir, "--port", String(port), "--command-path", COMMAND_PATH],
    env,
  );
  assert.equal(dry.status, 0, dry.stderr);
  const out = JSON.parse(dry.stdout);
  assert.equal(out.mode, "file");
  assert.equal(out.instance.config.commandPath, COMMAND_PATH);
  assert.equal(fs.existsSync(settingsPathFor(baseDir)), false);
});

test("command-path falls back to gemini-task-acp with a warning when not on PATH", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const port = await getClosedPort();
  const res = runNode(
    SETUP_SCRIPT,
    ["--dry-run", "--base-dir", baseDir, "--port", String(port)],
    minimalEnv(home),
  );
  assert.equal(res.status, 0, res.stderr);
  assert.match(res.stderr, /warning:/i);
  assert.match(res.stderr, /gemini-task-acp/);
  assert.equal(JSON.parse(res.stdout).instance.config.commandPath, "gemini-task-acp");
});

test("T3CODE_HOME and T3_PORT provide the --base-dir and --port defaults", (t) => {
  const home = makeTmp(t);
  const envBase = path.join(home, "custom-t3");
  const env = minimalEnv(home, undefined, { T3CODE_HOME: envBase, T3_PORT: "1" });
  const res = runNode(
    SETUP_SCRIPT,
    ["--dry-run", "--mode", "file", "--command-path", COMMAND_PATH],
    env,
  );
  assert.equal(res.status, 0, res.stderr);
  const out = JSON.parse(res.stdout);
  assert.equal(out.settingsPath, settingsPathFor(envBase));
  assert.equal(out.mode, "file");

  const badEnv = minimalEnv(home, undefined, { T3_PORT: "not-a-port" });
  const bad = runNode(SETUP_SCRIPT, ["--dry-run", "--mode", "file"], badEnv);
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
        config: { agentId: "gemini-task-acp", source: "local", commandPath: COMMAND_PATH },
        environment: [],
      },
    });

    assert.equal(ctx.mock.state.upgrades.length, 1);
    assert.equal(ctx.mock.state.upgrades[0].headers.authorization, `Bearer ${ctx.stub.token}`);
    assert.match(ctx.mock.state.upgrades[0].url, /^\/ws\?orchestrationProtocol=2/);
    assert.match(ctx.mock.state.upgrades[0].url, /clientAppVersion=/);

    const settings = readJson(ctx.settingsPath);
    assert.equal(settings.providerInstances.gemini.enabled, true);
    assert.equal(settings.providerInstances.gemini.config.commandPath, COMMAND_PATH);

    const log = readStubLog(ctx.stub.logPath);
    const issue = log.find((entry) => entry.event === "issue");
    assert.ok(issue, "expected auth session issue");
    assert.deepEqual(issue.args, [
      "auth",
      "session",
      "issue",
      "--ttl",
      "5m",
      "--token-only",
      "--label",
      "setup-t3",
    ]);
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
      assert.equal(inst.config.commandPath, "/new/gemini-task-acp");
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
  "rpc mode --no-restart sends a single enabled:true upsert and skips waiting for a probe",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    const ctx = await setupRpcEnv(t, {
      initialSettings: { providerInstances: { gemini: EXISTING_GEMINI } },
    });
    const started = Date.now();
    const res = await runNodeAsync(
      SETUP_SCRIPT,
      [
        "--mode",
        "rpc",
        "--no-restart",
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
    assert.ok(elapsed < 5000, `expected --no-restart to skip the probe wait, elapsed=${elapsed}ms`);
    assert.equal(ctx.mock.state.requests.length, 1);
    const inst = ctx.mock.state.requests[0].payload.providerInstanceMutation.instance;
    assert.equal(inst.enabled, true);
    assert.equal(inst.displayName, "My Gemini");
    assert.equal(inst.config.commandPath, "/new/gemini-task-acp");
    assert.equal(readJson(ctx.settingsPath).providerInstances.gemini.enabled, true);
    assert.match(res.stdout, /skipped via --no-restart/);
    assert.doesNotMatch(res.stdout, /ACP probe Success/);
    assert.equal(
      fs.existsSync(ctx.mock.tracePath),
      false,
      "mock must not emit a probe for plain re-enable",
    );
    assert.ok(readStubLog(ctx.stub.logPath).some((entry) => entry.event === "revoke"));
    assert.ok(!(res.stdout + res.stderr).includes(ctx.stub.token));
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

    const noRestart = runNode(
      SETUP_SCRIPT,
      [
        "--dry-run",
        "--no-restart",
        "--base-dir",
        ctx.baseDir,
        "--port",
        String(ctx.port),
        "--command-path",
        "/new/gemini-task-acp",
      ],
      ctx.env,
    );
    assert.equal(noRestart.status, 0, noRestart.stdout + noRestart.stderr);
    assert.equal(JSON.parse(noRestart.stdout).restart, false);
    assert.equal(ctx.mock.state.connections, 0);
  },
);

test(
  "SIGINT during an rpc update revokes the temp session and exits 130",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    const ctx = await setupRpcEnv(t, { delayResponseMs: 20000 });
    const child = spawn(
      process.execPath,
      [
        SETUP_SCRIPT,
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
      { env: ctx.env, stdio: ["ignore", "pipe", "pipe"] },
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
  assert.match(res.stdout, /\[ok\] Gemini\.app: running, signed in, Task mode, v1\.159\.5\.1849/);
  assert.match(res.stdout, /\[ok\] Local DB: ChatInfo2\.store readable/);
  assert.match(res.stdout, /\[next\] Keychain \(not probed here\):.*doctor --check-decrypt.*Gemini Safe Storage/);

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
  assert.match(res.stdout, /\[warn\] Gemini\.app: running \(not in Task mode\)/);
  assert.match(res.stdout, /\[!!\] Local DB: ChatInfo2\.store not readable/);
  assert.match(
    res.stdout,
    /\[warn\] Gemini UI language: ja .*defaults write com\.google\.GeminiMacOS AppleLanguages -array en/,
  );
  assert.match(res.stdout, /\[warn\] Gemini version: v1\.160\.0\.1900 is newer than verified baseline/);
  assert.match(res.stdout, /\[next\] Fix the item\(s\) above.*doctor --check-decrypt/);
});

test("--no-check and --dry-run skip doctor --json, and failing doctor falls back cleanly", async (t) => {
  const tmp = makeTmp(t);
  const baseDir = path.join(tmp, ".t3");
  const port = await getClosedPort();
  const logPath = path.join(tmp, "doctor.log");
  const doctorStub = makeDoctorStub(tmp, {
    logPath,
    report: { ready: true },
  });

  const noCheck = runNode(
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
      "--no-check",
    ],
    minimalEnv(tmp, null, { GEMINI_TASK_ACP_BIN: doctorStub }),
  );
  assert.equal(noCheck.status, 0, noCheck.stdout + noCheck.stderr);
  assert.match(noCheck.stdout, /First-run reminders:/);
  assert.doesNotMatch(noCheck.stdout, /Quick readiness check/);
  assert.equal(fs.existsSync(logPath), false, "--no-check must not execute doctor");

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
    [SETUP_SCRIPT, "--mode", "file", "--base-dir", baseDir, "--port", String(port), "--command-path", "gemini-task-acp"],
    {
      encoding: "utf8",
      cwd: tmp,
      env: minimalEnv(tmp, null, { GEMINI_TASK_ACP_BIN: undefined }),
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
  { skip: RPC_SKIP, timeout: 30000 },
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
        "1.2",
        "--no-check",
      ],
      ctx.env,
    );
    assert.equal(res.status, 1, "must not treat pre-enable probe Success as post-enable probe");
    assert.match(res.stderr, /ACP probe did not report Success/);
  },
);
