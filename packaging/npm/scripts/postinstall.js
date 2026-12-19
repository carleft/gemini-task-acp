#!/usr/bin/env node
"use strict";

// Downloads the universal macOS release into vendor/gemini-task-acp.
// package.json geminiTaskAcp.sha256 is preferred over the .sha256 asset.
// GEMINI_TASK_ACP_SKIP_DOWNLOAD=1 skips the download.
// GEMINI_TASK_ACP_RELEASE_BASE_URL overrides the GitHub release directory
// (no trailing asset name). http is allowed only for an explicit loopback base.

const crypto = require("crypto");
const { execFileSync } = require("child_process");
const fs = require("fs");
const http = require("http");
const https = require("https");
const os = require("os");
const path = require("path");
const { URL } = require("url");

const root = path.resolve(__dirname, "..");
const vendor = path.join(root, "vendor");
const RELEASE_HOST = "https://github.com/carleft/gemini-task-acp";
let helpURL = RELEASE_HOST + "/releases";

function releaseBase(version) {
  const override = process.env.GEMINI_TASK_ACP_RELEASE_BASE_URL;
  if (override && override.trim()) {
    return override.trim().replace(/\/+$/, "");
  }
  return RELEASE_HOST + "/releases/download/v" + version;
}

function joinURL(base, name) {
  return base.replace(/\/+$/, "") + "/" + name;
}

function isLoopbackHost(hostname) {
  const host = String(hostname || "")
    .replace(/^\[|\]$/g, "")
    .toLowerCase();
  return host === "localhost" || host === "127.0.0.1" || host === "::1";
}

function httpLoopbackAllowed() {
  const override = process.env.GEMINI_TASK_ACP_RELEASE_BASE_URL;
  if (!override || !override.trim()) {
    return false;
  }
  try {
    const parsed = new URL(override.trim());
    return parsed.protocol === "http:" && isLoopbackHost(parsed.hostname);
  } catch (err) {
    return false;
  }
}

function validateURL(urlString, previousProtocol) {
  const parsed = new URL(urlString);
  if (parsed.protocol !== "https:" && parsed.protocol !== "http:") {
    throw new Error("unsupported URL protocol: " + parsed.protocol);
  }
  if (previousProtocol === "https:" && parsed.protocol === "http:") {
    throw new Error("refusing https to http redirect: " + urlString);
  }
  if (parsed.protocol === "http:" && !(httpLoopbackAllowed() && isLoopbackHost(parsed.hostname))) {
    throw new Error("refusing http URL that is not an explicit loopback release base: " + urlString);
  }
  return parsed;
}

function transientError(message) {
  const err = new Error(message);
  err.transient = true;
  return err;
}

function rmQuiet(file) {
  try {
    fs.rmSync(file, { force: true });
  } catch (err) {
    // The partial download is already gone.
  }
}

function requestOnce(url, dest, remaining, previousProtocol) {
  return new Promise((resolve, reject) => {
    let parsed;
    try {
      parsed = validateURL(url, previousProtocol);
    } catch (err) {
      reject(err);
      return;
    }
    const lib = parsed.protocol === "https:" ? https : http;
    let settled = false;
    let out = null;
    let req = null;
    function fail(err) {
      if (settled) {
        return;
      }
      settled = true;
      if (out) {
        out.destroy();
      }
      if (req) {
        req.destroy();
      }
      reject(err);
    }
    function succeed() {
      if (settled) {
        return;
      }
      settled = true;
      resolve();
    }
    req = lib.get(
      url,
      { headers: { "User-Agent": "gemini-task-acp-install" } },
      (res) => {
        res.on("error", (err) => {
          fail(transientError("download response error for " + url + ": " + err.message));
        });
        res.on("aborted", () => {
          fail(transientError("download aborted: " + url));
        });
        const status = res.statusCode || 0;
        if (status >= 300 && status < 400 && res.headers.location) {
          res.resume();
          if (remaining <= 0) {
            fail(new Error("too many redirects downloading " + url));
            return;
          }
          let next;
          try {
            const location = Array.isArray(res.headers.location)
              ? res.headers.location[0]
              : res.headers.location;
            next = new URL(location, url).toString();
            validateURL(next, parsed.protocol);
          } catch (err) {
            fail(err);
            return;
          }
          settled = true;
          requestOnce(next, dest, remaining - 1, parsed.protocol).then(resolve, reject);
          return;
        }
        if (status >= 500 && status <= 599) {
          res.resume();
          fail(transientError("HTTP " + status + " downloading " + url));
          return;
        }
        if (status !== 200) {
          res.resume();
          fail(new Error("HTTP " + status + " downloading " + url));
          return;
        }
        out = fs.createWriteStream(dest);
        res.pipe(out);
        out.on("finish", () => {
          out.close((err) => {
            if (err) {
              fail(err);
              return;
            }
            succeed();
          });
        });
        out.on("error", (err) => {
          res.destroy();
          fail(err);
        });
      }
    );
    req.setTimeout(120000, () => {
      req.destroy(transientError("timed out downloading " + url));
    });
    req.on("error", (err) => {
      if (err && err.transient) {
        fail(err);
        return;
      }
      fail(transientError(err && err.message ? err.message : "download failed: " + url));
    });
  });
}

async function download(url, dest, redirectsLeft, retriesLeft) {
  const remaining = redirectsLeft == null ? 5 : redirectsLeft;
  const retries = retriesLeft == null ? 2 : retriesLeft;
  try {
    await requestOnce(url, dest, remaining, null);
  } catch (err) {
    if (retries > 0 && err && err.transient) {
      rmQuiet(dest);
      return download(url, dest, remaining, retries - 1);
    }
    throw err;
  }
}

function sha256File(file) {
  return new Promise((resolve, reject) => {
    const hash = crypto.createHash("sha256");
    const input = fs.createReadStream(file);
    input.on("error", reject);
    input.on("data", (chunk) => hash.update(chunk));
    input.on("end", () => resolve(hash.digest("hex")));
  });
}

function sameHash(expected, actual) {
  const left = Buffer.from(expected, "hex");
  const right = Buffer.from(actual, "hex");
  if (left.length !== right.length) {
    return false;
  }
  return crypto.timingSafeEqual(left, right);
}

async function install() {
  if (process.env.GEMINI_TASK_ACP_SKIP_DOWNLOAD === "1") {
    console.log(
      "gemini-task-acp: skipping native binary download (GEMINI_TASK_ACP_SKIP_DOWNLOAD=1)."
    );
    return;
  }
  if (process.platform !== "darwin") {
    console.warn(
      "gemini-task-acp: skipping native binary download. This package installs a macOS binary only (current platform: " +
        process.platform +
        ")."
    );
    return;
  }

  const pkg = JSON.parse(fs.readFileSync(path.join(root, "package.json"), "utf8"));
  const version = pkg.version;
  const asset = "gemini-task-acp-v" + version + "-darwin-universal.tar.gz";
  const base = releaseBase(version);
  helpURL = joinURL(base, asset);
  const pinned = pkg.geminiTaskAcp?.sha256;
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "gemini-task-acp-"));
  try {
    const tarPath = path.join(tmp, asset);
    await download(joinURL(base, asset), tarPath);
    let expected;
    if (typeof pinned === "string" && pinned.trim()) {
      expected = pinned.trim().toLowerCase();
    } else {
      const shaPath = path.join(tmp, asset + ".sha256");
      await download(joinURL(base, asset + ".sha256"), shaPath);
      expected = fs.readFileSync(shaPath, "utf8").trim().split(/\s+/)[0].toLowerCase();
    }
    if (!/^[0-9a-f]{64}$/.test(expected)) {
      throw new Error("release checksum is not a SHA256 digest");
    }
    const actual = await sha256File(tarPath);
    if (!sameHash(expected, actual)) {
      throw new Error(
        "SHA256 mismatch for " + asset + " (expected " + expected + ", got " + actual + ")"
      );
    }
    const extractDir = path.join(tmp, "extract");
    fs.mkdirSync(extractDir);
    execFileSync("tar", ["-xzf", tarPath, "-C", extractDir, "gemini-task-acp"], { stdio: "pipe" });
    const extracted = path.join(extractDir, "gemini-task-acp");
    let info;
    try {
      info = fs.lstatSync(extracted);
    } catch (err) {
      if (err && err.code === "ENOENT") {
        throw new Error("archive did not contain gemini-task-acp at its root");
      }
      throw err;
    }
    if (!info.isFile()) {
      throw new Error("archive entry gemini-task-acp is not a regular file");
    }
    fs.mkdirSync(vendor, { recursive: true });
    const dest = path.join(vendor, "gemini-task-acp");
    const staging = path.join(vendor, ".gemini-task-acp." + process.pid + ".partial");
    try {
      fs.copyFileSync(extracted, staging);
      fs.chmodSync(staging, 0o755);
      fs.renameSync(staging, dest);
    } catch (err) {
      try {
        fs.rmSync(staging, { force: true });
      } catch (cleanupErr) {
        // The partial install file could not be removed.
      }
      throw err;
    }
    console.log("gemini-task-acp: installed " + dest);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

install().catch((err) => {
  const detail = err && err.message ? err.message : String(err);
  console.error("gemini-task-acp: " + detail);
  console.error("Tip: download the macOS release by hand and place the gemini-task-acp executable in");
  console.error("  " + path.join(vendor, "gemini-task-acp"));
  console.error("or set GEMINI_TASK_ACP_BIN. Set GEMINI_TASK_ACP_SKIP_DOWNLOAD=1 to skip this step.");
  console.error("Release asset: " + helpURL);
  process.exit(1);
});
