#!/usr/bin/env python3
"""Offline ACP Worker integration. Optional second argument names the compiled Zig example."""
import json
import os
import sys
import tempfile
import threading
import time
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from acp_client import call, read_until, send, spawn


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.calls.append(request)
        tool = any(t["function"]["name"] == "zpi_alpha__check" for t in request.get("tools", []))
        last = request["messages"][-1]
        if last["role"] == "user" and last["content"].startswith("todos "):
            todos = json.loads(last["content"][6:])
            delta = {"tool_calls": [{"index": 0, "id": f"todo{len(self.server.calls)}", "type": "function",
                                     "function": {"name": "todo", "arguments": json.dumps({"todos": todos})}}]}
            reason = "tool_calls"
        elif tool and request["messages"][-1]["role"] == "user":
            delta = {"tool_calls": [{"index": 0, "id": "abc", "type": "function",
                                     "function": {"name": "zpi_alpha__check", "arguments": "{}"}}]}
            reason = "tool_calls"
        else:
            delta, reason = {"content": "done"}, "stop"
        chunk = {"choices": [{"index": 0, "delta": delta, "finish_reason": reason}]}
        body = b"data: " + json.dumps(chunk).encode() + b"\n\ndata: [DONE]\n\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def worker(root, name):
    directory = root / name
    directory.mkdir()
    (directory / "zpi-plugin.json").write_text(json.dumps({
        "manifestVersion": 1, "apiMajor": 1, "id": name, "version": "1.0.0", "entry": "main.mjs",
    }))
    (directory / "main.mjs").write_text(r"""
import { appendFileSync } from 'node:fs';
const log = (...args) => appendFileSync('events', [PLUGIN, ...args].join(' ') + '\n');
export default function(api) {
  log('setup');
  api.on('session_open', (e, ctx) => log('open', e.reason, ctx.session.id));
  api.on('session_close', (e, ctx) => log('close', e.reason, ctx.session.id));
  api.onDispose(() => log('dispose'));
  api.command({ name: 'echo', description: 'Local echo', run(args, ctx) {
    if (!Object.isFrozen(ctx.acp)) throw Error('mutable');
    return { text: JSON.stringify([ctx.session.id, ctx.acp, args]) };
  }});
  api.command({ name: 'wait', description: 'Wait for cancel', async run(_, ctx) {
    ctx.progress('waiting for cancel');
    log('waiting');
    await new Promise(resolve => ctx.signal.addEventListener('abort', resolve, {once:true}));
    log('aborted');
    return { text: 'late reply' };
  }});
  api.command({ name: 'stream', description: 'Report progress', run(_, ctx) {
    ctx.progress('first');
    ctx.progress('second');
    return {text: 'finished'};
  }});
  api.command({ name: 'crash', description: 'Crash fixture', run() { process.exit(1); } });
  api.tool({ name: 'check', description: 'Check the plugin tool',
    parameters: { type:'object', properties:{}, additionalProperties:false },
    run(_, ctx) { return {text: ctx.acp ? 'unexpected context' : 'worker tool ok'}; } });
}
""".replace("PLUGIN", json.dumps(name)))
    return directory


def events(root):
    log = root / "events"
    return log.read_text().splitlines() if log.exists() else []


@contextmanager
def client(binary, root, *args, plan=True):
    env = dict(PATH=os.environ["PATH"], PI_CODING_AGENT_DIR=str(root / "agent"),
               PI_CODING_AGENT_SESSION_DIR=str(root / "sessions"))
    p = spawn([str(binary), "--mode", "acp", "--no-proxy", "--provider", "fixture",
               "--model", "demo", "--models-file", str(root / "models.json"), *map(str, args)], env, root)
    try:
        caps = {"plan": {}, "fs": {"readTextFile": True, "writeTextFile": "bad"}} if plan else {}
        if plan is None:
            caps["plan"] = None
        assert "result" in call(p, 1, "initialize", {"protocolVersion": 1, "clientCapabilities": caps})
        yield p
    finally:
        p.stdin.close()
        try:
            p.wait(timeout=6)
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()
        assert p.returncode in (0, 143), p.stderr.read()


def session(p, root, rid, previous=None):
    params = {"cwd": str(root), "mcpServers": []}
    if previous:
        params["sessionId"] = previous
    result = call(p, rid, "session/load" if previous else "session/new", params)["result"]
    sid = previous or result["sessionId"]
    update = read_until(p)["params"]
    assert update["sessionId"] == sid, update
    p.commands = update["update"]["availableCommands"]
    return sid


def params(sid, text):
    return {"sessionId": sid, "prompt": [{"type": "text", "text": text}]}


def prompt(p, sid, rid, text):
    p.last_text = ""
    reply = call(p, rid, "session/prompt", params(sid, text))
    assert reply["result"]["stopReason"] == "end_turn", reply
    return p.last_text


def exercise(binary, root, server, example):
    agent = root / "agent"
    agent.mkdir()
    alpha, beta = worker(root, "alpha"), worker(root, "beta")
    (agent / "settings.json").write_text(json.dumps({"plugins": [str(alpha)]}))
    with client(binary, root) as p:
        sid = session(p, root, 2)
        assert all(not cmd["name"].startswith("plugin:") for cmd in p.commands)
        assert "Unknown" in prompt(p, sid, 3, "/plugin:alpha:echo local-argument-7xx9")
    assert not events(root)
    flags = ["--plugin", alpha, "--plugin", beta]
    with client(binary, root, *flags) as p:
        assert events(root) == ["alpha setup", "beta setup"]
        sid = session(p, root, 2)
        names = {cmd["name"]: cmd["description"] for cmd in p.commands}
        assert names["plugin:alpha:echo"] == names["plugin:beta:echo"] == "Local echo"
        opaque, caps, args = json.loads(prompt(p, sid, 3, " /plugin:alpha:echo  local-argument-7xx9  text  "))
        assert opaque != sid and args == "local-argument-7xx9  text  "
        assert caps == {"readTextFile": True, "writeTextFile": False, "terminal": False, "planUpdates": True}
        assert not any("toolCallId" in u for u in p.updates)
        assert prompt(p, sid, 31, "/plugin:alpha:stream") == "finished"
        cards = [u for u in p.updates if "toolCallId" in u]
        assert len({u["toolCallId"] for u in cards}) == 1
        assert [u["status"] for u in cards] == ["in_progress"] * 3 + ["completed"], cards
        assert [u["content"][0]["content"]["text"] for u in cards[1:-1]] == ["first", "second"]
        assert "Unknown" in prompt(p, sid, 4, "/plugin:bad:command local-argument-7xx9")
        assert "InvalidArguments" in prompt(p, sid, 5, "/plugin:alpha:echo " + "a" * 8193)
        assert "Reloaded" in prompt(p, sid, 6, "/reload")
        assert "error" in call(p, 7, "session/new", {"cwd": "relative"})
        assert "error" in call(p, 8, "session/load", {"cwd": str(root), "sessionId": "invalid"})
        assert events(root)[2:] == [f"alpha open new {opaque}", f"beta open new {opaque}"]
        prompt(p, sid, 9, "/plan on")
        assert not any(c["name"].startswith("plugin:") for c in p.commands)
        assert "disabled" in prompt(p, sid, 10, "/plugin:alpha:echo local-argument-7xx9")
        prompt(p, sid, 11, "/plan off")
        send(p, {"jsonrpc": "2.0", "id": 12, "method": "session/prompt",
                 "params": params(sid, "/plugin:alpha:wait")})
        deadline = time.monotonic() + 5
        while "alpha waiting" not in events(root):
            assert time.monotonic() < deadline, events(root)
            time.sleep(0.01)
        # The worker cannot complete until cancellation. Check true streaming.
        start = read_until(p, 5)["params"]["update"]
        progress = read_until(p, 5)["params"]["update"]
        assert start["sessionUpdate"] == "tool_call" and start["toolCallId"] != cards[0]["toolCallId"]
        assert progress["toolCallId"] == start["toolCallId"] and progress["status"] == "in_progress"
        assert progress["content"][0]["content"]["text"] == "waiting for cancel"
        send(p, {"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": sid}})
        close = read_until(p)["params"]["update"]
        assert close["toolCallId"] == start["toolCallId"] and close["status"] == "failed"
        while True:
            message = read_until(p)
            assert "toolCallId" not in str(message)
            assert "late reply" not in str(message)
            if message.get("id") == 12:
                assert message["result"]["stopReason"] == "cancelled"
                break
        assert "alpha aborted" in events(root)
        assert json.loads(prompt(p, sid, 13, "/plugin:alpha:echo"))[0] == opaque
        assert not server.calls
        assert prompt(p, sid, 14, "use tool") == "done"
        assert len(server.calls) == 2 and "worker tool ok" in str(server.calls[-1]["messages"])
        assert "local-argument-7xx9" not in str(server.calls) and "local-argument-7xx9" not in Path(sid).read_text()
        second = session(p, root, 15)
        next_id = json.loads(prompt(p, second, 16, "/plugin:beta:echo"))[0]
        assert next_id != opaque
        assert events(root)[-4:] == [f"beta close new {opaque}", f"alpha close new {opaque}",
                                    f"alpha open new {next_id}", f"beta open new {next_id}"]
        session(p, root, 17, sid)
        restored = json.loads(prompt(p, sid, 18, "/plugin:alpha:echo"))[0]
        assert restored not in (opaque, next_id)
        assert events(root)[-4:] == [f"beta close resume {next_id}", f"alpha close resume {next_id}",
                                    f"alpha open resume {restored}", f"beta open resume {restored}"]
        assert "failed" in prompt(p, sid, 19, "/plugin:beta:crash")
        assert not any(c["name"].startswith("plugin:beta:") for c in p.commands)
        assert "Unavailable" in prompt(p, sid, 20, "/plugin:beta:echo local-argument-7xx9")
        assert json.loads(prompt(p, sid, 21, "/plugin:alpha:echo"))[0] == restored
        assert len(server.calls) == 2
    assert events(root)[-2:] == [f"alpha close exit {restored}", "alpha dispose"]
    with client(binary, root, "--plugin", alpha, "--no-tools", "--no-session", plan=False) as p:
        sid = session(p, root, 2)
        first, caps, _ = json.loads(prompt(p, sid, 3, "/plugin:alpha:echo"))
        assert not any(caps.values())
        assert prompt(p, sid, 4, "no tools") == "done"
        assert not server.calls[-1].get("tools")
        again = session(p, root, 5)
        assert json.loads(prompt(p, again, 6, "/plugin:alpha:echo"))[0] != first
        p.terminate()
        assert p.wait(timeout=6) == 143
    assert events(root)[-1] == "alpha dispose"
    # A one-time startup grant cannot authorize command dispatch.
    audit = root / "audit.jsonl"
    policy = root / "policy.json"
    policy.write_text(json.dumps({"version": 1, "grants": [{"capability": "process.exec", "effect": "allow"}]}))
    policy.chmod(0o600)
    with client(binary, root, "--plugin", alpha, "--security", "secure", "--audit-log", audit,
                "--security-policy", policy, "--allow-capability-once", "extension.load") as p:
        sid = session(p, root, 2)
        assert "CapabilityDenied" in prompt(p, sid, 3, "/plugin:alpha:echo local-argument-7xx9")
    assert "extension.load" in audit.read_text() and "local-argument-7xx9" not in audit.read_text()
    assert len(server.calls) == 3
    if example:
        for enabled in (False, True):  # cold setup, then lazy catalog reuse
            with client(binary, root, "--plugin", example, plan=enabled) as p:
                sid = session(p, root, 2)
                reply = prompt(p, sid, 3, "/plugin:acp-example:info")
                assert ("updates advertised" if enabled else "updates not advertised") in reply, reply


def check_plans(binary, root):
    for capability in (False, None, True):
        with client(binary, root, "--no-session", "--no-plugins", plan=capability) as p:
            sid = session(p, root, 2)

            def change(rid, items):
                prompt(p, sid, rid, "todos " + json.dumps(items))
                return [u for u in p.updates if u["sessionUpdate"].startswith("plan")]

            items = [{"content": "inspect", "status": "in_progress"},
                     {"content": "cancelled", "status": "cancelled"}, {"content": "verify"}]
            first, = change(3, items)
            assert first["sessionUpdate"] == ("plan_update" if capability else "plan"), first
            plan = first["plan"] if capability else first
            assert plan["entries"] == [{"content": "inspect", "priority": "medium", "status": "in_progress"},
                                       {"content": "verify", "priority": "medium", "status": "pending"}], plan
            assert not change(4, items)
            items[0]["status"] = "completed"
            second, = change(5, items)
            updated = second["plan"] if capability else second
            assert len(updated["entries"]) == 2 and updated["entries"][0]["status"] == "completed"
            clear, = change(6, [])
            if capability:
                assert plan["type"] == "items" and plan["planId"] == updated["planId"]
                assert clear == {"sessionUpdate": "plan_removed", "planId": plan["planId"]}
            else:
                assert clear == {"sessionUpdate": "plan", "entries": []}
            assert not change(7, [])


def main():
    binary = Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/zpi").resolve()
    example = Path(sys.argv[2]).resolve() if len(sys.argv) > 2 else None
    with tempfile.TemporaryDirectory(prefix="zpi-acp-plugin-") as tmp:
        root = Path(tmp).resolve()
        with ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server:
            server.calls = []
            threading.Thread(target=server.serve_forever, daemon=True).start()
            (root / "models.json").write_text(json.dumps({"providers": {"fixture": {
                "api": "openai-completions", "baseUrl": f"http://127.0.0.1:{server.server_port}/v1",
                "apiKey": "fixture", "models": [{"id": "demo"}]}}}))
            try:
                exercise(binary, root, server, example)
                check_plans(binary, root)
            finally:
                server.shutdown()
    print("ACP plugin integration passed: selection, context, tools, sessions, cancellation, cleanup")


if __name__ == "__main__":
    main()
