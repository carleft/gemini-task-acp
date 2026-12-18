#!/usr/bin/env python3
"""Replay ACP v1 against `gemini-task-acp acp --mock`."""

import json
import os
import plistlib
import select
import subprocess
import sys
import tempfile
import threading
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.path.join(ROOT, ".build", "gemini-task-acp")


class ProtocolError(AssertionError):
    pass


def check(condition, detail):
    if not condition:
        raise ProtocolError(detail)


class Server:
    def __init__(self, extra_env=None):
        self.state = tempfile.TemporaryDirectory(prefix="gemini-task-acp-")
        env = os.environ.copy()
        env["GEMINI_TASK_ACP_STATE_DIR"] = self.state.name
        env["GEMINI_TASK_ACP_LOG"] = os.path.join(self.state.name, "last-turn.log")
        self.log_path = env["GEMINI_TASK_ACP_LOG"]
        if extra_env:
            for key, value in extra_env.items():
                if value is None:
                    env.pop(key, None)
                else:
                    env[key] = value
        self.proc = subprocess.Popen(
            [BIN, "acp", "--mock"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            text=True,
            bufsize=1,
        )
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
        ready, _, _ = select.select([self.proc.stdout], [], [], timeout)
        if not ready:
            raise ProtocolError("timed out waiting for stdout\n" + "".join(self.stderr))
        line = self.proc.stdout.readline()
        if not line:
            raise ProtocolError("stdout closed\n" + "".join(self.stderr))
        message = json.loads(line)
        check(message.get("jsonrpc") == "2.0", message)
        return message

    def request(self, method, params, request_id, timeout=8):
        self.send({"id": request_id, "method": method, "params": params})
        while True:
            message = self.read(timeout)
            if message.get("id") == request_id and "method" not in message:
                return message

    def close(self):
        if self.proc.stdin:
            self.proc.stdin.close()
        try:
            self.proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.proc.kill()
        self.state.cleanup()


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
    for message in updates:
        update = message["params"]["update"]
        kinds.add(update["sessionUpdate"])
        check(update["sessionUpdate"] in ("agent_message_chunk", "agent_thought_chunk"), message)
        check(update["content"]["type"] == "text", message)
        check(isinstance(update["content"]["text"], str) and update["content"]["text"], message)
    check("agent_message_chunk" in kinds, updates)
    if require_thought:
        check("agent_thought_chunk" in kinds, updates)


def chunk_text(updates, kind):
    parts = []
    for message in updates:
        update = message["params"]["update"]
        if update["sessionUpdate"] == kind:
            parts.append(update["content"]["text"])
    return "".join(parts)


def decide_folder(server, message, kind, counter):
    if message.get("method") != "session/request_permission":
        return False
    counter["n"] += 1
    check(counter["n"] == 1, message)
    call = message["params"]["toolCall"]
    check(call["kind"] == "read", message)
    check(call["rawInput"]["path"] == "/Users/carlzuo/Projects/AI", message)
    check("/Users/carlzuo/Projects/AI" in call["title"], message)
    options = message["params"]["options"]
    option_id = next(option["optionId"] for option in options if option["kind"] == kind)
    server.send({
        "id": message["id"],
        "result": {"outcome": {"outcome": "selected", "optionId": option_id}},
    })
    return True


def assert_model_config(result):
    options = result["configOptions"]
    model_option = next(item for item in options if item.get("category") == "model")
    check(model_option["id"] == "model", result)
    check(model_option["type"] == "select", result)
    check(model_option["currentValue"], result)
    check(model_option["options"], result)
    models = result["models"]
    check(models["currentModelId"] == model_option["currentValue"], result)
    check(models["availableModels"], result)
    return model_option


def main():
    check(os.path.isfile(BIN), f"missing {BIN}; run make first")
    auth = tempfile.TemporaryDirectory(prefix="gemini-task-acp-auth-")
    plist_dir = tempfile.TemporaryDirectory(prefix="gemini-task-acp-plist-")
    try:
        authorized = os.path.realpath(auth.name)
        plist_path = os.path.join(plist_dir.name, "Gemini.plist")
        with open(plist_path, "wb") as handle:
            plistlib.dump({"test_connected_folders": [authorized]}, handle)
        shared_env = {
            "GEMINI_TASK_ACP_PLIST": plist_path,
            "GEMINI_TASK_ACP_USER_ALIAS": "user9",
            "GEMINI_TASK_ACP_TITLE_PREFIX": None,
        }
        server = Server(extra_env=shared_env)
        try:
            run_protocol(server, authorized)
        finally:
            server.close()
        title_server = Server(extra_env=shared_env)
        try:
            run_title_prefix(title_server, authorized)
        finally:
            title_server.close()
    finally:
        auth.cleanup()
        plist_dir.cleanup()
    print("acp mock protocol ok")


def run_protocol(server, authorized):
    initialize(server, 2, 1)
    initialize(server, 1, 2)

    probed = server.request("session/new", {"cwd": "/tmp", "mcpServers": []}, 3)
    probe_id = probed["result"]["sessionId"]
    check(isinstance(probe_id, str) and probe_id, probed)
    assert_model_config(probed["result"])

    switched = server.request("session/set_config_option", {
        "sessionId": probe_id,
        "configId": "model",
        "value": "Hydrogen",
    }, 4)
    current = assert_model_config(switched["result"])
    check(current["currentValue"] == "Hydrogen", switched)

    denied = server.request("session/prompt", {
        "sessionId": probe_id,
        "prompt": [{"type": "text", "text": "hello"}],
    }, 5)
    check("error" in denied, denied)
    check("关联的文件夹" in denied["error"]["message"], denied)

    created = server.request("session/new", {"cwd": authorized, "mcpServers": []}, 6)
    session_id = created["result"]["sessionId"]
    check(isinstance(session_id, str) and session_id, created)
    assert_model_config(created["result"])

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
    thought = chunk_text(updates, "agent_thought_chunk")
    check("Thinking it through" in thought and "\n\n" in thought, thought)
    check("Listing your T3 files..." in thought, thought)

    server.send({
        "id": 8,
        "method": "session/prompt",
        "params": {
            "sessionId": session_id,
            "prompt": [{"type": "text", "text": "second"}],
        },
    })
    server.send({"method": "session/cancel", "params": {"sessionId": session_id}})
    cancelled, _ = collect_turn(server, 8)
    check(cancelled["result"]["stopReason"] == "cancelled", cancelled)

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
    folder_thought = chunk_text(folder_updates, "agent_thought_chunk")
    check("Locating your ai folder" in folder_thought and "\n\n" in folder_thought, folder_thought)
    check("gemini-task-acp" in message_text, folder_updates)
    check("Locating" not in message_text, folder_updates)
    check("Allow access" not in message_text, folder_updates)
    check("查找" not in message_text, folder_updates)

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
    check("session/prompt" in turn_log, turn_log)
    check("session/request_permission" in turn_log, turn_log)
    check("outcome" in turn_log, turn_log)
    check("click decision=reject" in turn_log, turn_log)
    check("stopReason=end_turn" in turn_log, turn_log)
    check("stdout" not in turn_log, turn_log)


def load_session(server, session_id):
    path = os.path.join(server.state.name, "sessions.json")
    with open(path, encoding="utf-8") as handle:
        rows = json.load(handle)
    return next(row for row in rows if row["sessionId"] == session_id)


def wait_for_title(server, session_id, prefix):
    deadline = time.time() + 4
    last = ""
    while time.time() < deadline:
        try:
            row = load_session(server, session_id)
        except (OSError, json.JSONDecodeError, StopIteration, KeyError):
            time.sleep(0.05)
            continue
        title = row.get("title") or ""
        last = title
        if row.get("renamed") is True and title.startswith(prefix):
            return row
        time.sleep(0.05)
    raise ProtocolError(f"title {last!r} did not gain {prefix!r}\n" + "".join(server.stderr))


def rename_applied_lines(server):
    return [line for line in list(server.stderr) if "rename applied" in line]


def run_title_prefix(server, authorized):
    initialize(server, 1, 1, {"name": "T3 Code"})
    created = server.request("session/new", {"cwd": authorized, "mcpServers": []}, 2)
    session_id = created["result"]["sessionId"]
    server.send({
        "id": 3,
        "method": "session/prompt",
        "params": {
            "sessionId": session_id,
            "prompt": [{"type": "text", "text": "给会话加标题"}],
        },
    })
    finished, updates = collect_turn(server, 3)
    check(finished["result"]["stopReason"] == "end_turn", finished)
    assert_chunks(updates, require_thought=True)
    row = wait_for_title(server, session_id, "[T3] ")
    deadline = time.time() + 4
    applied = rename_applied_lines(server)
    while time.time() < deadline and len(applied) < 1:
        time.sleep(0.05)
        applied = rename_applied_lines(server)
    check(len(applied) == 1, applied or server.stderr)
    check("[T3] " in applied[0], applied)
    title = row["title"]
    check(title.startswith("[T3] "), title)

    server.send({
        "id": 4,
        "method": "session/prompt",
        "params": {
            "sessionId": session_id,
            "prompt": [{"type": "text", "text": "第二轮不要改名"}],
        },
    })
    again, again_updates = collect_turn(server, 4)
    check(again["result"]["stopReason"] == "end_turn", again)
    assert_chunks(again_updates, require_thought=True)
    time.sleep(0.4)
    check(rename_applied_lines(server) == applied, rename_applied_lines(server))
    later = load_session(server, session_id)
    check(later["title"] == title, later)
    check(later["renamed"] is True, later)
    check(later["turnCount"] == 2, later)


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print(f"FAIL {error}", file=sys.stderr)
        sys.exit(1)
