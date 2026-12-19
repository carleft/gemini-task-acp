#!/usr/bin/env python3
"""Render the npm wrapper and Homebrew formula from packaging templates."""

from __future__ import annotations

import argparse
import hashlib
import http.server
import json
import os
import re
import select
import shutil
import signal
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
NPM_SRC = ROOT / "packaging" / "npm"
FORMULA_TMPL = ROOT / "packaging" / "homebrew" / "gemini-task-acp.rb.tmpl"
# SemVer 2.0.0. Hyphens are allowed inside prerelease and build identifiers.
# Empty identifiers, consecutive dots, and leading zeros on numeric identifiers are not.
VERSION_RE = re.compile(
    r"(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)"
    r"(?:-((?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)"
    r"(?:\.(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*))?"
    r"(?:\+([0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*))?"
)
SHA_RE = re.compile(r"[0-9a-f]{64}")


def die(message: str) -> None:
    raise SystemExit("render-packaging: " + message)


def normalize_version(raw: str) -> str:
    version = raw.strip()
    if version.startswith("v"):
        version = version[1:]
    if VERSION_RE.fullmatch(version) is None:
        die("version must be semver, got %r" % (raw,))
    return version


def normalize_sha256(raw: str) -> str:
    token = raw.strip().split()
    if not token:
        die("missing sha256")
    digest = token[0].lower()
    if SHA_RE.fullmatch(digest) is None:
        die("sha256 must be 64 hex characters")
    return digest


def render_text(template: str, version: str, sha256: str) -> str:
    rendered = template.replace("{{VERSION}}", version).replace("{{SHA256}}", sha256)
    if "{{" in rendered or "}}" in rendered:
        die("unreplaced template placeholder")
    return rendered


def reset_dir(path: Path) -> None:
    if path.exists():
        shutil.rmtree(path)
    path.mkdir(parents=True)


def render_tree(out: Path, version: str, sha256: str) -> None:
    npm_out = out / "npm"
    brew_out = out / "homebrew"
    reset_dir(npm_out)
    reset_dir(brew_out)

    package_json = render_text(
        (NPM_SRC / "package.json.tmpl").read_text(encoding="utf-8"), version, sha256
    )
    json.loads(package_json)
    (npm_out / "package.json").write_text(package_json, encoding="utf-8")
    for name in ("bin", "scripts"):
        shutil.copytree(NPM_SRC / name, npm_out / name)
    for copied in (
        npm_out / "bin" / "gemini-task-acp.js",
        npm_out / "scripts" / "postinstall.js",
    ):
        copied.chmod(copied.stat().st_mode | 0o755)

    formula = render_text(FORMULA_TMPL.read_text(encoding="utf-8"), version, sha256)
    (brew_out / "gemini-task-acp.rb").write_text(formula, encoding="utf-8")


def expect(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit("self-test: " + message)


def run_node(script: Path, args: list, env: dict, timeout: int = 10) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["node", str(script), *args],
        capture_output=True,
        text=True,
        env=env,
        timeout=timeout,
        check=False,
    )


def rejects_version(raw: str) -> None:
    try:
        normalize_version(raw)
    except SystemExit as exc:
        expect("semver" in str(exc), "rejected %r (%s)" % (raw, exc))
        return
    raise SystemExit("self-test: accepted invalid version %r" % (raw,))


def self_test() -> int:
    expect(normalize_version("v1.2.3-rc-1") == "1.2.3-rc-1", "semver prerelease hyphen")
    expect(normalize_version("1.2.3+build-1") == "1.2.3+build-1", "semver build metadata hyphen")
    expect(normalize_version("1.2.3-rc.1+build.5") == "1.2.3-rc.1+build.5", "semver prerelease and build")
    expect(normalize_version("1.2.3-0") == "1.2.3-0", "numeric prerelease zero")
    for bad_version in ("1.2.3-rc..1", "1.2.3-", "1.2.3+", "1.2.3-.", "01.2.3", "1.02.3", "1.2.3-01"):
        rejects_version(bad_version)

    version = "9.9.9"
    httpd = None
    thread = None
    with tempfile.TemporaryDirectory(prefix="gemini-task-acp-packaging-") as tmp:
        root = Path(tmp)
        stage = root / "stage"
        stage.mkdir()
        fixture = stage / "gemini-task-acp"
        fixture.write_text("#!/bin/sh\necho \"fixture-bin $*\"\n", encoding="utf-8")
        fixture.chmod(0o755)
        archive_name = "gemini-task-acp-v%s-darwin-universal.tar.gz" % version
        archive = root / "www" / archive_name
        archive.parent.mkdir()
        subprocess.run(
            ["tar", "-czf", str(archive), "-C", str(stage), "gemini-task-acp"],
            check=True,
            env={**os.environ, "COPYFILE_DISABLE": "1"},
        )
        listing = subprocess.run(
            ["tar", "-tzf", str(archive)],
            check=True,
            capture_output=True,
            text=True,
        )
        expect(
            [line for line in listing.stdout.splitlines() if line and not line.startswith("._")]
            == ["gemini-task-acp"],
            "fixture archive layout: %r" % (listing.stdout,),
        )
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        sha_file = root / "www" / (archive_name + ".sha256")
        sha_file.write_text("%s  %s\n" % (digest, archive_name), encoding="utf-8")

        out = root / "out"
        render_tree(out, version, digest)
        stale = out / "homebrew" / "stale.rb"
        stale.write_text("stale\n", encoding="utf-8")
        render_tree(out, version, digest)
        expect(not stale.exists(), "brew_out was not cleaned before rendering")
        package_path = out / "npm" / "package.json"
        original_package = package_path.read_text(encoding="utf-8")
        package = json.loads(original_package)
        expect(package["name"] == "gemini-task-acp", "package name")
        expect(package["version"] == version, "package version")
        expect(package.get("geminiTaskAcp", {}).get("sha256") == digest, "pinned sha256")
        expect(package["os"] == ["darwin"], "package os")
        expect(package["bin"] == {"gemini-task-acp": "bin/gemini-task-acp.js"}, "package bin")
        expect(package["scripts"]["postinstall"] == "node scripts/postinstall.js", "postinstall")
        expect(package["engines"]["node"] == ">=18", "engines")
        expect("carleft/gemini-task-acp" in package["repository"]["url"], "repository")
        expect(package.get("license"), "license")
        expect(package.get("keywords"), "keywords")
        expect("{{" not in json.dumps(package), "leftover package placeholder")

        formula = (out / "homebrew" / "gemini-task-acp.rb").read_text(encoding="utf-8")
        expect(version in formula and digest in formula, "formula substitutions")
        expect("{{" not in formula, "leftover formula placeholder")
        expect("depends_on macos: :sonoma" in formula, "depends_on macos: :sonoma")
        expect('bin.install "gemini-task-acp"' in formula, "bin.install")
        expect("gemini-task-acp doctor" in formula, "doctor caveat")
        expect("test do" in formula and "--version" in formula, "formula test")

        wrapper = out / "npm" / "bin" / "gemini-task-acp.js"
        postinstall = out / "npm" / "scripts" / "postinstall.js"
        subprocess.run(["node", "--check", str(wrapper)], check=True)
        subprocess.run(["node", "--check", str(postinstall)], check=True)

        fake = root / "fake-bin"
        fake.write_text(
            "#!/bin/sh\n"
            "if [ \"$1\" = \"--fail\" ]; then\n"
            "  echo nope >&2\n"
            "  exit 3\n"
            "fi\n"
            "if [ \"$1\" = \"--sleep\" ]; then\n"
            "  trap 'echo got-term; exit 0' TERM\n"
            "  trap 'echo got-hup; exit 0' HUP\n"
            "  echo ready\n"
            "  while true; do sleep 0.2; done\n"
            "fi\n"
            "echo \"fake-ok $*\"\n",
            encoding="utf-8",
        )
        fake.chmod(0o755)
        env = os.environ.copy()
        env["GEMINI_TASK_ACP_BIN"] = str(fake)
        ok = run_node(wrapper, ["--version"], env)
        expect(ok.returncode == 0, "wrapper exit %s %s" % (ok.returncode, ok.stderr))
        expect("fake-ok" in ok.stdout and "--version" in ok.stdout, "wrapper stdout %r" % (ok.stdout,))
        failed = run_node(wrapper, ["--fail"], env)
        expect(failed.returncode == 3, "wrapper did not forward exit 3 (%s)" % (failed.returncode,))
        expect("nope" in failed.stderr, "wrapper stderr %r" % (failed.stderr,))

        missing_env = os.environ.copy()
        missing_env["GEMINI_TASK_ACP_BIN"] = str(root / "missing-bin")
        missing = run_node(wrapper, [], missing_env)
        expect(missing.returncode != 0, "missing binary should fail")
        expect("not found" in missing.stderr, "missing binary stderr %r" % (missing.stderr,))

        sleep_env = os.environ.copy()
        sleep_env["GEMINI_TASK_ACP_BIN"] = str(fake)
        proc = subprocess.Popen(
            ["node", str(wrapper), "--sleep"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=sleep_env,
            text=True,
        )
        assert proc.stdout is not None
        readable, _, _ = select.select([proc.stdout], [], [], 5)
        if not readable:
            proc.kill()
            raise SystemExit("self-test: signal fixture produced no output")
        ready = proc.stdout.readline()
        expect("ready" in ready, "signal fixture ready line %r" % (ready,))
        proc.send_signal(signal.SIGTERM)
        try:
            out_text, err_text = proc.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            raise SystemExit("self-test: signal forward timed out")
        expect("got-term" in out_text, "SIGTERM was not forwarded (%r %r)" % (out_text, err_text))

        hup_proc = subprocess.Popen(
            ["node", str(wrapper), "--sleep"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=sleep_env,
            text=True,
        )
        assert hup_proc.stdout is not None
        readable, _, _ = select.select([hup_proc.stdout], [], [], 5)
        if not readable:
            hup_proc.kill()
            raise SystemExit("self-test: SIGHUP fixture produced no output")
        hup_ready = hup_proc.stdout.readline()
        expect("ready" in hup_ready, "SIGHUP fixture ready line %r" % (hup_ready,))
        hup_proc.send_signal(signal.SIGHUP)
        try:
            hup_out, hup_err = hup_proc.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            hup_proc.kill()
            raise SystemExit("self-test: SIGHUP forward timed out")
        expect("got-hup" in hup_out, "SIGHUP was not forwarded (%r %r)" % (hup_out, hup_err))

        sleep_bin = "/bin/sleep"
        expect(os.path.isfile(sleep_bin), "missing /bin/sleep")
        status_env = os.environ.copy()
        status_env["GEMINI_TASK_ACP_BIN"] = sleep_bin
        status_proc = subprocess.Popen(
            ["node", str(wrapper), "30"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            env=status_env,
            text=True,
        )
        child_pid = ""
        deadline = time.time() + 5
        while time.time() < deadline:
            listing = subprocess.run(
                ["pgrep", "-P", str(status_proc.pid)],
                capture_output=True,
                text=True,
                check=False,
            )
            if listing.returncode == 0 and listing.stdout.strip():
                child_pid = listing.stdout.strip().splitlines()[0]
                break
            time.sleep(0.05)
        if not child_pid:
            status_proc.kill()
            raise SystemExit("self-test: signal-status child did not start")
        status_proc.send_signal(signal.SIGHUP)
        try:
            status_code = status_proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            status_proc.kill()
            raise SystemExit("self-test: signal-status exit timed out")
        expect(
            status_code == 128 + signal.SIGHUP,
            "SIGHUP exit %s, expected %s" % (status_code, 128 + signal.SIGHUP),
        )
        still = subprocess.run(["ps", "-p", child_pid], capture_output=True, text=True, check=False)
        expect(still.returncode != 0, "SIGHUP was not delivered to the child")

        skip_env = os.environ.copy()
        skip_env["GEMINI_TASK_ACP_SKIP_DOWNLOAD"] = "1"
        skipped = subprocess.run(
            ["node", str(postinstall)],
            cwd=out / "npm",
            capture_output=True,
            text=True,
            env=skip_env,
            check=False,
        )
        expect(skipped.returncode == 0, "skip download failed: %s" % (skipped.stderr,))
        expect("skipping" in skipped.stdout.lower(), "skip stdout %r" % (skipped.stdout,))
        expect(not (out / "npm" / "vendor").exists(), "skip created vendor/")

        class Handler(http.server.SimpleHTTPRequestHandler):
            def __init__(self, *args, **kwargs):
                super().__init__(*args, directory=str(archive.parent), **kwargs)

            def do_GET(self):  # noqa: N802 - BaseHTTPRequestHandler API
                if self.path.startswith("/redirect/"):
                    self.send_response(302)
                    self.send_header("Location", self.path[len("/redirect") :])
                    self.end_headers()
                    return
                super().do_GET()

            def log_message(self, fmt, *args):
                return

        httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        port = httpd.server_address[1]
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        time.sleep(0.05)
        base = "http://127.0.0.1:%s" % port
        installed = out / "npm" / "vendor" / "gemini-task-acp"

        def clear_vendor() -> None:
            vendor_dir = out / "npm" / "vendor"
            if vendor_dir.exists():
                shutil.rmtree(vendor_dir)

        def run_postinstall(env: dict, timeout: int = 30) -> subprocess.CompletedProcess:
            return subprocess.run(
                ["node", str(postinstall)],
                cwd=out / "npm",
                capture_output=True,
                text=True,
                env=env,
                check=False,
                timeout=timeout,
            )

        def write_package(data: dict) -> None:
            package_path.write_text(json.dumps(data), encoding="utf-8")

        loop_env = os.environ.copy()
        loop_env.pop("GEMINI_TASK_ACP_SKIP_DOWNLOAD", None)
        loop_env.pop("GEMINI_TASK_ACP_BIN", None)
        loop_env["GEMINI_TASK_ACP_RELEASE_BASE_URL"] = base
        tls = None
        try:
            wrong = json.loads(original_package)
            wrong["geminiTaskAcp"]["sha256"] = "0" * 64
            write_package(wrong)
            sha_file.write_text("%s  %s\n" % (digest, archive_name), encoding="utf-8")
            bad_pin = run_postinstall(loop_env)
            expect(bad_pin.returncode != 0, "wrong pinned checksum should fail")
            expect("SHA256 mismatch" in bad_pin.stderr, "wrong pin stderr %r" % (bad_pin.stderr,))
            expect("Tip:" in bad_pin.stderr, "missing download tip")
            expect(not installed.exists(), "wrong pin installed a binary")

            package_path.write_text(original_package, encoding="utf-8")
            sha_file.unlink()
            redirect_env = loop_env.copy()
            redirect_env["GEMINI_TASK_ACP_RELEASE_BASE_URL"] = base + "/redirect"
            pinned = run_postinstall(redirect_env)
            expect(
                pinned.returncode == 0,
                "pinned install failed without sidecar: %s %s" % (pinned.stdout, pinned.stderr),
            )
            expect(installed.is_file(), "pinned install did not write the vendor binary")
            expect(installed.stat().st_mode & 0o111, "pinned vendor binary is not executable")
            clear_vendor()

            unpinned = json.loads(original_package)
            unpinned.pop("geminiTaskAcp", None)
            write_package(unpinned)
            sha_file.write_text("%s  %s\n" % ("0" * 64, archive_name), encoding="utf-8")
            bad_side = run_postinstall(loop_env)
            expect(bad_side.returncode != 0, "unpinned bad sidecar should fail")
            expect("SHA256 mismatch" in bad_side.stderr, "unpinned sidecar stderr %r" % (bad_side.stderr,))
            expect(not installed.exists(), "unpinned bad sidecar installed a binary")

            sha_file.write_text("%s  %s\n" % (digest, archive_name), encoding="utf-8")
            fallback = run_postinstall(loop_env)
            expect(
                fallback.returncode == 0,
                "unpinned install failed: %s %s" % (fallback.stdout, fallback.stderr),
            )
            expect(installed.is_file(), "unpinned install did not write the vendor binary")
            expect(installed.stat().st_mode & 0o111, "unpinned vendor binary is not executable")
            clear_vendor()
            package_path.write_text(original_package, encoding="utf-8")

            clean_env = os.environ.copy()
            clean_env.pop("GEMINI_TASK_ACP_BIN", None)
            # Reinstall from the pin so the wrapper test uses the production path.
            sha_file.unlink()
            again = run_postinstall(loop_env)
            expect(again.returncode == 0, "reinstall failed: %s %s" % (again.stdout, again.stderr))
            ran = run_node(wrapper, ["--version"], clean_env)
            expect(ran.returncode == 0, "installed wrapper failed: %s" % (ran.stderr,))
            expect("fixture-bin" in ran.stdout, "installed wrapper stdout %r" % (ran.stdout,))
            clear_vendor()

            public_env = os.environ.copy()
            public_env.pop("GEMINI_TASK_ACP_SKIP_DOWNLOAD", None)
            public_env["GEMINI_TASK_ACP_RELEASE_BASE_URL"] = "http://example.com/releases"
            public = run_postinstall(public_env, timeout=15)
            expect(public.returncode != 0, "public http should fail")
            expect("loopback" in public.stderr, "public http stderr %r" % (public.stderr,))
            expect(not installed.exists(), "public http installed a binary")

            cert_dir = root / "cert"
            cert_dir.mkdir()
            cert_file = cert_dir / "cert.pem"
            key_file = cert_dir / "key.pem"
            subprocess.run(
                [
                    "openssl",
                    "req",
                    "-x509",
                    "-newkey",
                    "rsa:2048",
                    "-keyout",
                    str(key_file),
                    "-out",
                    str(cert_file),
                    "-days",
                    "1",
                    "-nodes",
                    "-subj",
                    "/CN=127.0.0.1",
                ],
                check=True,
                capture_output=True,
            )

            class DowngradeHandler(http.server.BaseHTTPRequestHandler):
                def do_GET(self):  # noqa: N802 - BaseHTTPRequestHandler API
                    location = "http://127.0.0.1:%s%s" % (port, self.path)
                    self.send_response(302)
                    self.send_header("Location", location)
                    self.end_headers()

                def log_message(self, fmt, *args):
                    return

            tls_server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), DowngradeHandler)
            try:
                context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                context.load_cert_chain(str(cert_file), str(key_file))
                tls_server.socket = context.wrap_socket(tls_server.socket, server_side=True)
            except Exception:
                tls_server.server_close()
                raise
            tls_thread = threading.Thread(target=tls_server.serve_forever, daemon=True)
            tls_thread.start()
            tls = tls_server
            tls_port = tls.server_address[1]
            time.sleep(0.05)
            down_env = os.environ.copy()
            down_env.pop("GEMINI_TASK_ACP_SKIP_DOWNLOAD", None)
            down_env["GEMINI_TASK_ACP_RELEASE_BASE_URL"] = "https://127.0.0.1:%s" % tls_port
            down_env["NODE_TLS_REJECT_UNAUTHORIZED"] = "0"
            downgraded = run_postinstall(down_env)
            expect(downgraded.returncode != 0, "https to http redirect should fail")
            expect(
                "https to http" in downgraded.stderr,
                "downgrade stderr %r" % (downgraded.stderr,),
            )
            expect(not installed.exists(), "https to http redirect installed a binary")
        finally:
            if tls is not None:
                tls.shutdown()
                tls.server_close()
            httpd.shutdown()
            httpd.server_close()
    print("self-test ok")
    return 0


def parse_args(argv: list) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Render npm and Homebrew packaging.")
    parser.add_argument("--version", help="semver, with or without a leading v")
    parser.add_argument("--sha256", help="hex SHA256 of the universal tarball, or a shasum line")
    parser.add_argument("--out", help="output directory (writes npm/ and homebrew/)")
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="render into a temp directory and exercise the wrapper",
    )
    return parser.parse_args(argv)


def main(argv: list) -> int:
    args = parse_args(argv)
    if args.self_test:
        return self_test()
    if not args.version or not args.sha256 or not args.out:
        die("require --version, --sha256, and --out (or pass --self-test)")
    render_tree(Path(args.out), normalize_version(args.version), normalize_sha256(args.sha256))
    print(args.out)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
