#!/usr/bin/env python3
"""Replay ACP v1 against `gemini-task-acp --mock`."""

import argparse
import fcntl
import json
import os
import plistlib
import re
import select
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from pathlib import Path

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_BIN = os.path.join(ROOT, ".build", "gemini-task-acp")
SCRIPT_TIMEOUT_SECONDS = 90

_active_servers = set()
_active_servers_lock = threading.Lock()
_active_cli_procs = set()
_active_cli_procs_lock = threading.Lock()


class ProtocolError(AssertionError):
    pass


def check(condition, detail):
    if not condition:
        raise ProtocolError(detail)


LAYERED_TURN_LOG_RE = re.compile(
    r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z \+\d+ms "
    r"\[(db|engine|presenter|acp|ax)\] "
    r"turnId=(\S+) obsSeq=(\d+) ([a-z_]+)(?: (.*))?$"
)


def parse_layered_turn_log(turn_log):
    entries = []
    for line in turn_log.splitlines():
        if not line.strip():
            continue
        match = LAYERED_TURN_LOG_RE.match(line)
        check(match is not None, f"non-layered TurnLog line: {line!r}")
        layer, turn_id, obs_seq, event, fields = match.groups()
        entries.append({
            "raw": line,
            "layer": layer,
            "turnId": turn_id,
            "obsSeq": int(obs_seq),
            "event": event,
            "fields": fields or "",
        })
    return entries


class Server:
    def __init__(self, binary, extra_env=None, args=None):
        self.state = tempfile.TemporaryDirectory(prefix="gemini-task-acp-")
        root = self.state.name
        for sub in ("home", "tmp", "traces", "gemini"):
            os.makedirs(os.path.join(root, sub), mode=0o700, exist_ok=True)
        env = os.environ.copy()
        for key in list(env):
            if key.startswith("GEMINI_TASK_ACP_") or key.startswith("T3CODE_"):
                env.pop(key, None)
        env["HOME"] = os.path.join(root, "home")
        env["CFFIXED_USER_HOME"] = env["HOME"]
        env["TMPDIR"] = os.path.join(root, "tmp")
        env["GEMINI_TASK_ACP_STATE_DIR"] = root
        env["GEMINI_TASK_ACP_LOG_DIR"] = root
        env["GEMINI_TASK_ACP_LOG"] = os.path.join(root, "last-turn.log")
        env["GEMINI_TASK_ACP_BRIDGE_LOG"] = os.path.join(root, "bridge.log")
        env["GEMINI_TASK_ACP_AUTO_WAKE"] = "0"
        env["GEMINI_TASK_ACP_KEYCHAIN_INTERACTION"] = "0"
        env["GEMINI_TASK_ACP_TRACE_DIR"] = os.path.join(root, "traces")
        env["GEMINI_TASK_ACP_TRACE_CONTENT"] = "0"
        env["GEMINI_TASK_ACP_ACCOUNT_CONFIG"] = os.path.join(root, "gemini", "account_config")
        env["GEMINI_TASK_ACP_CHAT_STORE"] = os.path.join(root, "gemini", "ChatInfo2.store")
        env["GEMINI_TASK_ACP_PLIST"] = os.path.join(root, "gemini", "com.google.GeminiMacOS.plist")
        self.log_path = env["GEMINI_TASK_ACP_LOG"]
        if extra_env:
            for key, value in extra_env.items():
                if value is None:
                    env.pop(key, None)
                else:
                    env[key] = value
        self.env = env
        self.proc = subprocess.Popen(
            [binary] + (args if args is not None else ["--mock"]),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            text=True,
            bufsize=1,
        )
        with _active_servers_lock:
            _active_servers.add(self)
        self.stdout_buffer = bytearray()
        self.stderr = []
        self.reader = threading.Thread(target=self._drain, daemon=True)
        self.reader.start()

    def _drain(self):
        assert self.proc.stderr is not None
        for line in self.proc.stderr:
            self.stderr.append(line)

    def send(self, message):
        payload = {"jsonrpc": "2.0"}
        payload.update(message)
        assert self.proc.stdin is not None
        self.proc.stdin.write(json.dumps(payload, ensure_ascii=False) + "\n")
        self.proc.stdin.flush()

    def read(self, timeout=8):
        assert self.proc.stdout is not None
        # A peer can finish while we drain the other process. TextIOWrapper.readline()
        # may buffer its next response, which select() on the pipe cannot see.
        deadline = time.monotonic() + timeout
        while b"\n" not in self.stdout_buffer:
            remaining = max(0, deadline - time.monotonic())
            ready, _, _ = select.select([self.proc.stdout], [], [], remaining)
            if not ready:
                raise ProtocolError("timed out waiting for stdout\n" + "".join(self.stderr))
            chunk = os.read(self.proc.stdout.fileno(), 65536)
            if not chunk:
                raise ProtocolError("stdout closed\n" + "".join(self.stderr))
            self.stdout_buffer.extend(chunk)
        line, _, self.stdout_buffer = self.stdout_buffer.partition(b"\n")
        message = json.loads(line)
        check(message.get("jsonrpc") == "2.0", message)
        return message

    def request(self, method, params, request_id, timeout=8):
        self.send({"id": request_id, "method": method, "params": params})
        while True:
            message = self.read(timeout)
            if message.get("id") == request_id and "method" not in message:
                return message

    def kill(self):
        if self.proc.poll() is None:
            self.proc.kill()

    def close(self):
        with _active_servers_lock:
            _active_servers.discard(self)
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except (OSError, ValueError):
            pass
        try:
            self.proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            try:
                self.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                pass
        self.state.cleanup()


def kill_active_servers():
    with _active_servers_lock:
        servers = list(_active_servers)
    for server in servers:
        try:
            server.kill()
        except OSError:
            pass
    with _active_cli_procs_lock:
        procs = list(_active_cli_procs)
    for proc in procs:
        try:
            if proc.poll() is None:
                proc.kill()
        except OSError:
            pass


def run_cli(binary, args, timeout=10, extra_env=None, cmd_prefix=None):
    env = os.environ.copy()
    env["GEMINI_TASK_ACP_BRIDGE_LOG"] = "off"
    env["GEMINI_TASK_ACP_KEYCHAIN_INTERACTION"] = "0"
    env["GEMINI_TASK_ACP_AUTO_WAKE"] = "0"
    if extra_env:
        env.update(extra_env)
    cmd = (list(cmd_prefix) if cmd_prefix else [binary]) + list(args)
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
        text=True,
    )
    with _active_cli_procs_lock:
        _active_cli_procs.add(proc)
    try:
        stdout, stderr = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        proc.kill()
        stdout, stderr = proc.communicate()
        raise ProtocolError(
            f"`{binary} {' '.join(args)}` timed out after {timeout}s\n{stderr}"
        )
    finally:
        with _active_cli_procs_lock:
            _active_cli_procs.discard(proc)
    return subprocess.CompletedProcess([binary] + list(args), proc.returncode, stdout, stderr)


def run_with_server(binary, extra_env, scenario, args=None):
    server = Server(binary, extra_env=extra_env, args=args)
    try:
        return scenario(server)
    finally:
        server.close()


def run_scenarios(scenarios, timeout):
    executor = ThreadPoolExecutor(max_workers=len(scenarios))
    futures = {executor.submit(fn): name for name, fn in scenarios}
    pending = set(futures)
    deadline = time.monotonic() + timeout
    failure = None
    timed_out = False
    try:
        while pending and failure is None:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                timed_out = True
                still_running = ", ".join(sorted(futures[future] for future in pending))
                failure = ProtocolError(
                    f"mock scenarios timed out after {timeout}s (still running: {still_running})"
                )
                break
            done, pending = wait(pending, timeout=remaining, return_when=FIRST_COMPLETED)
            for future in done:
                try:
                    future.result()
                except Exception as error:
                    failure = error
                    break
    finally:
        aborted = timed_out or failure is not None or sys.exc_info()[0] is not None
        if aborted:
            kill_active_servers()
        for future in pending:
            future.cancel()
        executor.shutdown(wait=not aborted, cancel_futures=True)
    if failure is not None:
        raise failure


def initialize(server, version, request_id, client_info=None):
    params = {"protocolVersion": version, "clientCapabilities": {}}
    if client_info is not None:
        params["clientInfo"] = client_info
    response = server.request("initialize", params, request_id)
    result = response["result"]
    check(result["protocolVersion"] == 1, response)
    check(result["agentInfo"]["name"] == "gemini-task-acp", response)
    check(result["agentInfo"]["version"] == "0.1.0", response)
    check(result["agentCapabilities"]["loadSession"] is False, response)
    check(result["agentCapabilities"]["promptCapabilities"]["embeddedContext"] is True, response)
    check(result["agentCapabilities"]["sessionCapabilities"]["title"] == {}, response)
    check(result["agentCapabilities"]["sessionCapabilities"]["resume"] == {}, response)
    check(result["agentCapabilities"]["sessionCapabilities"]["list"] == {}, response)
    check(result["authMethods"] == [], response)
    return result


def collect_turn(server, request_id, on_message=None, timeout=8):
    updates = []
    while True:
        message = server.read(timeout)
        if on_message and on_message(message):
            continue
        if message.get("method") == "session/update":
            updates.append(message)
            continue
        if message.get("id") == request_id and "method" not in message:
            return message, updates
        raise ProtocolError(message)


def assert_chunks(updates, require_thought=False):
    check(updates, updates)
    kinds = set()
    answer_ids = set()
    tool_kinds = ("search", "fetch", "read", "edit", "delete", "move", "execute", "other")
    tool_statuses = ("pending", "in_progress", "completed", "cancelled", "failed")
    for message in updates:
        update = message["params"]["update"]
        session_update = update["sessionUpdate"]
        kinds.add(session_update)
        check(
            session_update
            in (
                "agent_message_chunk",
                "agent_thought_chunk",
                "tool_call",
                "tool_call_update",
                "config_option_update",
            ),
            message,
        )
        if session_update == "config_option_update":
            check(isinstance(update.get("configOptions"), list), message)
            continue
        if session_update in ("tool_call", "tool_call_update"):
            check(isinstance(update.get("toolCallId"), str) and update["toolCallId"], message)
            check(isinstance(update.get("title"), str) and update["title"], message)
            check(update.get("kind") in tool_kinds, message)
            check(update.get("status") in tool_statuses, message)
            check("messageId" not in update, message)
            content = update.get("content")
            if content is not None:
                check(isinstance(content, list), message)
                for item in content:
                    check(isinstance(item, dict), message)
                    check(item.get("type") == "content", message)
                    inner = item.get("content") or {}
                    check(inner.get("type") == "text", message)
                    check(isinstance(inner.get("text"), str), message)
            continue
        check(isinstance(update.get("messageId"), str) and update["messageId"], message)
        content = update.get("content")
        check(isinstance(content, dict), message)
        if content.get("type") == "image":
            check(session_update == "agent_message_chunk", message)
            check(isinstance(content.get("data"), str) and content["data"], message)
            check(
                isinstance(content.get("mimeType"), str)
                and content["mimeType"].startswith("image/"),
                message,
            )
            continue
        check(content.get("type") == "text", message)
        check(isinstance(content.get("text"), str) and content["text"], message)
        if session_update == "agent_thought_chunk":
            check(not content["text"].startswith("Status:"), message)
        if session_update == "agent_message_chunk":
            answer_ids.add(update["messageId"])
    check("agent_message_chunk" in kinds, updates)
    check(len(answer_ids) <= 1, answer_ids)
    if require_thought:
        check("agent_thought_chunk" in kinds, updates)


def message_ids(updates, kind):
    return {
        message["params"]["update"]["messageId"]
        for message in updates
        if message["params"]["update"]["sessionUpdate"] == kind
        and isinstance(message["params"]["update"].get("messageId"), str)
    }


def thought_messages(updates):
    grouped = []
    for message in updates:
        update = message["params"]["update"]
        if update["sessionUpdate"] != "agent_thought_chunk":
            continue
        mid = update["messageId"]
        text = update["content"]["text"]
        if grouped and grouped[-1][0] == mid:
            grouped[-1] = (mid, grouped[-1][1] + text)
        else:
            grouped.append((mid, text))
    return grouped


def is_per_step_thought_id(message_id):
    return bool(re.fullmatch(r"thought-t\d+-[A-Za-z0-9]+-\d+", message_id))


def assert_t3_per_step_thought_ids(updates, expected_steps=None):
    chunks = [
        message["params"]["update"]
        for message in updates
        if message["params"]["update"]["sessionUpdate"] == "agent_thought_chunk"
    ]
    check(len(chunks) >= 1, chunks)
    check(
        all(is_per_step_thought_id(update["messageId"]) for update in chunks),
        chunks,
    )
    check(
        all(not update["content"]["text"].startswith("\n") for update in chunks),
        chunks,
    )
    check(
        all("\n\n" not in update["content"]["text"] for update in chunks),
        chunks,
    )
    check(
        all(not update["content"]["text"].startswith("Status:") for update in chunks),
        chunks,
    )
    ids = [update["messageId"] for update in chunks]
    contiguous = []
    for mid in ids:
        if not contiguous or contiguous[-1] != mid:
            contiguous.append(mid)
    check(len(contiguous) == len(set(contiguous)), chunks)
    first_seen = []
    for mid in ids:
        if mid not in first_seen:
            first_seen.append(mid)
    steps = [int(message_id.rsplit("-", 1)[-1]) for message_id in first_seen]
    check(steps == list(range(1, len(steps) + 1)), chunks)
    if expected_steps is not None:
        check(len(chunks) == expected_steps, chunks)


def chunk_text(updates, kind):
    parts = []
    for message in updates:
        update = message["params"]["update"]
        if update["sessionUpdate"] == kind:
            content = update.get("content")
            if isinstance(content, dict) and isinstance(content.get("text"), str):
                parts.append(content["text"])
    return "".join(parts)


def decide_folder(server, message, kind, counter):
    if message.get("method") != "session/request_permission":
        return False
    counter["n"] += 1
    check(counter["n"] == 1, message)
    call = message["params"]["toolCall"]
    check(call["kind"] == "read", message)
    check(call["rawInput"]["path"] == "/tmp/mock-workspace/project", message)
    check("/tmp/mock-workspace/project" in call["title"], message)
    options = message["params"]["options"]
    option_id = next(option["optionId"] for option in options if option["kind"] == kind)
    server.send({
        "id": message["id"],
        "result": {"outcome": {"outcome": "selected", "optionId": option_id}},
    })
    return True


def assert_model_config(result, expected_models=None):
    options = result["configOptions"]
    model_option = next(item for item in options if item.get("category") == "model")
    check(model_option["id"] == "model", result)
    check(model_option["type"] == "select", result)
    check(model_option["currentValue"], result)
    check(model_option["options"], result)
    models = result["models"]
    check(models["currentModelId"] == model_option["currentValue"], result)
    check(models["availableModels"], result)
    if expected_models is not None:
        model_ids = [item["modelId"] for item in models["availableModels"]]
        option_values = [item["value"] for item in model_option["options"]]
        check(model_ids == expected_models, result)
        check(option_values == expected_models, result)
    return model_option


def parse_args(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--binary",
        default=os.environ.get("GEMINI_TASK_ACP_TEST_BINARY") or DEFAULT_BIN,
        help="path to the gemini-task-acp binary to test "
        "(default: .build/gemini-task-acp, or $GEMINI_TASK_ACP_TEST_BINARY)",
    )
    return parser.parse_args(argv)


def main(argv=None):
    binary = os.path.abspath(parse_args(argv).binary)
    check(os.path.isfile(binary), f"missing {binary}; run make first")
    auth = tempfile.TemporaryDirectory(prefix="gemini-task-acp-auth-")
    plist_dir = tempfile.TemporaryDirectory(prefix="gemini-task-acp-plist-")
    generic_dir = tempfile.TemporaryDirectory(prefix="gemini-task-acp-generic-")
    try:
        authorized = os.path.realpath(auth.name)
        plist_path = os.path.join(plist_dir.name, "Gemini.plist")
        with open(plist_path, "wb") as handle:
            plistlib.dump({
                "test_connected_folders": [authorized],
                "user9_com.google.Gemini.seenNewModelBadgeIDs": ["Neon4p0", "Helium4p0"],
            }, handle)
        shared_env = {
            "GEMINI_TASK_ACP_PLIST": plist_path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_MODELS": None,
        }
        empty_plist = os.path.join(generic_dir.name, "empty.plist")
        with open(empty_plist, "wb") as handle:
            plistlib.dump({}, handle)
        cwd = os.path.join(generic_dir.name, "project")
        os.makedirs(cwd, exist_ok=True)
        generic_env = {
            "GEMINI_TASK_ACP_PLIST": empty_plist,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_CLIENT_ADAPTER": None,
            "GEMINI_TASK_ACP_SCRATCH_DIRS": None,
        }
        scenarios = [
            ("cli_help", lambda: run_cli_help_check(binary)),
            ("ax_contention", lambda: run_ax_contention(binary, shared_env, authorized)),
            (
                "stall_recovery",
                lambda: run_with_server(
                    binary, {**shared_env, "GEMINI_TASK_ACP_STALL_TIMEOUT": "1.1",
                             "GEMINI_TASK_ACP_TURN_TIMEOUT": None, "GEMINI_TASK_ACP_TRACE_CONTENT": None,
                             "LC_ALL": "C"}, lambda server: run_stall_recovery(server, authorized),
                ),
            ),
            (
                "protocol",
                lambda: run_with_server(
                    binary, shared_env, lambda server: run_protocol(server, authorized)
                ),
            ),
            (
                "t3_client",
                lambda: run_with_server(
                    binary, shared_env, lambda server: run_t3_client(server, authorized)
                ),
            ),
            (
                "generic_client",
                lambda: run_with_server(
                    binary, generic_env, lambda server: run_generic_client(server, cwd)
                ),
            ),
        ]
        run_scenarios(scenarios, timeout=SCRIPT_TIMEOUT_SECONDS)
    finally:
        auth.cleanup()
        plist_dir.cleanup()
        generic_dir.cleanup()
    print("acp mock protocol ok")


def run_cli_help_check(binary):
    wrapper = os.path.join(ROOT, "packaging", "npm", "bin", "gemini-task-acp.js")
    use_wrapper = os.path.isfile(wrapper) and shutil.which("node") is not None
    if use_wrapper:
        help_prefix = ["node", wrapper]
        help_env = {"GEMINI_TASK_ACP_BIN": binary}
        expected_cmds = ("gemini-task-acp", "setup", "uninstall", "config", "doctor", "help", "--version", "--help")
    else:
        help_prefix = [binary]
        help_env = None
        expected_cmds = ("gemini-task-acp", "config", "doctor", "help", "--version", "--help")

    # Use the exact launch arguments in isolated state directories. Only initialize, never open a session.
    for args in ([], ["--acp"], ["--mock", "--acp"], ["--acp", "--mock"]):
        run_with_server(binary, None, lambda server: initialize(server, 1, 1), args=args)
        if use_wrapper:
            run_with_server("node", help_env, lambda server: initialize(server, 1, 1), args=[wrapper, *args])

    help_run = run_cli(binary, ["--help"], extra_env=help_env, cmd_prefix=help_prefix)
    check(help_run.returncode == 0, f"--help exit={help_run.returncode}: {help_run.stderr}")
    for expected in expected_cmds:
        check(expected in help_run.stdout, f"--help missing {expected!r}: {help_run.stdout!r}")
    for hidden in ("bugreport", "gc-chats", "probe-db", "--mock", "authorize-keychain"):
        check(hidden not in help_run.stdout, f"--help should hide {hidden!r}: {help_run.stdout!r}")
    check(
        re.search(r"(?:^|\s)acp(?:\s|$)", help_run.stdout) is None,
        f"--help should hide 'acp' alias: {help_run.stdout!r}",
    )
    help_sub = run_cli(binary, ["help"], extra_env=help_env, cmd_prefix=help_prefix)
    check(help_sub.returncode == 0, f"help exit={help_sub.returncode}: {help_sub.stderr}")
    check(help_sub.stdout == help_run.stdout, f"help != --help: {help_sub.stdout!r} vs {help_run.stdout!r}")
    for rejected in (
        ["help", "doctor"], ["help", "setup"], ["help", "gc-chats"], ["version"], ["acp"], ["bogus-command"],
        ["--unknown"], ["--acp", "extra"], ["--acp", "--acp"], ["--acp", "--version"],
    ):
        run_res = run_cli(binary, rejected)
        check(run_res.returncode == 2 and not run_res.stdout, f"{rejected} exit={run_res.returncode}, stdout={run_res.stdout!r}")
    for flag in ("--version", "-V", "-v"):
        version_run = run_cli(binary, [flag])
        check(
            version_run.returncode == 0 and version_run.stdout.startswith("gemini-task-acp "),
            f"{flag} unexpected: {version_run.stdout!r}",
        )
    doctor_help = run_cli(binary, ["doctor", "--help"])
    check(doctor_help.returncode == 0, f"doctor --help exit={doctor_help.returncode}: {doctor_help.stderr}")
    check("doctor" in doctor_help.stdout, f"doctor --help missing 'doctor': {doctor_help.stdout!r}")
    check("Commands:" not in doctor_help.stdout and "Usage:\n" not in doctor_help.stdout, f"doctor --help printed top-level help: {doctor_help.stdout!r}")
    for legacy in (["doctor", "--check-decrypt"], ["doctor", "--bundle"]):
        legacy_run = run_cli(binary, legacy)
        check(("setup" if legacy[1] == "--check-decrypt" else "bugreport") in legacy_run.stderr, legacy_run.stderr)
        check(legacy_run.returncode == 2, f"{legacy} exit={legacy_run.returncode}")
    config_help = run_cli(binary, ["config", "--help"])
    check(config_help.returncode == 0, f"config --help exit={config_help.returncode}: {config_help.stderr}")
    check("config" in config_help.stdout, f"config --help missing 'config': {config_help.stdout!r}")
    for unlisted in ("gc-chats", "bugreport", "authorize-keychain"):
        unlisted_help = run_cli(binary, [unlisted, "--help"])
        check(unlisted_help.returncode == 0, f"{unlisted} --help exit={unlisted_help.returncode}: {unlisted_help.stderr}")
        check(unlisted in unlisted_help.stdout, f"{unlisted} --help missing {unlisted!r}: {unlisted_help.stdout!r}")
        check("Commands:" not in unlisted_help.stdout and "Usage:\n" not in unlisted_help.stdout, f"{unlisted} --help printed top-level help: {unlisted_help.stdout!r}")
    with tempfile.TemporaryDirectory(prefix="gemini-task-acp-cfg-") as cfg_state:
        cfg_env = {
            "GEMINI_TASK_ACP_STATE_DIR": cfg_state,
            "GEMINI_TASK_ACP_DELETE_ON_CLOSE": "",
            "GEMINI_TASK_ACP_AUTO_WAKE": "",
        }
        cfg_all = run_cli(binary, ["config"], extra_env=cfg_env)
        check(cfg_all.returncode == 0, f"config exit={cfg_all.returncode}: {cfg_all.stderr}")
        for key in ("delete-on-close", "auto-wake"):
            check(key in cfg_all.stdout, f"config missing {key!r}: {cfg_all.stdout!r}")
        for removed in ("prompt-mode", "models", "trace-content"):
            check(removed not in cfg_all.stdout, f"config should omit {removed!r}: {cfg_all.stdout!r}")
        cfg_get = run_cli(binary, ["config", "delete-on-close"], extra_env=cfg_env)
        check(cfg_get.returncode == 0 and cfg_get.stdout.strip() == "off", f"config delete-on-close unexpected: {cfg_get.stdout!r} err={cfg_get.stderr!r}")
        cfg_bad = run_cli(binary, ["config", "bogus"], extra_env=cfg_env)
        check(cfg_bad.returncode == 2, f"config bogus exit={cfg_bad.returncode}")

        # Hold the same lock to queue two separate CLI processes before either can read.
        directory = os.open(cfg_state, os.O_RDONLY | os.O_DIRECTORY)
        with ThreadPoolExecutor(max_workers=2) as pool:
            try:
                fcntl.flock(directory, fcntl.LOCK_EX)
                writes = [pool.submit(run_cli, binary, ["config", key, value], extra_env=cfg_env)
                          for key, value in [("auto-wake", "false"), ("delete-on-close", "delegated")]]
                done, _ = wait(writes, timeout=0.3, return_when=FIRST_COMPLETED)
                check(not done, "config write bypassed the state directory lock")
            finally:
                os.close(directory)
            for result in writes:
                written = result.result()
                check(written.returncode == 0, written.stderr)
        with open(os.path.join(cfg_state, "config.json"), encoding="utf-8") as config_file:
            check(json.load(config_file) == {"auto-wake": "false", "delete-on-close": "delegated"},
                  "concurrent config updates lost a setting")


def run_protocol(server, authorized):
    initialize(server, 2, 1)
    initialize(server, 1, 2)

    probed = server.request("session/new", {"cwd": "/tmp", "mcpServers": []}, 3)
    probe_id = probed["result"]["sessionId"]
    check(isinstance(probe_id, str) and probe_id, probed)
    assert_model_config(probed["result"], expected_models=["Neon", "Helium"])

    switched = server.request("session/set_config_option", {
        "sessionId": probe_id,
        "configId": "model",
        "value": "Helium",
    }, 4)
    current = assert_model_config(switched["result"], expected_models=["Neon", "Helium"])
    check(current["currentValue"] == "Helium", switched)

    unlisted = server.request("session/prompt", {
        "sessionId": probe_id,
        "prompt": [{"type": "text", "text": "hello"}],
    }, 5)
    check("error" not in unlisted, unlisted)
    check(unlisted["result"]["stopReason"] == "end_turn", unlisted)

    created = server.request("session/new", {"cwd": authorized, "mcpServers": []}, 6)
    session_id = created["result"]["sessionId"]
    check(isinstance(session_id, str) and session_id, created)
    assert_model_config(created["result"], expected_models=["Neon", "Helium"])

    server.send({
        "id": 7,
        "method": "session/prompt",
        "params": {
            "sessionId": session_id,
            "prompt": [{"type": "text", "text": "hello"}],
        },
    })
    finished, updates = collect_turn(server, 7)
    assert_chunks(updates, require_thought=True)
    check(finished["result"]["stopReason"] == "end_turn", finished)
    thoughts = thought_messages(updates)
    thought_chunks = [
        message["params"]["update"]
        for message in updates
        if message["params"]["update"]["sessionUpdate"] == "agent_thought_chunk"
    ]
    check(len(thought_chunks) >= 2, thought_chunks)
    check(
        all(update["messageId"].startswith("thought-t") for update in thought_chunks),
        thought_chunks,
    )
    # run_protocol has no clientInfo, so the generic presenter keeps one
    # unified messageId and separates steps with "\n\n" inside the chunk.
    check(
        len({update["messageId"] for update in thought_chunks}) == 1,
        thought_chunks,
    )
    check(len(thoughts) == 1, thoughts)
    thought_text = thoughts[0][1]
    check(
        "Thinking it through" in thought_text,
        thoughts,
    )
    check(
        "Listing your T3 files..." in thought_text,
        thoughts,
    )
    check(not thought_text.startswith("\n"), thoughts)
    check("\n\nListing your T3 files..." in thought_text, thoughts)

    server.send({
        "id": 8,
        "method": "session/prompt",
        "params": {
            "sessionId": session_id,
            "prompt": [{"type": "text", "text": "second"}],
        },
    })
    # Cancel only once the ordinary turn is streaming, before the short canned answer finishes.
    started = None

    def cancel_on_stream(message):
        nonlocal started
        if (started is None and message.get("method") == "session/update"
                and chunk_text([message], "agent_thought_chunk")):
            check(message["params"]["sessionId"] == session_id, "unexpected streaming session")
            started = time.monotonic()
            server.send({"method": "session/cancel", "params": {"sessionId": session_id}})
        return False

    cancelled, interrupted = collect_turn(server, 8, on_message=cancel_on_stream, timeout=2)
    check(started is not None and time.monotonic() - started < 2, "ordinary cancel missing or slow")
    check(cancelled["result"]["stopReason"] == "cancelled", cancelled)
    # collect_turn rejects any duplicate response for 8, including during the next prompt.
    server.send({"id": 80, "method": "session/prompt",
                 "params": {"sessionId": session_id, "prompt": [{"type": "text", "text": "pong"}]}})
    recovered, fresh = collect_turn(server, 80)
    check(recovered["result"]["stopReason"] == "end_turn", recovered)
    assert_chunks(fresh, require_thought=True)
    check(all(m["params"]["sessionId"] == session_id for m in fresh), "wrong recovery session")
    check(chunk_text(fresh, "agent_message_chunk") == "pong", "leftover answer after cancel")
    for kind in ("agent_thought_chunk", "agent_message_chunk"):
        check(message_ids(interrupted, kind).isdisjoint(message_ids(fresh, kind)), "late cancelled chunk")

    server.send({
        "id": 9,
        "method": "session/prompt",
        "params": {
            "sessionId": session_id,
            "prompt": [{"type": "text", "text": "please [mock-approval]"}],
        },
    })

    def answer(message):
        if message.get("method") != "session/request_permission":
            return False
        options = message["params"]["options"]
        kinds = [option["kind"] for option in options]
        check("allow_once" in kinds and "reject_once" in kinds, message)
        option_id = next(option["optionId"] for option in options if option["kind"] == "allow_once")
        server.send({
            "id": message["id"],
            "result": {"outcome": {"outcome": "selected", "optionId": option_id}},
        })
        return True

    approved, approval_updates = collect_turn(server, 9, on_message=answer)
    assert_chunks(approval_updates)
    check(approved["result"]["stopReason"] == "end_turn", approved)
    check(message_ids(updates, "agent_message_chunk").isdisjoint(message_ids(approval_updates, "agent_message_chunk")), (updates, approval_updates))
    check(message_ids(updates, "agent_thought_chunk").isdisjoint(message_ids(approval_updates, "agent_thought_chunk")), (updates, approval_updates))
    text = "".join(message["params"]["update"]["content"]["text"] for message in approval_updates)
    check("approved" in text, approval_updates)

    allow_count = {"n": 0}
    reject_count = {"n": 0}

    def allow_folder(message):
        return decide_folder(server, message, "allow_once", allow_count)

    server.send({
        "id": 10,
        "method": "session/prompt",
        "params": {
            "sessionId": session_id,
            "prompt": [{"type": "text", "text": "please [mock-folders]"}],
        },
    })
    allowed, folder_updates = collect_turn(server, 10, on_message=allow_folder, timeout=12)
    check(allowed["result"]["stopReason"] == "end_turn", allowed)
    check(allow_count["n"] == 1, folder_updates)
    message_text = chunk_text(folder_updates, "agent_message_chunk")
    folder_thoughts = thought_messages(folder_updates)
    folder_thought_chunks = [
        message["params"]["update"]
        for message in folder_updates
        if message["params"]["update"]["sessionUpdate"] == "agent_thought_chunk"
    ]
    check(len(folder_thought_chunks) >= 2, folder_thought_chunks)
    check(
        all(update["messageId"].startswith("thought-t") for update in folder_thought_chunks),
        folder_thought_chunks,
    )
    check(
        len({update["messageId"] for update in folder_thought_chunks}) == 1,
        folder_thought_chunks,
    )
    check(len(folder_thoughts) == 1, folder_thoughts)
    check(
        "Locating your ai folder" in folder_thoughts[0][1],
        folder_thoughts,
    )
    check("gemini-task-acp" in message_text, folder_updates)
    check("Locating" not in message_text, folder_updates)
    check("Allow access" not in message_text, folder_updates)
    check("Searching" not in message_text, folder_updates)

    def reject_folder(message):
        return decide_folder(server, message, "reject_once", reject_count)

    server.send({
        "id": 11,
        "method": "session/prompt",
        "params": {
            "sessionId": session_id,
            "prompt": [{"type": "text", "text": "please [mock-folders] again"}],
        },
    })
    rejected, reject_updates = collect_turn(server, 11, on_message=reject_folder, timeout=12)
    check(rejected["result"]["stopReason"] == "end_turn", rejected)
    check(reject_count["n"] == 1, reject_updates)
    check("Skipped folder access." in chunk_text(reject_updates, "agent_message_chunk"), reject_updates)
    check(os.path.isfile(server.log_path), server.log_path)
    with open(server.log_path, encoding="utf-8") as handle:
        turn_log = handle.read()
    entries = parse_layered_turn_log(turn_log)
    layers = {entry["layer"] for entry in entries}
    check(layers == {"db", "engine", "presenter", "acp", "ax"}, layers)
    check(
        any(
            entry["layer"] == "engine"
            and entry["event"] == "begin"
            and entry["obsSeq"] == 0
            and "session/prompt" in entry["fields"]
            for entry in entries
        ),
        entries,
    )
    check(
        any(
            entry["layer"] == "acp"
            and entry["event"] == "permission_req"
            and "session/request_permission" in entry["fields"]
            for entry in entries
        ),
        entries,
    )
    check(
        any(
            entry["layer"] == "acp"
            and entry["event"] == "permission_res"
            and "outcome=selected" in entry["fields"]
            and "decision=reject" in entry["fields"]
            for entry in entries
        ),
        entries,
    )
    check(
        any(
            entry["layer"] == "ax"
            and entry["event"] == "click"
            and "decision=reject" in entry["fields"]
            for entry in entries
        ),
        entries,
    )
    check(
        any(
            entry["layer"] == "engine"
            and entry["event"] == "end"
            and "stopReason=end_turn" in entry["fields"]
            for entry in entries
        ),
        entries,
    )
    check(
        any(
            entry["layer"] == "presenter"
            and entry["event"] in ("presenter_emit", "presenter_drop")
            for entry in entries
        ),
        entries,
    )
    check(
        all(entry["turnId"] != "-" for entry in entries if entry["layer"] != "ax"),
        entries,
    )
    check("stdout" not in turn_log, turn_log)

    # Regression: session/cancel while blocked on session/request_permission must unblock
    # promptly without replying to the permission request, and turnQueue must accept a follow-up turn.
    server.send({
        "id": 12,
        "method": "session/prompt",
        "params": {
            "sessionId": session_id,
            "prompt": [{"type": "text", "text": "please [mock-approval]"}],
        },
    })
    saw_perm = {"value": False}
    cancel_started = {"t": None}

    def cancel_without_reply(message):
        if message.get("method") != "session/request_permission":
            return False
        saw_perm["value"] = True
        cancel_started["t"] = time.monotonic()
        server.send({"method": "session/cancel", "params": {"sessionId": session_id}})
        return True

    perm_cancelled, _ = collect_turn(server, 12, on_message=cancel_without_reply, timeout=4)
    check(saw_perm["value"], perm_cancelled)
    check(cancel_started["t"] is not None, perm_cancelled)
    cancel_elapsed = time.monotonic() - cancel_started["t"]
    check(cancel_elapsed < 2.0, f"cancel during permission took {cancel_elapsed:.2f}s")
    check(perm_cancelled["result"]["stopReason"] == "cancelled", perm_cancelled)

    server.send({
        "id": 13,
        "method": "session/prompt",
        "params": {
            "sessionId": session_id,
            "prompt": [{"type": "text", "text": "hello"}],
        },
    })
    follow_up, follow_up_updates = collect_turn(server, 13, timeout=8)
    assert_chunks(follow_up_updates, require_thought=True)
    check(follow_up["result"]["stopReason"] == "end_turn", follow_up)


def load_session(server, session_id):
    path = os.path.join(server.state.name, "sessions.json")
    with open(path, encoding="utf-8") as handle:
        rows = json.load(handle)
    return next(row for row in rows if row["sessionId"] == session_id)


def run_ax_contention(binary, shared_env, cwd):
    with tempfile.TemporaryDirectory(prefix="gemini-task-acp-ax-") as directory:
        state = Path(directory)
        env = {**shared_env, "GEMINI_TASK_ACP_STATE_DIR": directory,
               "GEMINI_TASK_ACP_MOCK_AX_BARRIER": "1", "GEMINI_TASK_ACP_AX_LOCK_TIMEOUT": "3",
               "GEMINI_TASK_ACP_TURN_TIMEOUT": None, "GEMINI_TASK_ACP_STALL_TIMEOUT": None,
               "GEMINI_TASK_ACP_TRACE_CONTENT": None, "LC_ALL": "C"}
        servers = []

        def start():
            server = Server(binary, env)
            servers.append(server)
            initialize(server, 1, 1)
            result = server.request("session/new", {"cwd": cwd, "mcpServers": []}, 2)["result"]
            return server, result["sessionId"]

        def prompt(server, session, request_id, text="pong"):
            server.send({"id": request_id, "method": "session/prompt",
                         "params": {"sessionId": session, "prompt": [{"type": "text", "text": text}]}})

        def signal(server, name):
            return state / f"mock-ax-{server.proc.pid}.{name}"

        def await_signal(server, name):
            path = signal(server, name)
            deadline = time.monotonic() + 3
            while not path.exists():
                check(server.proc.poll() is None and time.monotonic() < deadline, f"missing {name} signal")
                time.sleep(0.01)  # Poll the barrier, never infer ordering from elapsed time.
            path.unlink()

        def completed(server, request_id):
            response, updates = collect_turn(server, request_id)
            check(response["result"]["stopReason"] == "end_turn", response)
            return chunk_text(updates, "agent_message_chunk")

        try:
            a, sid_a = start()
            b, sid_b = start()
            check(sid_a != sid_b and a.proc.pid != b.proc.pid, "expected independent sessions and processes")
            hold = signal(a, "hold")
            hold.touch()
            prompt(a, sid_a, 3)
            await_signal(a, "entered")

            def load_session_row(session_id):
                with open(state / "sessions.json", encoding="utf-8") as handle:
                    rows = json.load(handle)
                return next(row for row in rows if row["sessionId"] == session_id)

            def turn_in_progress(frame):
                err = frame.get("error")
                return (
                    err
                    and err.get("code") == -32603
                    and "turn in progress" in err.get("message", "").lower()
                )

            def expect_session_prompt_busy(server, session_id, request_id):
                prompt(server, session_id, request_id)
                deadline = time.monotonic() + 2
                while time.monotonic() < deadline:
                    frame = server.read(1)
                    if frame.get("id") == request_id:
                        check(turn_in_progress(frame), frame)
                        return frame
                check(False, f"timed out waiting for session lease busy response id={request_id}")

            sid_s = sid_a
            s_snapshot = load_session_row(sid_s)
            check(s_snapshot.get("chatUUID", "") == "" and s_snapshot.get("turnCount", 0) == 0, s_snapshot)
            expect_session_prompt_busy(b, sid_s, 51)
            check(not signal(b, "waiting").exists(), "session lease busy should not wait on AX lock")
            check(not signal(b, "entered").exists(), "session lease busy should not enter submit")
            check(all("event=send_prompt" not in line for line in b.stderr), b.stderr)
            check(load_session_row(sid_s) == s_snapshot, "session row changed under lease conflict")
            close_busy = b.request("session/close", {"sessionId": sid_s}, 52)
            check(turn_in_progress(close_busy), close_busy)

            # The waiting marker comes from the first EWOULDBLOCK on the real flock.
            prompt(b, sid_b, 3)
            await_signal(b, "waiting")
            started = time.monotonic()
            b.send({"method": "session/cancel", "params": {"sessionId": sid_b}})
            response, _ = collect_turn(b, 3, timeout=2)
            check(response["result"]["stopReason"] == "cancelled" and time.monotonic() - started < 2, response)
            check(not signal(b, "entered").exists(), "cancelled waiter entered submit")

            started = time.monotonic()
            prompt(b, sid_b, 4)
            await_signal(b, "waiting")
            response, _ = collect_turn(b, 4, timeout=5)
            check(3 <= time.monotonic() - started < 5, "unexpected AX timeout duration")
            error = response["error"]
            check(error["code"] == -32603 and "Timed out after 3s" in error["message"]
                  and "Accessibility control" in error["message"], error)
            check(not signal(b, "entered").exists(), "timed-out waiter entered submit")

            prompt(b, sid_b, 5)
            await_signal(b, "waiting")
            check(not signal(b, "entered").exists(), "overlapping submits")
            check(f"pid={a.proc.pid} op=submit" in (state / "ax-ui.lock").read_text(), "wrong AX holder")
            hold.unlink()
            await_signal(b, "entered")
            check(completed(a, 3) == "pong" and completed(b, 5) == "pong", "submit after release failed")
            shared_row = load_session_row(sid_s)
            uuid_u = shared_row.get("chatUUID", "")
            check(uuid_u and shared_row.get("turnCount") == 1, shared_row)

            prompt(a, sid_s, 56, "[mock-approval]")
            await_signal(a, "entered")
            while True:
                permission = a.read(2)
                if permission.get("method") != "session/update":
                    break
            check(permission.get("method") == "session/request_permission", "missing permission request")
            expect_session_prompt_busy(b, sid_s, 57)
            mid_row = load_session_row(sid_s)
            check(mid_row.get("chatUUID") == uuid_u and mid_row.get("turnCount") == 2, mid_row)
            prompt(b, sid_b, 58)
            await_signal(b, "entered")
            check(not signal(b, "waiting").exists(), "AX lock held during permission wait")
            check(completed(b, 58) == "pong", "client permission wait blocked another process")
            option = next(o for o in permission["params"]["options"] if o["kind"] == "allow_once")
            a.send({"id": permission["id"], "result": {"outcome": {
                "outcome": "selected", "optionId": option["optionId"]}}})
            check("approved" in completed(a, 56), "permission flow failed after concurrent submit")
            prompt(b, sid_s, 59)
            await_signal(b, "entered")
            check(completed(b, 59) == "pong", "follow-up prompt on S failed after approval")
            check(load_session_row(sid_s)["turnCount"] == 3, load_session_row(sid_s))

            # R7: queued cancel releases the session lease immediately while another turn waits on permission.
            prompt(a, sid_s, 70, "[mock-approval]")
            await_signal(a, "entered")
            while True:
                perm_r7 = a.read(2)
                if perm_r7.get("method") != "session/update":
                    break
            check(perm_r7.get("method") == "session/request_permission", perm_r7)
            prompt(a, sid_b, 72, "queued-on-a")
            a.send({"id": 71, "method": "session/list", "params": {}})
            while True:
                list_frame = a.read(2)
                if list_frame.get("id") == 71 and "result" in list_frame:
                    break
            check("sessions" in list_frame.get("result", {}), list_frame)
            expect_session_prompt_busy(b, sid_b, 73)
            a.send({"method": "session/cancel", "params": {"sessionId": sid_b}})
            cancelled_r7, _ = collect_turn(a, 72, timeout=2)
            check(cancelled_r7["result"]["stopReason"] == "cancelled", cancelled_r7)
            prompt(b, sid_b, 74)
            await_signal(b, "entered")
            check(completed(b, 74) == "pong", "B should run T after queued cancel released lease")
            prompt(a, sid_b, 75, "requeued-on-a")
            a.send({"id": perm_r7["id"], "result": {"outcome": {
                "outcome": "selected", "optionId": next(
                    o for o in perm_r7["params"]["options"] if o["kind"] == "allow_once"
                )["optionId"]}}})
            check("approved" in completed(a, 70), "permission flow on S failed after R7 cancel")
            requeued, _ = collect_turn(a, 75, timeout=8)
            check(requeued["result"]["stopReason"] == "end_turn", requeued)
            await_signal(a, "entered")

            prompt(a, sid_s, 60, "[mock-approval]")
            await_signal(a, "entered")
            while True:
                permission_kill = a.read(2)
                if permission_kill.get("method") != "session/update":
                    break
            check(permission_kill.get("method") == "session/request_permission", permission_kill)
            expect_session_prompt_busy(b, sid_s, 61)
            check(not (state / "mock-ax-active").exists(), "mock AX sentinel present before kill")
            before_retry = load_session_row(sid_s)["turnCount"]
            a.kill()
            a.proc.wait(timeout=5)
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                lease_dir = state / "session-leases"
                if lease_dir.is_dir():
                    break
                time.sleep(0.05)
            prompt(b, sid_s, 62)
            await_signal(b, "entered")
            check(completed(b, 62) == "pong", "B failed to recover session after A died")
            recovered = load_session_row(sid_s)
            check(
                recovered.get("chatUUID") == uuid_u
                and recovered.get("turnCount") == before_retry + 1,
                recovered,
            )

            prompt(b, sid_b, 63, "[mock-approval]")
            await_signal(b, "entered")
            while True:
                hold_perm = b.read(2)
                if hold_perm.get("method") != "session/update":
                    break
            check(hold_perm.get("method") == "session/request_permission", hold_perm)
            stale_name = f"{'0' * 64}.lock"
            stale_path = state / "session-leases" / stale_name
            stale_path.parent.mkdir(parents=True, exist_ok=True)
            stale_path.write_bytes(b"")
            os.chmod(stale_path, 0o600)
            c, _ = start()
            check(not stale_path.exists(), "startup sweep did not remove unlocked stale lease file")
            b.send({"id": hold_perm["id"], "result": {"outcome": {
                "outcome": "selected", "optionId": next(
                    o for o in hold_perm["params"]["options"] if o["kind"] == "allow_once"
                )["optionId"]}}})
            check(completed(b, 63), "approval held for sweep test failed")
            servers.append(c)
        finally:
            for server in servers:
                signal(server, "hold").unlink(missing_ok=True)
            for server in servers:
                server.close()


def run_stall_recovery(server, cwd):
    initialize(server, 1, 1)
    timeout = float(server.env["GEMINI_TASK_ACP_STALL_TIMEOUT"])
    a, b = [server.request("session/new", {"cwd": cwd, "mcpServers": []}, i)["result"]["sessionId"]
            for i in (2, 3)]
    marker = "SENSITIVE_MOCK_44719"

    def prompt(i, session, text):
        server.send({"id": i, "method": "session/prompt",
                     "params": {"sessionId": session, "prompt": [{"type": "text", "text": text}]}})

    def expect_stall(i, started, require_unconfirmed_stop=True):
        response, _ = collect_turn(server, i, timeout=timeout + 2)
        elapsed = time.monotonic() - started
        check(timeout <= elapsed <= timeout + 2, f"stall after {elapsed:.2f}s")
        error = response["error"]
        check(error["code"] == -32603 and error["data"]["reason"] == "post_assistant_stall", error)
        check(error["data"].get("code") == "GEMINI_TURN_FAILED", error)
        if require_unconfirmed_stop:
            check(error["data"].get("stopConfirmed") is False, error)
        else:
            check(error["data"].get("stopConfirmed") is not False, error)
        check("1.1 seconds" in error["message"] and "retry" in error["message"], error)
        return response

    started = time.monotonic()
    prompt(4, a, f"[mock-stall] [mock-stop-false] {marker}")
    first = server.read(2)
    check(first.get("method") == "session/update" and first["params"]["sessionId"] == a, "missing A update")
    binding = load_session(server, a)["chatUUID"]
    prompt(5, b, "pong")
    expect_stall(4, started)
    response, updates = collect_turn(server, 5)
    check(response["result"]["stopReason"] == "end_turn", response)
    check(updates and all(m["params"]["sessionId"] == b for m in updates), "late A output")
    prompt(6, a, "hello")
    response, _ = collect_turn(server, 6)
    check(response["error"]["data"]["code"] == "UNSETTLED_TURN", response)
    check(binding and load_session(server, a)["chatUUID"] == binding, "lost A binding")

    a = server.request("session/new", {"cwd": cwd, "mcpServers": []}, 11)["result"]["sessionId"]
    prompt(7, a, "[mock-stall]")
    check(server.read(2).get("method") == "session/update", "missing pre-cancel update")
    started = time.monotonic()
    server.send({"method": "session/cancel", "params": {"sessionId": a}})
    response, _ = collect_turn(server, 7, timeout=2)
    check(response["result"]["stopReason"] == "cancelled" and time.monotonic() - started < 2, response)

    for i, decision in ((8, "allow_once"), (9, "reject_once"), (10, "allow_once")):
        prompt(i, a, "[mock-approval]" + (" [mock-stall]" if i == 10 else ""))
        while True:
            message = server.read(2)
            if message.get("method") != "session/update":
                break
        check(message.get("method") == "session/request_permission", "expected one permission request")
        option = next(o for o in message["params"]["options"] if o["kind"] == decision)
        time.sleep(timeout + 0.15)
        started = time.monotonic()
        server.send({"id": message["id"], "result": {"outcome": {
            "outcome": "selected", "optionId": option["optionId"]}}})
        # collect_turn rejects any duplicate reverse request or late error.
        if i == 10:
            expect_stall(i, started, require_unconfirmed_stop=False)
            prompt(11, a, "reuse-after-confirmed-stop")
            response, _ = collect_turn(server, 11)
            check(response["result"]["stopReason"] == "end_turn", response)
        else:
            response, updates = collect_turn(server, i)
            check(response["result"]["stopReason"] == "end_turn", response)
            expected = "approved" if decision == "allow_once" else "declined"
            check(expected in chunk_text(updates, "agent_message_chunk"), "permission decision lost")

    logs = "".join(server.stderr)
    for directory, _, files in os.walk(server.state.name):
        for name in files:
            if name.endswith(".log"):
                with open(os.path.join(directory, name), encoding="utf-8") as handle:
                    logs += handle.read()
    check(marker not in logs and "Thinking it through" not in logs,
          "sensitive stall data in logs")
    check(any("because=post_assistant_stall" in line and "origin=assistant" in line
              and "stop=0" in line for line in logs.splitlines()), "missing failed Stop metadata")


def run_t3_client(server, authorized):
    check(not any(key.startswith("T3CODE_") for key in server.env), server.env)
    initialize(server, 1, 1, {"name": "T3 Code"})

    created = server.request("session/new", {"cwd": authorized, "mcpServers": []}, 2)
    check("error" not in created, created)
    session_id = created["result"]["sessionId"]
    check(isinstance(session_id, str) and session_id, created)

    server.send({
        "id": 3,
        "method": "session/prompt",
        "params": {
            "sessionId": session_id,
            "prompt": [{"type": "text", "text": "hello t3"}],
        },
    })
    finished, updates = collect_turn(server, 3)
    check("error" not in finished, finished)
    check(finished["result"]["stopReason"] == "end_turn", finished)
    assert_chunks(updates, require_thought=True)
    assert_t3_per_step_thought_ids(updates)
    check(chunk_text(updates, "agent_message_chunk"), updates)

    titled = server.request(
        "session/set_title",
        {"sessionId": session_id, "title": "Protocol Local Title"},
        4,
    )
    check("error" not in titled, titled)
    check(titled["result"]["title"] == "Protocol Local Title", titled)
    stored = load_session(server, session_id)
    check(stored["title"] == "Protocol Local Title", stored)
    check(not any("[ax]" in line and "rename" in line for line in server.stderr), server.stderr)
    check(not any("rename applied" in line for line in server.stderr), server.stderr)


def run_generic_client(server, cwd):
    check(not any(key.startswith("T3CODE_") for key in server.env), server.env)
    initialize(server, 1, 1, {"name": "zed", "title": "Zed"})

    created = server.request("session/new", {"cwd": cwd, "mcpServers": []}, 2)
    check("error" not in created, created)
    session_id = created["result"]["sessionId"]
    check(isinstance(session_id, str) and session_id, created)

    server.send({
        "id": 3,
        "method": "session/prompt",
        "params": {
            "sessionId": session_id,
            "prompt": [{"type": "text", "text": "ping-pong"}],
        },
    })
    finished, updates = collect_turn(server, 3)
    check("error" not in finished, finished)
    check(finished["result"]["stopReason"] == "end_turn", finished)
    assert_chunks(updates, require_thought=True)
    check("pong" in chunk_text(updates, "agent_message_chunk"), updates)

    titled = server.request(
        "session/set_title",
        {"sessionId": session_id, "title": "  Generic Client Title  "},
        4,
    )
    check("error" not in titled, titled)
    check(titled["result"]["title"] == "Generic Client Title", titled)
    listed = server.request("session/list", {}, 5)
    rows = listed["result"]["sessions"]
    match = next(row for row in rows if row["sessionId"] == session_id)
    check(match["title"] == "Generic Client Title", listed)
    stored = load_session(server, session_id)
    check(stored["title"] == "Generic Client Title", stored)
    check(not any("rename applied" in line for line in server.stderr), server.stderr)

    empty = server.request(
        "session/set_title",
        {"sessionId": session_id, "title": "   "},
        6,
    )
    check(empty["error"]["code"] == -32602, empty)
    missing = server.request(
        "session/set_title",
        {"sessionId": "missing", "title": "x"},
        7,
    )
    check(missing["error"]["code"] == -32002, missing)

    closed = server.request("session/close", {"sessionId": session_id}, 8)
    check("error" not in closed, closed)
    check(closed["result"] == {}, closed)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except KeyboardInterrupt:
        kill_active_servers()
        sys.stdout.flush()
        sys.stderr.flush()
        os._exit(130)
    except Exception as error:
        print(f"FAIL {error}", file=sys.stderr, flush=True)
        sys.stdout.flush()
        sys.stderr.flush()
        os._exit(1)
