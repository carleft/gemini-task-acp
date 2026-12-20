#!/usr/bin/env python3
"""Replay ACP v1 against `gemini-task-acp acp --mock`."""

import json
import os
import plistlib
import re
import select
import sqlite3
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
    def __init__(self, extra_env=None, args=None):
        self.state = tempfile.TemporaryDirectory(prefix="gemini-task-acp-")
        env = os.environ.copy()
        env["GEMINI_TASK_ACP_STATE_DIR"] = self.state.name
        env["GEMINI_TASK_ACP_LOG"] = os.path.join(self.state.name, "last-turn.log")
        self.log_path = env["GEMINI_TASK_ACP_LOG"]
        for key in list(env):
            if key.startswith("T3CODE_"):
                env.pop(key, None)
        for key in ("GEMINI_TASK_ACP_T3_STATE_DB",):
            env.pop(key, None)
        if extra_env:
            for key, value in extra_env.items():
                if value is None:
                    env.pop(key, None)
                else:
                    env[key] = value
        self.env = env
        self.proc = subprocess.Popen(
            [BIN] + (args if args is not None else ["acp", "--mock"]),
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
    check(result["agentCapabilities"]["sessionCapabilities"]["title"] == {}, response)
    check(result["agentCapabilities"]["sessionCapabilities"]["resume"] == {}, response)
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
            ),
            message,
        )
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
        db_dir = tempfile.TemporaryDirectory(prefix="gemini-task-acp-t3-")
        try:
            database = os.path.join(db_dir.name, "statev2.sqlite")
            thread_id = "thread-title-sync"
            write_t3_title(database, thread_id, "查询当前模型身份")
            t3_server = Server(extra_env={
                **shared_env,
                "T3CODE_THREAD_ID": thread_id,
                "GEMINI_TASK_ACP_T3_STATE_DB": database,
            })
            try:
                run_t3_title_sync(t3_server, authorized, database, thread_id)
            finally:
                t3_server.close()
        finally:
            db_dir.cleanup()
        generic_dir = tempfile.TemporaryDirectory(prefix="gemini-task-acp-generic-")
        try:
            empty_plist = os.path.join(generic_dir.name, "empty.plist")
            with open(empty_plist, "wb") as handle:
                plistlib.dump({}, handle)
            cwd = os.path.join(generic_dir.name, "project")
            os.makedirs(cwd, exist_ok=True)
            generic_server = Server(
                extra_env={
                    "GEMINI_TASK_ACP_PLIST": empty_plist,
                    "GEMINI_TASK_ACP_USER_ALIAS": "user9",
                    "GEMINI_TASK_ACP_ALLOW_FOLDERLESS": "1",
                    "GEMINI_TASK_ACP_TITLE_PREFIX": None,
                    "GEMINI_TASK_ACP_CLIENT_ADAPTER": None,
                    "GEMINI_TASK_ACP_SCRATCH_DIRS": None,
                },
                args=["--mock"],
            )
            try:
                run_generic_client(generic_server, cwd)
            finally:
                generic_server.close()
        finally:
            generic_dir.cleanup()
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


def load_session(server, session_id):
    path = os.path.join(server.state.name, "sessions.json")
    with open(path, encoding="utf-8") as handle:
        rows = json.load(handle)
    return next(row for row in rows if row["sessionId"] == session_id)


def rename_applied_lines(server):
    return [
        line for line in list(server.stderr) if "rename applied" in line
    ]


def wait_for_renames(server, count):
    deadline = time.time() + 4
    applied = rename_applied_lines(server)
    while time.time() < deadline and len(applied) < count:
        time.sleep(0.05)
        applied = rename_applied_lines(server)
    return applied


def write_t3_title(path, thread_id, title):
    connection = sqlite3.connect(path)
    connection.execute("PRAGMA journal_mode=DELETE")
    connection.execute(
        """
        CREATE TABLE IF NOT EXISTS orchestration_v2_projection_threads (
            thread_id TEXT PRIMARY KEY,
            title TEXT NOT NULL
        )
        """
    )
    connection.execute(
        """
        INSERT INTO orchestration_v2_projection_threads (thread_id, title)
        VALUES (?, ?)
        ON CONFLICT(thread_id) DO UPDATE SET title = excluded.title
        """,
        (thread_id, title),
    )
    connection.commit()
    connection.close()


def wait_for_exact_title(server, session_id, title):
    deadline = time.time() + 4
    last = None
    while time.time() < deadline:
        try:
            row = load_session(server, session_id)
        except (OSError, json.JSONDecodeError, StopIteration, KeyError):
            time.sleep(0.05)
            continue
        last = row
        if row.get("renamed") is True and row.get("title") == title and row.get("lastSyncedTitle") == title:
            return row
        time.sleep(0.05)
    raise ProtocolError(f"title did not become {title!r}: {last}\n" + "".join(server.stderr))


def prompt_turn(server, session_id, request_id, text):
    server.send({
        "id": request_id,
        "method": "session/prompt",
        "params": {
            "sessionId": session_id,
            "prompt": [{"type": "text", "text": text}],
        },
    })
    finished, updates = collect_turn(server, request_id)
    check(finished["result"]["stopReason"] == "end_turn", finished)
    assert_chunks(updates, require_thought=True)
    return updates


def run_title_prefix(server, authorized):
    initialize(server, 1, 1, {"name": "T3 Code"})
    created = server.request("session/new", {"cwd": authorized, "mcpServers": []}, 2)
    session_id = created["result"]["sessionId"]
    first_updates = prompt_turn(
        server,
        session_id,
        3,
        "Gemini Model Identification\n<user_request>\n给会话加标题\n</user_request>\n",
    )
    assert_t3_per_step_thought_ids(first_updates)
    row = wait_for_exact_title(server, session_id, "[T3] 给会话加标题")
    applied = wait_for_renames(server, 1)
    check(len(applied) == 1, applied or server.stderr)
    check("[ax] turnId=- obsSeq=0 rename applied" in applied[0], applied)
    check("source=prompt" in applied[0], applied)
    check("titleLen=" in applied[0], applied)
    check("Listing projects" not in row["title"], row)

    second_updates = prompt_turn(server, session_id, 4, "<user_request>第二轮不要改名</user_request>")
    assert_t3_per_step_thought_ids(second_updates)
    time.sleep(0.4)
    check(rename_applied_lines(server) == applied, rename_applied_lines(server))
    later = load_session(server, session_id)
    check(later["title"] == "[T3] 给会话加标题", later)
    check(later["lastSyncedTitle"] == "[T3] 给会话加标题", later)
    check(later["turnCount"] == 2, later)

    pushed = server.request("session/set_title", {"sessionId": session_id, "title": "协议标题"}, 5)
    check(pushed["result"]["title"] == "[T3] 协议标题", pushed)
    wait_for_exact_title(server, session_id, "[T3] 协议标题")
    protocol_lines = wait_for_renames(server, 2)
    check(len(protocol_lines) == 2, protocol_lines)
    check("[ax] turnId=- obsSeq=0 rename applied" in protocol_lines[-1], protocol_lines)
    check("source=protocol" in protocol_lines[-1], protocol_lines)
    check("titleLen=" in protocol_lines[-1], protocol_lines)
    third_updates = prompt_turn(server, session_id, 6, "<user_request>第三轮仍不改名</user_request>")
    assert_t3_per_step_thought_ids(third_updates)
    time.sleep(0.4)
    check(rename_applied_lines(server) == protocol_lines, rename_applied_lines(server))
    kept = load_session(server, session_id)
    check(kept["lastSyncedTitle"] == "[T3] 协议标题", kept)
    check(kept["turnCount"] == 3, kept)


def run_t3_title_sync(server, authorized, database, thread_id):
    initialize(server, 1, 1, {"name": "T3 Code"})
    created = server.request(
        "session/new",
        {
            "cwd": authorized,
            "mcpServers": [
                {
                    "name": "t3-code",
                    "env": [{"name": "T3CODE_THREAD_ID", "value": thread_id}],
                }
            ],
        },
        2,
    )
    session_id = created["result"]["sessionId"]
    first_updates = prompt_turn(
        server,
        session_id,
        3,
        "<user_request>这是用户原话不应该被用</user_request>",
    )
    assert_t3_per_step_thought_ids(first_updates)
    first = wait_for_exact_title(server, session_id, "[T3] 查询当前模型身份")
    applied = wait_for_renames(server, 1)
    check(len(applied) == 1, applied or server.stderr)
    check("[ax] turnId=- obsSeq=0 rename applied" in applied[0], applied)
    check("source=t3" in applied[0], applied)
    check("titleLen=" in applied[0], applied)
    check(first["t3ThreadID"] == thread_id, first)
    check("不应该被用" not in first["title"], first)

    second_updates = prompt_turn(server, session_id, 4, "<user_request>第二轮标题没变</user_request>")
    assert_t3_per_step_thought_ids(second_updates)
    time.sleep(0.4)
    check(rename_applied_lines(server) == applied, rename_applied_lines(server))
    second = load_session(server, session_id)
    check(second["lastSyncedTitle"] == "[T3] 查询当前模型身份", second)
    check(second["turnCount"] == 2, second)

    write_t3_title(database, thread_id, "用户改了线程名")
    # Renames immediately on T3 statev2.sqlite update without waiting for another prompt.
    immediate = wait_for_exact_title(server, session_id, "[T3] 用户改了线程名")
    renamed = wait_for_renames(server, 2)
    check(len(renamed) == 2, renamed)
    check("[ax] turnId=- obsSeq=0 rename applied" in renamed[-1], renamed)
    check("source=t3" in renamed[-1], renamed)
    check(immediate["turnCount"] == 2, immediate)

    third_updates = prompt_turn(server, session_id, 5, "<user_request>第三轮标题保持不变</user_request>")
    assert_t3_per_step_thought_ids(third_updates)
    time.sleep(0.4)
    check(rename_applied_lines(server) == renamed, rename_applied_lines(server))
    third = load_session(server, session_id)
    check(third["lastSyncedTitle"] == "[T3] 用户改了线程名", third)
    check(third["turnCount"] == 3, third)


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
        {"sessionId": session_id, "title": "通用客户端标题"},
        4,
    )
    check("error" not in titled, titled)
    check(titled["result"]["title"] == "[Zed] 通用客户端标题", titled)

    closed = server.request("session/close", {"sessionId": session_id}, 5)
    check("error" not in closed, closed)
    check(closed["result"] == {}, closed)


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print(f"FAIL {error}", file=sys.stderr)
        sys.exit(1)
