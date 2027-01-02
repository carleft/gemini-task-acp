#!/usr/bin/env python3
"""Render the self-contained npm package from packaging templates."""

from __future__ import annotations

import argparse
import json
import os
import re
import select
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
NPM_SRC = ROOT / "packaging" / "npm"
ROOT_LICENSE = ROOT / "LICENSE"
ROOT_README = ROOT / "README.md"
# SemVer 2.0.0. Hyphens are allowed inside prerelease and build identifiers.
# Empty identifiers, consecutive dots, and leading zeros on numeric identifiers are not.
VERSION_RE = re.compile(
    r"(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)"
    r"(?:-((?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)"
    r"(?:\.(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*))?"
    r"(?:\+([0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*))?"
)
def die(message: str) -> None:
    raise SystemExit("render-packaging: " + message)


def normalize_version(raw: str) -> str:
    version = raw.strip()
    if version.startswith("v"):
        version = version[1:]
    if VERSION_RE.fullmatch(version) is None:
        die("version must be semver, got %r" % (raw,))
    return version


def validate_binary(path: Path) -> Path:
    if path.is_symlink() and not path.exists():
        die("binary is a broken symlink: %s" % (path,))
    if not path.exists():
        die("binary not found: %s" % (path,))
    try:
        st = path.stat()
    except OSError as exc:
        die("cannot stat binary %s: %s" % (path, exc))
    if not stat.S_ISREG(st.st_mode):
        die("binary must be a regular file, got: %s" % (path,))
    return path


def run_tool(args: list[str]) -> subprocess.CompletedProcess:
    try:
        return subprocess.run(args, capture_output=True, text=True, check=False)
    except FileNotFoundError:
        die("required tool not found: %s" % args[0])


def validate_macos_binary(path: Path) -> Path:
    file_result = run_tool(["file", "-b", str(path)])
    if file_result.returncode != 0 or "Mach-O" not in file_result.stdout:
        die("binary must be a Mach-O executable: %s" % (path,))

    lipo_result = run_tool(["lipo", "-archs", str(path)])
    if lipo_result.returncode != 0:
        die("cannot inspect binary architectures: %s" % (path,))
    archs = set(lipo_result.stdout.split())
    missing = {"arm64", "x86_64"} - archs
    if missing:
        die(
            "binary must be universal (arm64 + x86_64); missing %s: %s"
            % (", ".join(sorted(missing)), path)
        )

    sign_result = run_tool(["codesign", "--verify", "--strict", str(path)])
    if sign_result.returncode != 0:
        detail = sign_result.stderr.strip() or sign_result.stdout.strip()
        die(
            "binary signature verification failed: %s%s"
            % (path, (": " + detail) if detail else "")
        )
    return path


def render_text(template: str, version: str) -> str:
    rendered = template.replace("{{VERSION}}", version)
    if "{{" in rendered or "}}" in rendered:
        die("unreplaced template placeholder")
    return rendered


def reset_dir(path: Path) -> None:
    if path.exists():
        shutil.rmtree(path)
    path.mkdir(parents=True)


def render_tree(out: Path, version: str, binary: Path, validate_macos: bool = True) -> None:
    src_bin = validate_binary(binary)
    if validate_macos:
        validate_macos_binary(src_bin)
    if not ROOT_LICENSE.is_file():
        die("missing root LICENSE file: %s" % (ROOT_LICENSE,))
    if not ROOT_README.is_file():
        die("missing root README.md file: %s" % (ROOT_README,))

    npm_out = out / "npm"
    reset_dir(npm_out)

    package_json = render_text(
        (NPM_SRC / "package.json.tmpl").read_text(encoding="utf-8"), version
    )
    json.loads(package_json)
    (npm_out / "package.json").write_text(package_json, encoding="utf-8")

    shutil.copytree(NPM_SRC / "bin", npm_out / "bin")
    wrapper = npm_out / "bin" / "gemini-task-acp.js"
    wrapper.chmod(0o755)

    vendor_dir = npm_out / "vendor"
    vendor_dir.mkdir(parents=True, exist_ok=True)
    vendor_bin = vendor_dir / "gemini-task-acp"
    shutil.copyfile(src_bin, vendor_bin)
    vendor_bin.chmod(0o755)

    shutil.copyfile(ROOT_LICENSE, npm_out / "LICENSE")
    shutil.copyfile(ROOT_README, npm_out / "README.md")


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


def rejects_binary(path: Path, expected_substring: str) -> None:
    try:
        validate_binary(path)
    except SystemExit as exc:
        expect(
            expected_substring in str(exc),
            "rejected binary %s (%s)" % (path, exc),
        )
        return
    raise SystemExit("self-test: accepted invalid binary %s" % (path,))


def rejects_macos_binary(path: Path, expected_substring: str) -> None:
    try:
        validate_macos_binary(path)
    except SystemExit as exc:
        expect(
            expected_substring in str(exc),
            "rejected macOS binary %s (%s)" % (path, exc),
        )
        return
    raise SystemExit("self-test: accepted invalid macOS binary %s" % (path,))


def self_test() -> int:
    expect(normalize_version("v1.2.3-rc-1") == "1.2.3-rc-1", "semver prerelease hyphen")
    expect(normalize_version("1.2.3+build-1") == "1.2.3+build-1", "semver build metadata hyphen")
    expect(normalize_version("1.2.3-rc.1+build.5") == "1.2.3-rc.1+build.5", "semver prerelease and build")
    expect(normalize_version("1.2.3-0") == "1.2.3-0", "numeric prerelease zero")
    for bad_version in ("1.2.3-rc..1", "1.2.3-", "1.2.3+", "1.2.3-.", "01.2.3", "1.02.3", "1.2.3-01"):
        rejects_version(bad_version)

    version = "9.9.9"
    with tempfile.TemporaryDirectory(prefix="gemini-task-acp-packaging-") as tmp:
        root = Path(tmp)

        # Validate --binary rejection cases.
        rejects_binary(root / "does-not-exist", "not found")
        dir_path = root / "a-dir"
        dir_path.mkdir()
        rejects_binary(dir_path, "regular file")
        broken_link = root / "broken-link"
        broken_link.symlink_to(root / "missing-target")
        rejects_binary(broken_link, "broken symlink")

        bundled_fixture = root / "fixture-bin"
        bundled_fixture.write_text(
            "#!/bin/sh\n"
            "if [ \"$1\" = \"--fail\" ]; then\n"
            "  echo bundled-nope >&2\n"
            "  exit 4\n"
            "fi\n"
            "echo \"bundled-bin $*\"\n",
            encoding="utf-8",
        )
        # Intentionally leave source non-executable to confirm render_tree sets 0o755.
        bundled_fixture.chmod(0o644)
        rejects_macos_binary(bundled_fixture, "Mach-O")
        out = root / "out"
        render_tree(out, version, bundled_fixture, validate_macos=False)
        stale = out / "npm" / "stale.txt"
        stale.write_text("stale\n", encoding="utf-8")
        render_tree(out, version, bundled_fixture, validate_macos=False)
        expect(not stale.exists(), "npm_out was not cleaned before rendering")

        npm_dir = out / "npm"
        package = json.loads((npm_dir / "package.json").read_text(encoding="utf-8"))
        expect(package["name"] == "gemini-task-acp", "package name")
        expect(package["version"] == version, "package version")
        expect(package.get("license") == "SEE LICENSE IN LICENSE", "package license")
        expect(package.get("author") == "Carl Zuo", "package author")
        expect("geminiTaskAcp" not in package, "unexpected geminiTaskAcp field")
        expect("scripts" not in package, "unexpected scripts field")
        expect(package["os"] == ["darwin"], "package os")
        expect(package.get("cpu") == ["arm64", "x64"], "package cpu")
        expect(package["bin"] == {"gemini-task-acp": "bin/gemini-task-acp.js"}, "package bin")
        expect(package["files"] == ["bin", "vendor", "LICENSE"], "package files")
        expect(package["engines"]["node"] == ">=18", "engines")
        expect("carleft/gemini-task-acp" in package["repository"]["url"], "repository")
        expect(package.get("keywords"), "keywords")
        expect("{{" not in json.dumps(package), "leftover package placeholder")

        vendor_bin = npm_dir / "vendor" / "gemini-task-acp"
        expect(vendor_bin.is_file(), "missing bundled vendor/gemini-task-acp")
        expect(stat.S_IMODE(vendor_bin.stat().st_mode) == 0o755, "vendor binary mode must be 0755")
        expect(not (npm_dir / "scripts").exists(), "unexpected npm scripts directory")
        expect((npm_dir / "LICENSE").is_file(), "missing LICENSE in npm package")
        expect("MITNC-1.0" in (npm_dir / "LICENSE").read_text(encoding="utf-8"), "LICENSE must contain MITNC-1.0")
        expect((npm_dir / "README.md").is_file(), "missing README.md in npm package")

        wrapper = npm_dir / "bin" / "gemini-task-acp.js"
        subprocess.run(["node", "--check", str(wrapper)], check=True)
        t3_rpc_script = npm_dir / "bin" / "t3-rpc.js"
        expect(t3_rpc_script.is_file(), "missing bin/t3-rpc.js")
        subprocess.run(["node", "--check", str(t3_rpc_script)], check=True)
        settings_file_script = npm_dir / "bin" / "settings-file.js"
        expect(settings_file_script.is_file(), "missing bin/settings-file.js")
        subprocess.run(["node", "--check", str(settings_file_script)], check=True)
        setup_script = npm_dir / "bin" / "setup-t3.js"
        expect(setup_script.is_file(), "missing bin/setup-t3.js")
        subprocess.run(["node", "--check", str(setup_script)], check=True)
        uninstall_script = npm_dir / "bin" / "uninstall-t3.js"
        expect(uninstall_script.is_file(), "missing bin/uninstall-t3.js")
        subprocess.run(["node", "--check", str(uninstall_script)], check=True)
        accessibility_script = npm_dir / "bin" / "setup-accessibility.js"
        expect(accessibility_script.is_file(), "missing bin/setup-accessibility.js")
        subprocess.run(["node", "--check", str(accessibility_script)], check=True)

        # `setup` must work before the vendored binary is checked.
        setup_home = root / "setup-home"
        setup_home.mkdir()
        setup_base = root / "setup-t3"
        setup_env = os.environ.copy()
        setup_env.pop("GEMINI_TASK_ACP_BIN", None)
        setup_env["T3CODE_HOME"] = str(setup_base)
        setup_env["T3_PORT"] = "1"
        setup_env["HOME"] = str(setup_home)
        moved_vendor = root / "vendor-moved"
        vendor_bin.rename(moved_vendor)
        try:
            for setup_args in (["setup", "--help"], ["setup", "t3", "--help"]):
                setup_help = run_node(wrapper, setup_args, setup_env)
                expect(
                    setup_help.returncode == 0,
                    "%s exit %s %s" % (" ".join(setup_args), setup_help.returncode, setup_help.stderr),
                )
                expect(
                    "Usage:" in setup_help.stdout and "--dry-run" in setup_help.stdout,
                    "%s stdout %r" % (" ".join(setup_args), setup_help.stdout),
                )
            setup_dry = run_node(
                wrapper,
                ["setup", "--dry-run"],
                setup_env,
            )
            expect(
                setup_dry.returncode == 0,
                "setup --dry-run exit %s %s" % (setup_dry.returncode, setup_dry.stderr),
            )
            dry_payload = json.loads(setup_dry.stdout)
            expect(
                dry_payload.get("mode") == "file",
                "setup --dry-run mode %r" % (dry_payload.get("mode"),),
            )
            expect(
                isinstance(dry_payload.get("instance", {}).get("config", {}).get("commandPath"), str)
                and dry_payload["instance"]["config"]["commandPath"],
                "setup --dry-run instance %r" % (dry_payload.get("instance"),),
            )
            expect(
                not (setup_base / "userdata" / "settings.json").exists(),
                "setup --dry-run wrote settings.json",
            )
            expect(
                not (setup_home / ".config" / "gemini-task-acp" / "accessibility-prompt-request.json").exists(),
                "setup --dry-run wrote an Accessibility request marker",
            )
            for uninstall_args in (["uninstall", "--help"], ["uninstall", "t3", "--help"]):
                uninstall_help = run_node(wrapper, uninstall_args, setup_env)
                expect(
                    uninstall_help.returncode == 0,
                    "%s exit %s %s" % (" ".join(uninstall_args), uninstall_help.returncode, uninstall_help.stderr),
                )
                expect(
                    "Usage:" in uninstall_help.stdout and "--dry-run" in uninstall_help.stdout,
                    "%s stdout %r" % (" ".join(uninstall_args), uninstall_help.stdout),
                )
            uninstall_dry = run_node(
                wrapper,
                ["uninstall", "--dry-run"],
                setup_env,
            )
            expect(
                uninstall_dry.returncode == 0,
                "uninstall --dry-run exit %s %s" % (uninstall_dry.returncode, uninstall_dry.stderr),
            )
        finally:
            moved_vendor.rename(vendor_bin)

        # Wrapper launches bundled vendor binary directly without GEMINI_TASK_ACP_BIN.
        clean_env = os.environ.copy()
        clean_env.pop("GEMINI_TASK_ACP_BIN", None)
        config_help = run_node(wrapper, ["config", "--help"], clean_env)
        expect(config_help.returncode == 0, "config --help exit %s %s" % (config_help.returncode, config_help.stderr))
        expect("bundled-bin config --help" in config_help.stdout, "config --help stdout %r" % (config_help.stdout,))
        bundled_ok = run_node(wrapper, ["--version"], clean_env)
        expect(bundled_ok.returncode == 0, "bundled wrapper exit %s %s" % (bundled_ok.returncode, bundled_ok.stderr))
        expect(
            "bundled-bin --version" in bundled_ok.stdout,
            "bundled wrapper stdout %r" % (bundled_ok.stdout,),
        )
        bundled_fail = run_node(wrapper, ["--fail"], clean_env)
        expect(bundled_fail.returncode == 4, "bundled wrapper exit 4 (%s)" % (bundled_fail.returncode,))
        expect("bundled-nope" in bundled_fail.stderr, "bundled wrapper stderr %r" % (bundled_fail.stderr,))

        # GEMINI_TASK_ACP_BIN override + signal forwarding.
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
        expect(ok.returncode == 0, "override wrapper exit %s %s" % (ok.returncode, ok.stderr))
        expect("fake-ok" in ok.stdout and "--version" in ok.stdout, "override wrapper stdout %r" % (ok.stdout,))
        failed = run_node(wrapper, ["--fail"], env)
        expect(failed.returncode == 3, "override wrapper did not forward exit 3 (%s)" % (failed.returncode,))
        expect("nope" in failed.stderr, "override wrapper stderr %r" % (failed.stderr,))

        missing_env = os.environ.copy()
        missing_env["GEMINI_TASK_ACP_BIN"] = str(root / "missing-bin")
        missing = run_node(wrapper, [], missing_env)
        expect(missing.returncode != 0, "missing binary should fail")
        expect("not found" in missing.stderr, "missing binary stderr %r" % (missing.stderr,))
        expect("GEMINI_TASK_ACP_BIN" in missing.stderr, "missing binary hint %r" % (missing.stderr,))
        expect("postinstall" not in missing.stderr.lower(), "stale postinstall mention in stderr")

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
        sleep_exec = root / "sleep-exec"
        sleep_exec.write_text(
            "#!/bin/sh\n"
            "echo \"pid=$$\"\n"
            "exec /bin/sleep 30\n",
            encoding="utf-8",
        )
        sleep_exec.chmod(0o755)
        status_env = os.environ.copy()
        status_env["GEMINI_TASK_ACP_BIN"] = str(sleep_exec)
        status_proc = subprocess.Popen(
            ["node", str(wrapper)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=status_env,
            text=True,
        )
        assert status_proc.stdout is not None
        readable, _, _ = select.select([status_proc.stdout], [], [], 5)
        if not readable:
            status_proc.kill()
            raise SystemExit("self-test: signal-status child did not start")
        pid_line = status_proc.stdout.readline().strip()
        expect(pid_line.startswith("pid="), "signal-status pid line %r" % (pid_line,))
        child_pid = int(pid_line.split("=", 1)[1])
        # Give exec /bin/sleep a brief moment to replace the shell process.
        time.sleep(0.1)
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
        try:
            os.kill(child_pid, 0)
            alive = True
        except ProcessLookupError:
            alive = False
        except PermissionError:
            alive = True
        expect(not alive, "SIGHUP was not delivered to the child")

        # Verify npm pack manifest when npm is available.
        if shutil.which("npm"):
            pack = subprocess.run(
                ["npm", "pack", "--dry-run", "--json"],
                cwd=npm_dir,
                capture_output=True,
                text=True,
                check=False,
                timeout=30,
            )
            expect(pack.returncode == 0, "npm pack --dry-run failed: %s" % (pack.stderr,))
            manifest = json.loads(pack.stdout)
            # npm <= 11 prints a single-element list; npm 12+ prints an object
            # keyed by package name.
            entries = list(manifest.values()) if isinstance(manifest, dict) else manifest
            expect(
                isinstance(entries, list)
                and len(entries) == 1
                and isinstance(entries[0], dict),
                "unexpected npm pack json",
            )
            packed_paths = {entry["path"] for entry in entries[0].get("files", [])}
            for required in (
                "package.json",
                "bin/gemini-task-acp.js",
                "bin/setup-t3.js",
                "bin/uninstall-t3.js",
                "bin/setup-accessibility.js",
                "bin/t3-rpc.js",
                "bin/settings-file.js",
                "vendor/gemini-task-acp",
                "LICENSE",
                "README.md",
            ):
                expect(required in packed_paths, "npm pack missing %s (got %r)" % (required, sorted(packed_paths)))
            expect(
                "scripts/postinstall.js" not in packed_paths,
                "npm pack unexpectedly included scripts/postinstall.js",
            )

    print("self-test ok")
    return 0


def parse_args(argv: list) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Render npm packaging.")
    parser.add_argument("--version", help="semver, with or without a leading v")
    parser.add_argument("--binary", help="path to the built gemini-task-acp binary to bundle in npm")
    parser.add_argument("--out", help="output directory (writes npm/)")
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
    if not args.version or not args.binary or not args.out:
        die("require --version, --binary, and --out (or pass --self-test)")
    render_tree(
        Path(args.out),
        normalize_version(args.version),
        Path(args.binary),
    )
    print(args.out)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
