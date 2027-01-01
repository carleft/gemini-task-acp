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
//           --instance-id "$T3_PROVIDER_INSTANCE", or auto-detected ("gemini",
//                         legacy "acpRegistry_acp", or unique gemini-task-acp entry)

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import t3Rpc from '../packaging/npm/bin/t3-rpc.js';

const {
  DEFAULT_PORT,
  DEFAULT_TIMEOUT_SECONDS,
  DEFAULT_INSTANCE_ID,
  isPlainObject,
  isGeminiTaskAcpInstance,
  resolveT3,
  closeActiveWebSocket,
  issueToken,
  revokeSessions,
  applyRpcUpserts,
  waitForSettings,
  waitForProbeSuccess,
  describeBinaryIdentity,
} = t3Rpc;

const LEGACY_INSTANCE_ID = 'acpRegistry_acp';

const USAGE = `Restart the "Gemini Task ACP" provider in T3 Code (off -> on).

Usage:
  restart-gemini-task-acp.mjs [--base-dir DIR] [--port PORT] [--timeout SECONDS]
                              [--instance-id ID]

Defaults:
  --base-dir     "$T3CODE_HOME" or "$HOME/.t3"
  --port         "$T3_PORT" or ${DEFAULT_PORT}
  --timeout      ${DEFAULT_TIMEOUT_SECONDS}
  --instance-id  "$T3_PROVIDER_INSTANCE", else auto-detect ("${DEFAULT_INSTANCE_ID}",
                 "${LEGACY_INSTANCE_ID}", or unique gemini-task-acp instance)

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

const envInstanceId = (process.env.T3_PROVIDER_INSTANCE ?? '').trim();
const opts = {
  baseDir: process.env.T3CODE_HOME || path.join(os.homedir(), '.t3'),
  port: DEFAULT_PORT,
  timeout: DEFAULT_TIMEOUT_SECONDS,
  instanceId: envInstanceId || null,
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
    else if (a === '--instance-id') opts.instanceId = nextValue().trim();
    else throw new Error(`Unknown argument: ${a}`);
  }
  if (!opts.baseDir.trim()) throw new Error('--base-dir must not be empty');
  if (opts.instanceId !== null && !opts.instanceId) throw new Error('--instance-id must not be empty');
} catch (e) {
  console.error(`${e.message}\n${USAGE}`);
  process.exit(2);
}

function resolveTargetInstance(instances, explicitId, settingsPath) {
  if (!isPlainObject(instances)) {
    throw new Error(`no providerInstances found in ${settingsPath}`);
  }
  if (explicitId) {
    if (!Object.prototype.hasOwnProperty.call(instances, explicitId)) {
      throw new Error(`provider instance "${explicitId}" not found in ${settingsPath}`);
    }
    const inst = instances[explicitId];
    if (!isPlainObject(inst)) {
      throw new Error(`provider instance "${explicitId}" in ${settingsPath} is not an object`);
    }
    return { instanceId: explicitId, base: inst };
  }
  const matches = Object.entries(instances).filter(
    ([, inst]) => isPlainObject(inst) && isGeminiTaskAcpInstance(inst)
  );
  const byId = new Map(matches);
  if (byId.has(DEFAULT_INSTANCE_ID)) {
    return { instanceId: DEFAULT_INSTANCE_ID, base: byId.get(DEFAULT_INSTANCE_ID) };
  }
  if (byId.has(LEGACY_INSTANCE_ID)) {
    return { instanceId: LEGACY_INSTANCE_ID, base: byId.get(LEGACY_INSTANCE_ID) };
  }
  if (matches.length === 1) {
    return { instanceId: matches[0][0], base: matches[0][1] };
  }
  if (matches.length > 1) {
    throw new Error(
      `multiple gemini-task-acp provider instances found (${matches.map(([k]) => k).join(', ')}); pass --instance-id or set T3_PROVIDER_INSTANCE`
    );
  }
  throw new Error(
    `no gemini-task-acp provider instance found in ${settingsPath} (checked "${DEFAULT_INSTANCE_ID}", "${LEGACY_INSTANCE_ID}", and gemini-task-acp entries)`
  );
}

const settingsPath = path.join(opts.baseDir, 'userdata', 'settings.json');
const tracePath = path.join(opts.baseDir, 'userdata', 'logs', 'server.trace.ndjson');

const t3 = resolveT3(opts.baseDir);
if (!t3) {
  console.error(
    `ERROR: t3 CLI not found (checked ${path.join(opts.baseDir, 'runtime', 'service-state.json')}, "which t3", and ~/.local/bin/t3)`
  );
  process.exit(1);
}

let token = null;
let revoked = false;
const revokeOnce = () => {
  if (revoked || !token?.revokeKey) return;
  revoked = true;
  revokeSessions(t3.bin, token.revokeKey, { logPrefix: 'Revoked temp session' });
};

const onSigint = () => {
  closeActiveWebSocket();
  revokeOnce();
  process.exit(130);
};
process.once('SIGINT', onSigint);

let exitCode = 0;
try {
  let settings;
  try {
    settings = JSON.parse(fs.readFileSync(settingsPath, 'utf8'));
  } catch (e) {
    throw new Error(`failed to read ${settingsPath}: ${e.message}`);
  }
  const { instanceId, base } = resolveTargetInstance(
    isPlainObject(settings) ? settings.providerInstances : null,
    opts.instanceId,
    settingsPath
  );
  const origCommandPath = base.config?.commandPath;

  let traceOffset = 0;
  const refreshTraceOffset = () => {
    try {
      traceOffset = fs.statSync(tracePath).size;
    } catch {
      traceOffset = 0;
    }
  };
  refreshTraceOffset();

  token = issueToken(t3.bin, opts.label);
  const binaryIdentity = describeBinaryIdentity(origCommandPath);
  console.log(`Restarting Gemini Task ACP (${instanceId})...`);
  if (binaryIdentity.commandPath) {
    const parts = [`binary ${binaryIdentity.commandPath}`];
    if (binaryIdentity.versionLine) parts.push(binaryIdentity.versionLine);
    if (binaryIdentity.sha256Prefix) parts.push(`sha256:${binaryIdentity.sha256Prefix}`);
    console.log(`  expected: ${parts.join(", ")}`);
  }
  await applyRpcUpserts({
    port: opts.port,
    token: token.token,
    t3Version: t3.version,
    instanceId,
    instance: base,
    shouldRestart: true,
    onDisabled: () => console.log('  off: Success'),
    onBeforeEnable: refreshTraceOffset,
    onEnabled: () => console.log('  on:  Success'),
    failureHint: 're-enable it in T3 settings or rerun this script',
  });

  await waitForSettings(settingsPath, instanceId, origCommandPath);

  const probe = await waitForProbeSuccess(tracePath, traceOffset, opts.timeout, {
    expectedInstanceId: instanceId,
    expectedCommandPath: origCommandPath,
  });
  const probeNote = probe.verified
    ? ''
    : ' (corroborating only; trace did not confirm instance/binary identity)';
  console.log(
    `Gemini Task ACP restarted (${instanceId}): enabled=true, probe Success (${
      probe.durationMs ? Math.round(probe.durationMs) + 'ms' : 'ok'
    })${probeNote}`
  );
} catch (e) {
  console.error('ERROR: ' + (e?.message || e));
  exitCode = 1;
} finally {
  process.removeListener('SIGINT', onSigint);
  closeActiveWebSocket();
  revokeOnce();
}
process.exit(exitCode);
