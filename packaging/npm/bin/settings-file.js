"use strict";

// Atomic, concurrency-aware settings.json read/write helpers for setup/uninstall.

const fs = require("fs");
const path = require("path");
const crypto = require("crypto");

const SETTINGS_MAX_BYTES = 16 * 1024 * 1024;
const LOCK_BASENAME = "settings.json.gemini-task-acp.lock";
const LOCK_STALE_MS = 10 * 60 * 1000;

function isPlainObject(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function contentHash(rawText) {
  return crypto.createHash("sha256").update(rawText, "utf8").digest("hex");
}

function identityFromFstat(st) {
  return {
    dev: st.dev,
    ino: st.ino,
    size: st.size,
    mtimeMs: st.mtimeMs,
    uid: st.uid,
    mode: st.mode & 0o777,
  };
}

function identitiesMatch(a, b) {
  if (!a || !b) return false;
  return (
    a.dev === b.dev &&
    a.ino === b.ino &&
    a.size === b.size &&
    a.mtimeMs === b.mtimeMs &&
    a.uid === b.uid
  );
}

const MACOS_SYSTEM_ROOT_SYMLINKS = new Set(["/tmp", "/var", "/etc"]);

function isMacOSSystemRootSymlink(resolvedPath, st) {
  return (
    process.platform === "darwin" &&
    st.isSymbolicLink() &&
    MACOS_SYSTEM_ROOT_SYMLINKS.has(resolvedPath)
  );
}

function assertAncestorSymlinkSafety(targetPath, maxAncestors = 6) {
  const absolute = path.resolve(targetPath);
  let cursor = path.dirname(absolute);
  for (let depth = 0; depth < maxAncestors && cursor; depth++) {
    let st;
    try {
      st = fs.lstatSync(cursor);
    } catch (err) {
      if (err && err.code === "ENOENT") return;
      throw err;
    }
    const resolvedCursor = path.resolve(cursor);
    if (st.isSymbolicLink()) {
      if (!isMacOSSystemRootSymlink(resolvedCursor, st)) {
        throw new Error(`refusing symlink ancestor directory: ${cursor}`);
      }
    }
    const parent = path.dirname(cursor);
    if (parent === cursor) return;
    cursor = parent;
  }
}

function openReadonlyRegularFile(filePath) {
  const flags =
    fs.constants.O_RDONLY |
    (fs.constants.O_NOFOLLOW || 0) |
    (fs.constants.O_NONBLOCK || 0);
  const fd = fs.openSync(filePath, flags);
  const st = fs.fstatSync(fd);
  if (!st.isFile()) {
    fs.closeSync(fd);
    throw new Error(`refusing non-regular settings file: ${filePath}`);
  }
  if (typeof process.getuid === "function" && st.uid !== process.getuid()) {
    fs.closeSync(fd);
    throw new Error(`refusing foreign-owned settings file: ${filePath}`);
  }
  if (st.nlink !== 1) {
    fs.closeSync(fd);
    throw new Error(`refusing hardlinked settings file: ${filePath}`);
  }
  if (st.size > SETTINGS_MAX_BYTES) {
    fs.closeSync(fd);
    throw new Error(`refusing oversized settings file: ${filePath}`);
  }
  return { fd, st };
}

function readSettingsFile(settingsPath) {
  assertAncestorSymlinkSafety(settingsPath);
  const parent = path.dirname(settingsPath);
  try {
    const pst = fs.lstatSync(parent);
    if (pst.isSymbolicLink()) {
      throw new Error(`refusing symlink parent directory for settings: ${parent}`);
    }
  } catch (err) {
    if (!err || err.code !== "ENOENT") throw err;
  }

  let raw;
  let fileMode = 0o600;
  let identity = null;
  let contentSha = null;
  try {
    const lst = fs.lstatSync(settingsPath);
    if (lst.isSymbolicLink() || !lst.isFile()) {
      throw new Error(`refusing non-regular settings file: ${settingsPath}`);
    }
    if (typeof process.getuid === "function" && lst.uid !== process.getuid()) {
      throw new Error(`refusing foreign-owned settings file: ${settingsPath}`);
    }
    if (lst.nlink !== 1) {
      throw new Error(`refusing hardlinked settings file: ${settingsPath}`);
    }
    const opened = openReadonlyRegularFile(settingsPath);
    try {
      raw = fs.readFileSync(opened.fd, "utf8");
      fileMode = opened.st.mode & 0o777;
      identity = identityFromFstat(opened.st);
      contentSha = contentHash(raw);
    } finally {
      fs.closeSync(opened.fd);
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
    throw new Error(
      `existing ${settingsPath} is not valid JSON (${err.message}); refusing to modify it.`
    );
  }
  if (!isPlainObject(parsed)) {
    throw new Error(
      `existing ${settingsPath} does not contain a JSON object; refusing to modify it.`
    );
  }
  if (parsed.providerInstances !== undefined && !isPlainObject(parsed.providerInstances)) {
    throw new Error(
      `existing ${settingsPath} has a non-object "providerInstances" value; refusing to modify it.`
    );
  }
  return {
    existed: true,
    settings: parsed,
    rawText: raw,
    fileMode,
    identity,
    contentHash: contentSha,
  };
}

function captureLiveIdentity(settingsPath) {
  try {
    const opened = openReadonlyRegularFile(settingsPath);
    let raw;
    try {
      raw = fs.readFileSync(opened.fd, "utf8");
    } finally {
      fs.closeSync(opened.fd);
    }
    return {
      identity: identityFromFstat(opened.st),
      contentHash: contentHash(raw),
      rawText: raw,
      fileMode: opened.st.mode & 0o777,
    };
  } catch (err) {
    if (err && err.code === "ENOENT") return null;
    throw err;
  }
}

function revalidateUnchanged(settingsPath, readMeta) {
  if (!readMeta.rawText || !readMeta.identity || !readMeta.contentHash) return;
  const live = captureLiveIdentity(settingsPath);
  if (!live) {
    throw new Error(
      `settings file ${settingsPath} disappeared before write; refusing to overwrite concurrent changes`
    );
  }
  if (
    !identitiesMatch(readMeta.identity, live.identity) ||
    readMeta.contentHash !== live.contentHash
  ) {
    throw new Error(
      `settings file ${settingsPath} changed since it was read; refusing to overwrite external edits`
    );
  }
}

function readExistingLockPayload(lockPath) {
  const flags = fs.constants.O_RDONLY | (fs.constants.O_NOFOLLOW || 0);
  const fd = fs.openSync(lockPath, flags);
  try {
    const st = fs.fstatSync(fd);
    if (!st.isFile()) {
      throw new Error(`refusing non-regular settings lock file: ${lockPath}`);
    }
    if (typeof process.getuid === "function" && st.uid !== process.getuid()) {
      throw new Error(`refusing foreign-owned settings lock file: ${lockPath}`);
    }
    if (st.nlink !== 1) {
      throw new Error(`refusing hardlinked settings lock file: ${lockPath}`);
    }
    return fs.readFileSync(fd, "utf8");
  } finally {
    fs.closeSync(fd);
  }
}

function acquireSettingsLock(settingsDir, staleRetry = 0) {
  const lockPath = path.join(settingsDir, LOCK_BASENAME);
  const payload = JSON.stringify({
    pid: process.pid,
    startedAt: Date.now(),
  });
  try {
    const flags =
      fs.constants.O_WRONLY |
      fs.constants.O_CREAT |
      fs.constants.O_EXCL |
      (fs.constants.O_NOFOLLOW || 0);
    const fd = fs.openSync(lockPath, flags, 0o600);
    try {
      fs.writeFileSync(fd, payload, "utf8");
      fs.fsyncSync(fd);
    } finally {
      fs.closeSync(fd);
    }
    return {
      lockPath,
      release() {
        try {
          fs.unlinkSync(lockPath);
        } catch {}
      },
    };
  } catch (err) {
    if (!err || err.code !== "EEXIST") throw err;
    let raw;
    try {
      raw = readExistingLockPayload(lockPath);
    } catch (inspectErr) {
      if (inspectErr instanceof Error && inspectErr.message.startsWith("refusing")) {
        throw inspectErr;
      }
      throw new Error(
        `settings lock is held at ${lockPath}; concurrent setup/uninstall in progress`
      );
    }
    let meta;
    try {
      meta = JSON.parse(raw);
    } catch {
      throw new Error(
        `settings lock is held at ${lockPath}; concurrent setup/uninstall in progress`
      );
    }
    const stale =
      !isPlainObject(meta) ||
      typeof meta.startedAt !== "number" ||
      Date.now() - meta.startedAt > LOCK_STALE_MS;
    if (stale) {
      if (staleRetry >= 1) {
        throw new Error(
          `settings lock is held at ${lockPath}; concurrent setup/uninstall in progress`
        );
      }
      try {
        fs.unlinkSync(lockPath);
      } catch {}
      return acquireSettingsLock(settingsDir, staleRetry + 1);
    }
    throw new Error(`settings lock is held at ${lockPath}; concurrent setup/uninstall in progress`);
  }
}

function fsyncDirectory(dir) {
  const flags = fs.constants.O_RDONLY | (typeof fs.constants.O_DIRECTORY !== "undefined" ? fs.constants.O_DIRECTORY : 0);
  const fd = fs.openSync(dir, flags);
  try {
    fs.fsyncSync(fd);
  } finally {
    fs.closeSync(fd);
  }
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
        } catch {}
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

function rollbackFromBytes(settingsPath, bytes, fileMode) {
  const dir = path.dirname(settingsPath);
  const tmpPath = path.join(
    dir,
    `settings.json.rollback.${process.pid}.${crypto.randomBytes(6).toString("hex")}`
  );
  let fd;
  try {
    const flags =
      fs.constants.O_WRONLY |
      fs.constants.O_CREAT |
      fs.constants.O_EXCL |
      (fs.constants.O_NOFOLLOW || 0);
    fd = fs.openSync(tmpPath, flags, fileMode);
    fs.fchmodSync(fd, fileMode);
    fs.writeFileSync(fd, bytes, "utf8");
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    fd = undefined;
    fs.renameSync(tmpPath, settingsPath);
    fsyncDirectory(dir);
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

function atomicWriteSettingsText(settingsPath, text, readMeta = {}) {
  assertAncestorSymlinkSafety(settingsPath);
  const dir = path.dirname(settingsPath);
  fs.mkdirSync(dir, { recursive: true });
  const lock = acquireSettingsLock(dir);

  const hasExisting = Boolean(readMeta.rawText);
  const fileMode = readMeta.fileMode ?? 0o600;
  let backupPath = null;

  try {
    if (hasExisting) {
      revalidateUnchanged(settingsPath, readMeta);
      backupPath = createSecureBackup(settingsPath, readMeta.rawText);
    } else if (readMeta.existed === false) {
      const concurrent = captureLiveIdentity(settingsPath);
      if (concurrent) {
        throw new Error(
          `settings file ${settingsPath} was created concurrently; refusing to overwrite`
        );
      }
    }

    const tmpPath = path.join(
      dir,
      `settings.json.tmp.${process.pid}.${crypto.randomBytes(6).toString("hex")}`
    );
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
      fsyncDirectory(dir);

      const expectedHash = contentHash(text);
      const live = captureLiveIdentity(settingsPath);
      if (!live || live.contentHash !== expectedHash) {
        throw new Error(`post-write verification failed for ${settingsPath}`);
      }
    } catch (err) {
      if (fd !== undefined) {
        try {
          fs.closeSync(fd);
        } catch {}
      }
      try {
        fs.unlinkSync(tmpPath);
      } catch {}
      if (hasExisting && readMeta.rawText) {
        try {
          rollbackFromBytes(settingsPath, readMeta.rawText, fileMode);
        } catch (rollbackErr) {
          throw new Error(
            `${err.message}; rollback also failed: ${rollbackErr.message}`
          );
        }
      }
      throw err instanceof Error && err.message.includes("changed since")
        ? err
        : new Error(`failed to write ${settingsPath}: ${err.message}`);
    }
    return { backupPath };
  } finally {
    lock.release();
  }
}

module.exports = {
  SETTINGS_MAX_BYTES,
  isPlainObject,
  readSettingsFile,
  createSecureBackup,
  atomicWriteSettingsText,
  contentHash,
  captureLiveIdentity,
  revalidateUnchanged,
};