"""Minimal synchronous stdio client for ACP integration fixtures."""
import json
import os
import select
import subprocess
import time


def spawn(command, env, cwd):
    process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, env=env, cwd=cwd, bufsize=0)
    os.set_blocking(process.stdout.fileno(), False)
    return process


def send(process, payload):
    process.stdin.write((json.dumps(payload) + "\n").encode())
    process.stdin.flush()


def read_until(process, timeout=20.0):
    deadline = time.monotonic() + timeout
    buffer = getattr(process, "_buffer", None)
    if buffer is None:
        buffer = bytearray()
        process._buffer = buffer
    while True:
        newline = buffer.find(b"\n")
        if newline >= 0:
            line = bytes(buffer[:newline])
            del buffer[:newline + 1]
            return json.loads(line)
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise AssertionError(f"timed out; process={process.poll()}")
        if not select.select([process.stdout], [], [], remaining)[0]:
            continue
        try:
            chunk = os.read(process.stdout.fileno(), 65536)
        except BlockingIOError:
            continue
        if not chunk:
            raise AssertionError(f"ACP process exited: {process.poll()} stderr={process.stderr.read()}")
        buffer.extend(chunk)


def call(process, rid, method, params):
    process.updates = []
    send(process, {"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
    while True:
        message = read_until(process)
        if message.get("id") == rid and ("result" in message or "error" in message):
            return message
        if message.get("method") == "session/update":
            update = message.get("params", {}).get("update", {})
            process.updates.append(update)
            if update.get("sessionUpdate") == "agent_message_chunk":
                process.last_text = update["content"]["text"]
            if update.get("sessionUpdate") == "config_option_update":
                process.updated_config = update["configOptions"]
            if update.get("sessionUpdate") == "available_commands_update":
                process.commands = update.get("availableCommands")
