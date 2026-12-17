#!/usr/bin/env python3
"""Replay ACP v1 against `gemini-task-acp acp --mock`."""

import json
import os
import select
import subprocess
import sys
import tempfile
import threading

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.path.join(ROOT, ".build", "gemini-task-acp")


class ProtocolError(AssertionError):
    pass


def check(condition, detail):
    if not condition:
        raise ProtocolError(detail)


class Server:
    def __init__(self):
        self.state = tempfile.TemporaryDirectory(prefix="gemini-task-acp-")
        env = os.environ.copy()
        env["GEMINI_TASK_ACP_STATE_DIR"] = self.state.name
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


def initialize(server, version, request_id):
    response = server.request("initialize", {"protocolVersion": version, "clientCapabilities": {}}, request_id)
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


def assert_chunks(updates):
    check(updates, updates)
    for message in updates:
        update = message["params"]["update"]
        check(update["sessionUpdate"] == "agent_message_chunk", message)
        check(update["content"]["type"] == "text", message)
        check(isinstance(update["content"]["text"], str) and update["content"]["text"], message)


def main():
    check(os.path.isfile(BIN), f"missing {BIN}; run make first")
    server = Server()
    try:
        initialize(server, 2, 1)
        initialize(server, 1, 2)
        created = server.request("session/new", {"cwd": "/tmp/gemini-task-acp-mock", "mcpServers": []}, 3)
        session_id = created["result"]["sessionId"]
        check(isinstance(session_id, str) and session_id, created)

        server.send({
            "id": 4,
            "method": "session/prompt",
            "params": {
                "sessionId": session_id,
                "prompt": [{"type": "text", "text": "hello"}],
            },
        })
        finished, updates = collect_turn(server, 4)
        assert_chunks(updates)
        check(finished["result"]["stopReason"] == "end_turn", finished)

        server.send({
            "id": 5,
            "method": "session/prompt",
            "params": {
                "sessionId": session_id,
                "prompt": [{"type": "text", "text": "second"}],
            },
        })
        server.send({"method": "session/cancel", "params": {"sessionId": session_id}})
        cancelled, _ = collect_turn(server, 5)
        check(cancelled["result"]["stopReason"] == "cancelled", cancelled)

        server.send({
            "id": 6,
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

        approved, approval_updates = collect_turn(server, 6, on_message=answer)
        assert_chunks(approval_updates)
        check(approved["result"]["stopReason"] == "end_turn", approved)
        text = "".join(message["params"]["update"]["content"]["text"] for message in approval_updates)
        check("approved" in text, approval_updates)
    finally:
        server.close()
    print("acp mock protocol ok")


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print(f"FAIL {error}", file=sys.stderr)
        sys.exit(1)
