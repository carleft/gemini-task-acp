#!/usr/bin/env node
// Restart the "Gemini Task ACP" provider in T3 Code by toggling it off and on
// through the local T3 server WebSocket RPC, then verify the ACP probe succeeds.
//
// Requires Node.js 22+ (global WebSocket).
//
// Usage:
//   restart-gemini-task-acp.mjs [--base-dir DIR] [--port PORT] [--timeout SECONDS]
//                               [--instance-id ID]
//
// Defaults: --base-dir "$T3CODE_HOME" or "$HOME/.t3",
//           --port "$T3_PORT" or 3773,
//           --timeout 25,
//           --instance-id "$T3_PROVIDER_INSTANCE" or "acpRegistry_acp"

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';

const USAGE = `Restart the "Gemini Task ACP" provider in T3 Code (off -> on).

Usage:
  restart-gemini-task-acp.mjs [--base-dir DIR] [--port PORT] [--timeout SECONDS]
                              [--instance-id ID]

Defaults:
  --base-dir     "$T3CODE_HOME" or "$HOME/.t3"
  --port         "$T3_PORT" or 3773
  --timeout      25
  --instance-id  "$T3_PROVIDER_INSTANCE" or "acpRegistry_acp"

Requires Node.js 22+ (global WebSocket).`;

const nodeMajor = Number(process.versions.node.split('.')[0]);
if (!Number.isFinite(nodeMajor) || nodeMajor < 22 || typeof WebSocket !== 'function') {
  console.error(`ERROR: Node.js 22+ with global WebSocket is required (current: ${process.version}).`);
  process.exit(1);
}

function parsePort(raw, source) {
  const value = Number(raw);
  if (!Number.isInteger(value) || value < 1 || value > 65535) {
    throw new Error(`${source} must be an integer in 1..65535 (got ${JSON.stringify(raw)})`);
  }
  return value;
}

function parseTimeout(raw, source) {
  const value = Number(raw);
  if (!Number.isFinite(value) || value <= 0) {
    throw new Error(`${source} must be a positive number (got ${JSON.stringify(raw)})`);
  }
  return value;
}

const opts = {
  baseDir: process.env.T3CODE_HOME || path.join(os.homedir(), '.t3'),
  port: 3773,
  timeout: 25,
  instanceId: process.env.T3_PROVIDER_INSTANCE || 'acpRegistry_acp',
  label: 'restart-gemini-task-acp',
};

try {
  const envPort = (process.env.T3_PORT ?? '').trim();
  if (envPort) opts.port = parsePort(envPort, 'T3_PORT');
  const args = process.argv.slice(2);
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === '--help' || a === '-h') { console.log(USAGE); process.exit(0); }
    const nextValue = () => {
      const v = args[++i];
      if (v === undefined || v.startsWith('--')) throw new Error(`${a} requires a value`);
      return v;
    };
    if (a === '--base-dir') opts.baseDir = nextValue();
    else if (a === '--port') opts.port = parsePort(nextValue(), '--port');
    else if (a === '--timeout') opts.timeout = parseTimeout(nextValue(), '--timeout');
    else if (a === '--instance-id') opts.instanceId = nextValue();
    else throw new Error(`Unknown argument: ${a}`);
  }
  if (!opts.baseDir.trim()) throw new Error('--base-dir must not be empty');
  if (!opts.instanceId.trim()) throw new Error('--instance-id must not be empty');
} catch (e) {
  console.error(`${e.message}\n${USAGE}`);
  process.exit(2);
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function resolveT3() {
  const stateFile = path.join(opts.baseDir, 'runtime', 'service-state.json');
  try {
    const st = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
    if (st.activeVersion) {
      const p = path.join(opts.baseDir, 'runtime', 'versions', st.activeVersion, 't3');
      if (fs.existsSync(p)) return { bin: p, version: st.activeVersion };
    }
  } catch {}
  try {
    const p = execFileSync('which', ['t3'], { encoding: 'utf8' }).trim();
    if (p) return { bin: p, version: '0.1.16' };
  } catch {}
  return { bin: path.join(os.homedir(), '.local', 'bin', 't3'), version: '0.1.16' };
}

const { bin: t3, version: t3Version } = resolveT3();
const settingsPath = path.join(opts.baseDir, 'userdata', 'settings.json');
const tracePath = path.join(opts.baseDir, 'userdata', 'logs', 'server.trace.ndjson');

function issueToken() {
  const out = execFileSync(t3, ['auth', 'session', 'issue', '--ttl', '5m', '--token-only', '--label', opts.label], { encoding: 'utf8' });
  const lines = out.split('\n').map((l) => l.trim()).filter(Boolean);
  if (!lines.length) throw new Error('failed to issue auth token');
  return lines[lines.length - 1];
}

function revokeSessions() {
  let out;
  try {
    out = execFileSync(t3, ['auth', 'session', 'list'], { encoding: 'utf8' });
  } catch {
    return;
  }
  const lines = out.split('\n');
  let sid = null;
  const ids = [];
  for (const ln of lines) {
    const m = ln.trim().match(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
    if (m) { sid = m[0]; continue; }
    if (sid && ln.includes('client:') && ln.includes(opts.label)) ids.push(sid);
  }
  for (const id of ids) {
    try {
      execFileSync(t3, ['auth', 'session', 'revoke', id], { stdio: 'ignore' });
      console.log(`Revoked temp session ${id}`);
    } catch {}
  }
}

function readSettings() {
  return JSON.parse(fs.readFileSync(settingsPath, 'utf8'));
}

function tryReadSettings() {
  try {
    return readSettings();
  } catch {
    return null;
  }
}

async function toggle(base, token) {
  const url = `ws://127.0.0.1:${opts.port}/ws?orchestrationProtocol=2&clientCapabilities=settingsSecretReferences%2ChttpUsageLimitSources&frameParts=1&ackWindow=4&clientSurface=desktop&clientAppVersion=${encodeURIComponent(t3Version)}&clientDeviceType=desktop&clientOs=macos&connectionMethod=direct`;

  const ws = new WebSocket(url, { headers: { Authorization: `Bearer ${token}` } });
  let nextId = 1;
  const pending = new Map();
  let closed = false;

  const rejectPending = (error) => {
    for (const [id, p] of pending) {
      clearTimeout(p.timer);
      pending.delete(id);
      p.reject(error);
    }
  };

  const send = (enabled) => new Promise((resolve, reject) => {
    if (closed) {
      reject(new Error('WebSocket is closed'));
      return;
    }
    const id = nextId++;
    const timer = setTimeout(() => {
      if (pending.has(id)) {
        pending.delete(id);
        reject(new Error(`request ${id} timed out`));
      }
    }, 20000);
    pending.set(id, { resolve, reject, timer });
    const instance = { ...base, enabled };
    try {
      ws.send(JSON.stringify({
        _tag: 'Request',
        id,
        tag: 'server.updateSettings',
        payload: {
          patch: {},
          providerInstanceMutation: { operation: 'upsert', instanceId: opts.instanceId, instance },
        },
        headers: [],
      }));
    } catch (e) {
      clearTimeout(timer);
      pending.delete(id);
      reject(e);
    }
  });

  ws.addEventListener('message', (ev) => {
    let msg;
    try { msg = JSON.parse(ev.data); } catch { return; }
    if (msg._tag === 'Ping') { ws.send(JSON.stringify({ _tag: 'Pong' })); return; }
    if (msg._tag === 'Exit' && pending.has(msg.requestId)) {
      const p = pending.get(msg.requestId);
      pending.delete(msg.requestId);
      clearTimeout(p.timer);
      p.resolve(msg.exit);
    }
  });
  ws.addEventListener('close', () => {
    closed = true;
    rejectPending(new Error('WebSocket closed unexpectedly'));
  });
  ws.addEventListener('error', () => {
    if (closed) return;
    closed = true;
    rejectPending(new Error('WebSocket connection failed (is the T3 server running on port ' + opts.port + '?)'));
  });

  await new Promise((resolve, reject) => {
    let settled = false;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      try { ws.close(); } catch {}
      reject(new Error(`WebSocket connection timed out after 10s (port ${opts.port})`));
    }, 10000);
    ws.addEventListener('open', () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve();
    }, { once: true });
    ws.addEventListener('error', () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      reject(new Error('WebSocket connection failed (is the T3 server running on port ' + opts.port + '?)'));
    }, { once: true });
    ws.addEventListener('close', () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      reject(new Error('WebSocket closed before opening (is the T3 server running on port ' + opts.port + '?)'));
    }, { once: true });
  });

  let disabled = false;
  try {
    const off = await send(false);
    if (off?._tag !== 'Success') throw new Error('failed to disable: ' + JSON.stringify(off));
    console.log('  off: Success');
    disabled = true;
    await sleep(1200);
    let on = await send(true);
    if (on?._tag !== 'Success') {
      await sleep(500);
      on = await send(true);
    }
    if (on?._tag !== 'Success') throw new Error('failed to enable: ' + JSON.stringify(on));
    console.log('  on:  Success');
    disabled = false;
    await sleep(300);
  } catch (e) {
    if (disabled) {
      throw new Error(`${e.message} (provider "${opts.instanceId}" may be left disabled; re-enable it in T3 settings or rerun this script)`);
    }
    throw e;
  } finally {
    closed = true;
    rejectPending(new Error('WebSocket closed'));
    try { ws.close(); } catch {}
  }
}

function scanTraceProbe(traceOffset) {
  // T3's probeConfiguration span does not include the provider instance id, so
  // match the first Success recorded after the toggle.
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
    fd = fs.openSync(tracePath, 'r');
    const buf = Buffer.alloc(size - traceOffset);
    const bytesRead = fs.readSync(fd, buf, 0, buf.length, traceOffset);
    const chunk = buf.subarray(0, bytesRead);
    const lastNewline = chunk.lastIndexOf(0x0a);
    if (lastNewline < 0) return { probe: null, nextOffset: traceOffset };
    const nextOffset = traceOffset + lastNewline + 1;
    const complete = chunk.subarray(0, lastNewline).toString('utf8');
    for (const ln of complete.split('\n')) {
      if (!ln.includes('AcpRegistryProbe.probeConfiguration')) continue;
      try {
        const o = JSON.parse(ln);
        if (o.exit?._tag === 'Success') return { probe: o, nextOffset };
      } catch {}
    }
    return { probe: null, nextOffset };
  } catch {
    return { probe: null, nextOffset: traceOffset };
  } finally {
    if (fd !== undefined) {
      try { fs.closeSync(fd); } catch {}
    }
  }
}

let token = null;
let exitCode = 0;
try {
  let settings;
  try {
    settings = readSettings();
  } catch (e) {
    throw new Error(`failed to read ${settingsPath}: ${e.message}`);
  }
  const base = settings.providerInstances?.[opts.instanceId];
  if (!base) throw new Error(`provider instance "${opts.instanceId}" not found in ${settingsPath}`);
  const origCommandPath = base.config?.commandPath;

  let traceOffset = 0;
  try { traceOffset = fs.statSync(tracePath).size; } catch {}

  token = issueToken();
  console.log('Restarting Gemini Task ACP...');
  await toggle(base, token);

  // Confirm settings were persisted (tolerate transient partial reads)
  let enabled = false;
  let after = null;
  for (let i = 0; i < 20; i++) {
    const current = tryReadSettings();
    const inst = current?.providerInstances?.[opts.instanceId];
    if (inst) after = inst;
    if (inst?.enabled === true) {
      enabled = true;
      break;
    }
    await sleep(250);
  }
  if (!enabled) throw new Error('settings.json did not show enabled: true after toggle');
  if (!after) throw new Error(`failed to read ${settingsPath} after toggle`);
  if (origCommandPath !== undefined && after?.config?.commandPath !== origCommandPath) {
    throw new Error('commandPath changed unexpectedly: ' + JSON.stringify(after?.config?.commandPath));
  }

  // Wait for the ACP probe to succeed
  const deadline = Date.now() + opts.timeout * 1000;
  let probe = null;
  while (Date.now() < deadline) {
    const scan = scanTraceProbe(traceOffset);
    traceOffset = scan.nextOffset;
    if (scan.probe) {
      probe = scan.probe;
      break;
    }
    await sleep(500);
  }
  if (!probe) {
    throw new Error(`ACP probe did not report Success within ${opts.timeout}s (see ${tracePath})`);
  }
  console.log(`Gemini Task ACP restarted: enabled=true, probe Success (${probe.durationMs ? Math.round(probe.durationMs) + 'ms' : 'ok'})`);
} catch (e) {
  console.error('ERROR: ' + (e?.message || e));
  exitCode = 1;
} finally {
  if (token) revokeSessions();
}
process.exit(exitCode);
