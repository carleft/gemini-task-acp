// Zero-dependency tests for `gemini-task-acp uninstall` and wrapper help/routing.
//
// Run with: node --test scripts/test_uninstall_t3.mjs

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
const require = createRequire(import.meta.url);
const UNINSTALL_SCRIPT = path.join(REPO_ROOT, "packaging", "npm", "bin", "uninstall-t3.js");
const WRAPPER_SCRIPT = path.join(REPO_ROOT, "packaging", "npm", "bin", "gemini-task-acp.js");
const HAS_WEBSOCKET = typeof WebSocket === "function";
const RPC_SKIP = HAS_WEBSOCKET ? false : "requires Node.js 22+ global WebSocket";
const SESSION_ID = "22222222-2222-4222-8222-222222222222";
const TEMP_TOKEN = "uninstall-temp-token-xyz";

function makeTmp(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "uninstall-t3-test-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function minimalEnv(home, extraPath, extraEnv = {}) {
  const env = {
    PATH: extraPath ? `${extraPath}:/usr/bin:/bin` : "/usr/bin:/bin",
    HOME: home,
  };
  return { ...env, ...extraEnv };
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
        for (let i = 0; i < payload.length; i++) payload[i] ^= maskKey[i % 4];
      }
      buffer = buffer.subarray(offset + len);
      onFrame(opcode, payload);
    }
  };
}

function createMockT3Server({ baseDir, initialSettings = {} }) {
  const settingsPath = settingsPathFor(baseDir);
  const state = {
    settings: JSON.parse(JSON.stringify(initialSettings)),
    requests: [],
    connections: 0,
  };
  const sockets = new Set();
  const server = http.createServer((req, res) => {
    res.writeHead(404);
    res.end();
  });
  server.on("upgrade", (req, socket) => {
    sockets.add(socket);
    socket.on("close", () => sockets.delete(socket));
    socket.on("error", () => {});
    state.connections++;
    const accept = crypto
      .createHash("sha1")
      .update(req.headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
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
    socket.on(
      "data",
      createFrameParser((opcode, payload) => {
        if (opcode === 0x8) {
          if (!socket.destroyed) socket.end();
          return;
        }
        if (opcode !== 0x1) return;
        let msg;
        try {
          msg = JSON.parse(payload.toString("utf8"));
        } catch {
          return;
        }
        if (msg._tag === "Request" && msg.tag === "server.updateSettings") {
          state.requests.push(msg);
          const mutation = msg.payload?.providerInstanceMutation || {};
          if (mutation.operation === "remove" && state.settings.providerInstances) {
            delete state.settings.providerInstances[mutation.instanceId];
            fs.mkdirSync(path.dirname(settingsPath), { recursive: true });
            fs.writeFileSync(settingsPath, JSON.stringify(state.settings, null, 2) + "\n", "utf8");
          }
          sendJson({ _tag: "Exit", requestId: msg.id, exit: { _tag: "Success" } });
        }
      }),
    );
  });
  return {
    state,
    async start() {
      await new Promise((resolve, reject) => {
        server.once("error", reject);
        server.listen(0, "127.0.0.1", resolve);
      });
      return server.address().port;
    },
    async close() {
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
function log(entry) { fs.appendFileSync(logPath, JSON.stringify(entry) + "\\n"); }
function readState() { try { return JSON.parse(fs.readFileSync(statePath, "utf8")); } catch { return null; } }
if (args[0] === "auth" && args[1] === "session" && args[2] === "issue") {
  const labelIndex = args.indexOf("--label");
  const state = { id: sessionId, token, label: labelIndex >= 0 ? args[labelIndex + 1] : "" };
  fs.writeFileSync(statePath, JSON.stringify(state));
  log({ event: "issue", args });
  process.stdout.write(state.token + "\\n");
  process.exit(0);
}
if (args[0] === "auth" && args[1] === "session" && args[2] === "list") {
  const state = readState();
  log({ event: "list", args });
  if (state) {
    process.stdout.write(state.id + "\\n  client: " + state.label + "\\n");
  }
  process.exit(0);
}
if (args[0] === "auth" && args[1] === "session" && args[2] === "revoke") {
  log({ event: "revoke", id: args[3] });
  try { fs.unlinkSync(statePath); } catch {}
  process.exit(0);
}
process.exit(1);
`;
  fs.writeFileSync(scriptPath, script, "utf8");
  const wrapperPath = path.join(stubDir, "t3");
  fs.writeFileSync(wrapperPath, `#!/bin/sh\nexec "${process.execPath}" "${scriptPath}" "$@"\n`, {
    mode: 0o755,
  });
  return { binPath: wrapperPath, logPath, sessionId: SESSION_ID, token: TEMP_TOKEN };
}

function readStubLog(logPath) {
  if (!fs.existsSync(logPath)) return [];
  return fs
    .readFileSync(logPath, "utf8")
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line));
}

const GEMINI_INSTANCE = {
  driver: "acpRegistry",
  displayName: "Gemini",
  enabled: true,
  config: {
    agentId: "gemini-task-acp",
    source: "local",
    commandPath: "/opt/homebrew/bin/gemini-task-acp",
  },
  environment: [],
};

test("--help prints minimal usage mentioning npm uninstall -g gemini-task-acp", (t) => {
  const home = makeTmp(t);
  for (const flag of ["--help", "-h"]) {
    const res = runNode(UNINSTALL_SCRIPT, [flag], minimalEnv(home));
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /gemini-task-acp uninstall \[--dry-run\]/);
    assert.match(res.stdout, /npm uninstall -g gemini-task-acp/);
    assert.match(res.stdout, /T3CODE_HOME/);
    assert.match(res.stdout, /T3_PORT/);
    assert.doesNotMatch(res.stdout, /--base-dir|--port|--instance-id|--mode/);
  }
});

test("invalid and removed arguments exit with code 2", (t) => {
  const home = makeTmp(t);
  for (const args of [
    ["--bogus"],
    ["--base-dir", home],
    ["--port", "3773"],
    ["--instance-id", "gemini"],
    ["--mode", "file"],
    ["--mode", "rpc"],
    ["extra"],
  ]) {
    const res = runNode(UNINSTALL_SCRIPT, args, minimalEnv(home));
    assert.equal(res.status, 2, `args=${JSON.stringify(args)}`);
  }
  const badPort = runNode(UNINSTALL_SCRIPT, ["--dry-run"], minimalEnv(home, null, { T3_PORT: "0" }));
  assert.equal(badPort.status, 2, badPort.stderr);
});

test("idempotent exit 0 with zero writes when settings.json or instance is absent", async (t) => {
  const home = makeTmp(t);
  const port = await getClosedPort();
  const baseMissing = path.join(home, "missing");
  const res1 = runNode(
    UNINSTALL_SCRIPT,
    [],
    minimalEnv(home, null, { T3CODE_HOME: baseMissing, T3_PORT: String(port) }),
  );
  assert.equal(res1.status, 0, res1.stderr);
  assert.match(res1.stdout, /nothing to remove/);
  assert.match(res1.stdout, /npm uninstall -g gemini-task-acp/);
  assert.equal(fs.existsSync(baseMissing), false);

  const baseEmpty = path.join(home, "empty");
  const sp = settingsPathFor(baseEmpty);
  writeJson(sp, { theme: "dark", providerInstances: { other: { driver: "other" } } });
  const before = fs.readFileSync(sp, "utf8");
  const res2 = runNode(
    UNINSTALL_SCRIPT,
    [],
    minimalEnv(home, null, { T3CODE_HOME: baseEmpty, T3_PORT: String(port) }),
  );
  assert.equal(res2.status, 0, res2.stderr);
  assert.match(res2.stdout, /nothing to remove/);
  assert.equal(fs.readFileSync(sp, "utf8"), before);
});

test("refuses to remove an unrelated provider instance (exit 1)", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const sp = settingsPathFor(baseDir);
  writeJson(sp, {
    providerInstances: {
      gemini: {
        driver: "acpRegistry",
        displayName: "Other",
        enabled: true,
        config: { agentId: "other-agent", source: "local", commandPath: "/bin/other" },
      },
    },
  });
  const before = fs.readFileSync(sp, "utf8");
  const port = await getClosedPort();
  const res = runNode(
    UNINSTALL_SCRIPT,
    [],
    minimalEnv(home, null, { T3CODE_HOME: baseDir, T3_PORT: String(port) }),
  );
  assert.equal(res.status, 1, res.stderr);
  assert.match(res.stderr, /not a gemini-task-acp instance/);
  assert.equal(fs.readFileSync(sp, "utf8"), before);
});

test("auto mode refuses when T3 port is open and t3 CLI is unavailable", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  writeJson(settingsPathFor(baseDir), { providerInstances: { gemini: GEMINI_INSTANCE } });
  const listener = await startTcpListener(t);
  const res = runNode(
    UNINSTALL_SCRIPT,
    [],
    minimalEnv(home, null, { T3CODE_HOME: baseDir, T3_PORT: String(listener.port) }),
  );
  assert.equal(res.status, 1, res.stderr);
  assert.match(res.stderr, /listening|unavailable/i);
});

test("file mode backs up, removes providerInstances and projectSettingsOverrides, preserves others", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const sp = settingsPathFor(baseDir);
  const original = {
    theme: "dark",
    providerInstances: {
      gemini: GEMINI_INSTANCE,
      other: { driver: "acpRegistry", config: { agentId: "other", source: "local", commandPath: "/bin/other" } },
    },
    projectSettingsOverrides: {
      projA: {
        model: "keep",
        providerInstances: {
          gemini: { enabled: true },
          other: { enabled: false },
        },
      },
      projB: {
        providerInstances: {
          other: { enabled: true },
        },
      },
    },
  };
  writeJson(sp, original);
  const before = fs.readFileSync(sp, "utf8");
  const port = await getClosedPort();

  const dry = runNode(
    UNINSTALL_SCRIPT,
    ["--dry-run"],
    minimalEnv(home, null, { T3CODE_HOME: baseDir, T3_PORT: String(port) }),
  );
  assert.equal(dry.status, 0, dry.stderr);
  const dryOut = JSON.parse(dry.stdout);
  assert.equal(dryOut.dryRun, true);
  assert.equal(dryOut.mode, "file");
  assert.deepEqual(dryOut.removeProjectOverrides, ["projA"]);
  assert.equal(fs.readFileSync(sp, "utf8"), before);

  const res = runNode(
    UNINSTALL_SCRIPT,
    [],
    minimalEnv(home, null, { T3CODE_HOME: baseDir, T3_PORT: String(port) }),
  );
  assert.equal(res.status, 0, res.stdout + res.stderr);
  assert.match(res.stdout, /mode: file/);
  assert.match(res.stdout, /Preserved:/);
  assert.match(res.stdout, /npm uninstall -g gemini-task-acp/);

  const entries = fs.readdirSync(path.dirname(sp));
  const backups = entries.filter((name) => name.startsWith("settings.json.bak-"));
  assert.equal(backups.length, 1);
  assert.equal(fs.readFileSync(path.join(path.dirname(sp), backups[0]), "utf8"), before);

  const updated = readJson(sp);
  assert.equal(updated.theme, "dark");
  assert.equal(Object.prototype.hasOwnProperty.call(updated.providerInstances, "gemini"), false);
  assert.deepEqual(updated.providerInstances.other, original.providerInstances.other);
  assert.equal(
    Object.prototype.hasOwnProperty.call(updated.projectSettingsOverrides.projA.providerInstances, "gemini"),
    false,
  );
  assert.equal(updated.projectSettingsOverrides.projA.model, "keep");
  assert.deepEqual(updated.projectSettingsOverrides.projA.providerInstances.other, { enabled: false });
  assert.deepEqual(updated.projectSettingsOverrides.projB.providerInstances.other, { enabled: true });
});

test("file mode creates 0600 backup when settings.json is 0644 with another provider secret", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const sp = settingsPathFor(baseDir);
  const secret = "other-provider-api-key";
  const original = {
    providerInstances: {
      gemini: GEMINI_INSTANCE,
      other: {
        driver: "acpRegistry",
        displayName: "Other",
        enabled: true,
        config: { agentId: "other", source: "local", commandPath: "/bin/other" },
        environment: [{ name: "API_KEY", value: secret, sensitive: true }],
      },
    },
  };
  writeJson(sp, original);
  fs.chmodSync(sp, 0o644);
  const before = fs.readFileSync(sp, "utf8");
  const port = await getClosedPort();
  const res = runNode(
    UNINSTALL_SCRIPT,
    [],
    minimalEnv(home, null, { T3CODE_HOME: baseDir, T3_PORT: String(port) }),
  );
  assert.equal(res.status, 0, res.stderr);
  const dir = path.dirname(sp);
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
  writeJson(real, { providerInstances: { gemini: GEMINI_INSTANCE } });
  const sp = settingsPathFor(baseDir);
  fs.mkdirSync(path.dirname(sp), { recursive: true });
  fs.symlinkSync(real, sp);
  const port = await getClosedPort();
  const res = runNode(
    UNINSTALL_SCRIPT,
    [],
    minimalEnv(home, null, { T3CODE_HOME: baseDir, T3_PORT: String(port) }),
  );
  assert.notEqual(res.status, 0);
  assert.match(`${res.stderr}${res.stdout}`, /refusing non-regular settings file/i);
});

test(
  "rpc mode sends remove mutation, waits for removal, and revokes uninstall-t3 token",
  { skip: RPC_SKIP, timeout: 30000 },
  async (t) => {
    const home = makeTmp(t);
    const stubDir = path.join(home, "stub-bin");
    fs.mkdirSync(stubDir, { recursive: true });
    const stub = writeStubT3(stubDir);
    const baseDir = path.join(home, ".t3");
    const initial = { providerInstances: { gemini: GEMINI_INSTANCE } };
    writeJson(settingsPathFor(baseDir), initial);
    const mock = createMockT3Server({ baseDir, initialSettings: initial });
    const port = await mock.start();
    t.after(() => mock.close());

    const res = await runNodeAsync(
      UNINSTALL_SCRIPT,
      [],
      minimalEnv(home, stubDir, { T3CODE_HOME: baseDir, T3_PORT: String(port) }),
    );
    assert.equal(res.status, 0, res.stdout + res.stderr);
    assert.equal(mock.state.requests.length, 1);
    assert.deepEqual(mock.state.requests[0].payload, {
      patch: {},
      providerInstanceMutation: { operation: "remove", instanceId: "gemini" },
    });
    assert.equal(
      Object.prototype.hasOwnProperty.call(
        readJson(settingsPathFor(baseDir)).providerInstances,
        "gemini",
      ),
      false,
    );
    const log = readStubLog(stub.logPath);
    const issue = log.find((e) => e.event === "issue");
    const label = issue.args[issue.args.indexOf("--label") + 1];
    assert.match(label, /^uninstall-t3:\d+:[0-9a-f]+$/);
    assert.ok(log.some((e) => e.event === "revoke" && e.id === stub.sessionId));
    assert.ok(!(res.stdout + res.stderr).includes(stub.token));
  },
);

test("wrapper routes uninstall, accepts silent t3 alias, and injects minimal setup/uninstall into top-level help", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const port = await getClosedPort();
  const env = minimalEnv(home, null, { T3CODE_HOME: baseDir, T3_PORT: String(port) });

  for (const args of [["uninstall", "--help"], ["uninstall", "-h"], ["uninstall", "t3", "--help"]]) {
    const res = runNode(WRAPPER_SCRIPT, args, env);
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /gemini-task-acp uninstall \[--dry-run\]/);
    assert.match(res.stdout, /npm uninstall -g gemini-task-acp/);
    assert.doesNotMatch(res.stdout, /uninstall t3/);
  }

  const bad = runNode(WRAPPER_SCRIPT, ["uninstall", "nope"], env);
  assert.equal(bad.status, 2, bad.stderr);
  assert.match(bad.stderr, /unknown uninstall target/i);

  const direct = runNode(WRAPPER_SCRIPT, ["uninstall", "--dry-run"], env);
  const alias = runNode(WRAPPER_SCRIPT, ["uninstall", "t3", "--dry-run"], env);
  assert.equal(direct.status, 0, direct.stderr);
  assert.equal(alias.status, 0, alias.stderr);
  assert.equal(direct.stdout, alias.stdout);
  assert.equal(JSON.parse(direct.stdout).removed, false);

  // Stub native binary for top-level help injection (English and Chinese).
  const fakeBinEn = path.join(home, "fake-en");
  fs.writeFileSync(
    fakeBinEn,
    `#!${process.execPath}\nif (process.argv[2] === "help" && process.argv[3]) { process.stdout.write("passthrough:" + process.argv.slice(2).join(",") + "\\n"); process.exit(2); }\nprocess.stdout.write("Usage: gemini-task-acp\\n\\nCommands:\\n  doctor      Read-only checks\\n");\n`,
    { mode: 0o755 },
  );
  for (const helpArg of ["help", "--help", "-h"]) {
    const res = runNode(WRAPPER_SCRIPT, [helpArg], minimalEnv(home, null, { GEMINI_TASK_ACP_BIN: fakeBinEn }));
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /  setup \[--dry-run\]\s+Configure T3 Code, Keychain, and Accessibility/);
    assert.match(res.stdout, /  uninstall \[--dry-run\]\s+Remove the T3 Code integration/);
    assert.doesNotMatch(res.stdout, /setup t3|uninstall t3/);
  }

  const fakeBinZh = path.join(home, "fake-zh");
  fs.writeFileSync(
    fakeBinZh,
    `#!${process.execPath}\nprocess.stdout.write("用法: gemini-task-acp\\n\\n命令：\\n  doctor      只读检查\\n");\n`,
    { mode: 0o755 },
  );
  const resZh = runNode(WRAPPER_SCRIPT, ["help"], minimalEnv(home, null, { GEMINI_TASK_ACP_BIN: fakeBinZh }));
  assert.equal(resZh.status, 0, resZh.stderr);
  assert.match(resZh.stdout, /  setup \[--dry-run\]\s+配置 T3 Code、钥匙串与辅助功能/);
  assert.match(resZh.stdout, /  uninstall \[--dry-run\]\s+移除 T3 Code 集成/);

  // Multi-arg `help setup` must pass through to native binary without interception.
  const passthrough = runNode(WRAPPER_SCRIPT, ["help", "setup"], minimalEnv(home, null, { GEMINI_TASK_ACP_BIN: fakeBinEn }));
  assert.equal(passthrough.status, 2);
  assert.match(passthrough.stdout, /passthrough:help,setup/);
});

test("uninstall rejects conflicting identity and incidental npx arguments without touching settings", async (t) => {
  const home = makeTmp(t);
  const sp = settingsPathFor(path.join(home, ".t3"));
  const env = minimalEnv(home, null, { T3_PORT: String(await getClosedPort()) });
  for (const patch of [
    { driver: "other" },
    { config: { source: "registry" } },
    { config: { agentId: "other-agent" } },
    { config: { commandPath: "/bin/other" } },
    { config: { commandPath: "npx", commandArgs: ["-y", "other", "--label", "gemini-task-acp"] } },
    { config: { agentId: "other", commandPath: "npx", commandArgs: ["gemini-task-acp"] } },
  ]) {
    const gemini = { ...GEMINI_INSTANCE, ...patch, config: { ...GEMINI_INSTANCE.config, ...patch.config } };
    writeJson(sp, { providerInstances: { gemini } });
    const before = fs.readFileSync(sp, "utf8");
    for (const args of [[], ["--dry-run"]]) {
      const res = runNode(UNINSTALL_SCRIPT, args, env);
      assert.equal(res.status, 1, JSON.stringify(patch));
      assert.match(res.stderr, /refusing to remove/);
      assert.equal(fs.readFileSync(sp, "utf8"), before);
      assert.deepEqual(fs.readdirSync(path.dirname(sp)), ["settings.json"]);
    }
  }
  const config = { source: "local", commandPath: "/usr/bin/npx", commandArgs: ["-y", "gemini-task-acp"] };
  writeJson(sp, { providerInstances: { gemini: { driver: "acpRegistry", config } } });
  const preview = runNode(UNINSTALL_SCRIPT, ["--dry-run"], env);
  assert.equal(preview.status, 0, preview.stderr);
  assert.equal(JSON.parse(preview.stdout).removeProviderInstance, true);
});

test("legacy custom instance removal requires matching evidence and leaves the default untouched", async (t) => {
  const home = makeTmp(t);
  const baseDir = path.join(home, ".t3");
  const env = minimalEnv(home, null, { T3CODE_HOME: baseDir, T3_PORT: String(await getClosedPort()) });
  const sp = settingsPathFor(baseDir);
  const renamed = path.join(home, "renamed");
  writeJson(sp, { providerInstances: { gemini: GEMINI_INSTANCE } });
  const run = (...args) => runNode(WRAPPER_SCRIPT, args, env);
  const setup = run("setup", "t3", "--instance-id", "custom", "--command-path", renamed, "--no-check");
  assert.equal(setup.status, 0, setup.stderr);
  const before = fs.readFileSync(sp, "utf8");
  const remove = ["uninstall", "t3", "--instance-id=custom"];
  assert.equal(run(...remove).status, 1);
  assert.equal(run(...remove, "--command-path", "/wrong").status, 1);
  assert.equal(run("uninstall", "t3", "--instance-id", "__proto__").status, 2);
  for (const arg of ["--instance-id=-x", "--command-path=-x"]) {
    assert.equal(run("uninstall", "t3", arg, "--dry-run").status, 2);
  }
  assert.equal(run("uninstall", "--instance-id", "custom").status, 2);
  const preview = run(...remove, "--command-path", renamed, "--dry-run");
  assert.equal(preview.status, 0, preview.stderr);
  assert.equal(JSON.parse(preview.stdout).instanceId, "custom");
  assert.equal(fs.readFileSync(sp, "utf8"), before);
  const removed = run(...remove, "--command-path", renamed);
  assert.equal(removed.status, 0, removed.stderr);
  assert.deepEqual(readJson(sp).providerInstances, { gemini: GEMINI_INSTANCE });
});

const uninstallModule = require(path.join(REPO_ROOT, "packaging", "npm", "bin", "uninstall-t3.js"));

test("file mode uninstall rejects concurrent external settings edits", async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "uninstall-concurrent-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const home = path.join(dir, "home");
  const baseDir = path.join(home, ".t3");
  const sp = settingsPathFor(baseDir);
  writeJson(sp, {
    providerInstances: {
      gemini: GEMINI_INSTANCE,
      other: { driver: "acpRegistry", enabled: true, config: { source: "local" } },
    },
  });
  const read = uninstallModule.readSettingsFile(sp);
  fs.writeFileSync(
    sp,
    JSON.stringify({ providerInstances: { external: { enabled: true } } }, null, 2) + "\n",
    "utf8",
  );
  assert.throws(
    () => uninstallModule.writeSettingsWithoutInstance(sp, read.settings, "gemini", read),
    /changed since it was read/i,
  );
  assert.ok(readJson(sp).providerInstances.external);
});

const t3Rpc = require(path.join(REPO_ROOT, "packaging", "npm", "bin", "t3-rpc.js"));

test("whitespace-only T3CODE_HOME is rejected at CLI parse", (t) => {
  const home = makeTmp(t);
  const res = runNode(UNINSTALL_SCRIPT, [], minimalEnv(home, null, { T3CODE_HOME: "   " }));
  assert.notEqual(res.status, 0, res.stdout + res.stderr);
  assert.match(res.stderr, /T3CODE_HOME must not be empty/);
});

test("waitForSettingsRemoved override cleanup verification", async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "uninstall-override-verify-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const sp = path.join(dir, "settings.json");

  fs.writeFileSync(sp, JSON.stringify({ providerInstances: {} }), "utf8");
  const noOverrides = await t3Rpc.waitForSettingsRemoved(sp, "gemini");
  assert.equal(noOverrides.overrideCleanupUnverified, false);

  fs.writeFileSync(
    sp,
    JSON.stringify({
      providerInstances: {},
      projectSettingsOverrides: {
        "/other-project": {
          providerInstances: { gemini: { enabled: false } },
        },
      },
    }),
    "utf8",
  );
  const stillReferenced = await t3Rpc.waitForSettingsRemoved(sp, "gemini");
  assert.equal(stillReferenced.overrideCleanupUnverified, true);
});
