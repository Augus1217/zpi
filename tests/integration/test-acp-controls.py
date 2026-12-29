#!/usr/bin/env python3
"""Exercise ACP v1 settings, local slash commands and model reload during background work."""
import json
import os
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from acp_client import call, read_until, send, spawn


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.requests.append(request)
        messages = request["messages"]
        user = next(m["content"] for m in reversed(messages) if m["role"] == "user")
        role = messages[-1]["role"]
        self.server.routes.append((user, role, self.path, self.headers.get("Authorization")))

        def tool(name, args):
            return {"tool_calls": [{"index": 0, "id": name + "1", "type": "function",
                                    "function": {"name": name, "arguments": json.dumps(args)}}]}

        delta = {"content": "ok"}
        if user == "launch" and role == "user":
            delta = tool("subagent", {"task": "hold", "background": True, "name": "worker"})
        if user == "hold":
            if role == "user":
                self.server.child_started.set()
                assert self.server.release_child.wait(timeout=15)
                delta = tool("read", {"path": "fixture.txt"})
            else:
                self.server.child_followup.set()
        reason = "tool_calls" if "tool_calls" in delta else "stop"
        chunk = {"choices": [{"index": 0, "delta": delta, "finish_reason": reason}],
                 "usage": {"prompt_tokens": 42, "completion_tokens": 11, "total_tokens": 53}}
        body = b"data: " + json.dumps(chunk).encode() + b"\n\ndata: [DONE]\n\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def main():
    binary = Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/zpi").resolve()
    with tempfile.TemporaryDirectory(prefix="zpi-acp-controls-") as directory:
        root = Path(directory)
        server = ThreadingHTTPServer(("127.0.0.1", 0), Provider)
        server.daemon_threads = True
        server.requests = []
        server.routes = []
        server.child_started = threading.Event()
        server.release_child = threading.Event()
        server.child_followup = threading.Event()
        threading.Thread(target=server.serve_forever, daemon=True).start()
        models = root / "models.json"
        models.write_text(json.dumps({"providers": {"acpctl": {
            "api": "openai-completions",
            "baseUrl": f"http://127.0.0.1:{server.server_port}/v1",
            "apiKey": "fixture",
            "models": [{"id": "ctl-model", "maxTokens": 512,
                        "cost": {"input": 1, "output": 2, "cacheRead": 0, "cacheWrite": 0}}],
        }}}))
        skills = root / ".zpi" / "agent" / "skills" / "demo"
        skills.mkdir(parents=True)
        (skills / "SKILL.md").write_text("---\nname: acp-demo\ndescription: ACP demo skill\n---\nDemo body.\n")
        env = {k: v for k, v in os.environ.items() if k not in (
            "OPENAI_API_KEY", "OPENAI_BASE_URL", "ZPI_MODELS_FILE", "PI_CODING_AGENT_DIR",
            "PI_CODING_AGENT_SESSION_DIR")}
        env["HOME"] = str(root)
        env["PI_CODING_AGENT_DIR"] = str(root / ".zpi" / "agent")
        process = spawn([str(binary), "--mode", "acp", "--no-proxy", "--models-file", str(models),
                         "--provider", "acpctl", "--model", "ctl-model", "--cwd", str(root)], env, root)
        try:
            send(process, {"jsonrpc": "2.0", "method": "initialize", "params": {"protocolVersion": 1}})
            init = call(process, 1, "initialize", {"protocolVersion": 2, "clientCapabilities": {}})
            assert init["result"]["protocolVersion"] == 1, init
            send(process, {"jsonrpc": "2.0", "method": "session/new", "params": {"cwd": str(root)}})
            send(process, {"jsonrpc": "2.0", "method": "_test/unknown", "params": {}})
            send(process, {"jsonrpc": "2.0", "id": None, "method": "_test/unknown", "params": {}})
            unknown = read_until(process)
            assert unknown["id"] is None and unknown["error"]["code"] == -32601, unknown
            created = call(process, 2, "session/new", {"cwd": str(root), "mcpServers": []})
            assert "result" in created, created
            session_id = created["result"]["sessionId"]
            config = {option["id"]: option for option in created["result"]["configOptions"]}
            assert set(config) == {"model", "thought_level", "mode"}, config
            assert config["mode"]["category"] == "mode" and config["mode"]["currentValue"] == "default", config
            thought = config["thought_level"]
            assert thought["category"] == "thought_level" and thought["type"] == "select", thought
            thinking_values = [option["value"] for option in thought["options"]]
            assert thinking_values == ["off", "minimal", "low", "medium", "high", "xhigh", "max"], thought
            assert thought["currentValue"] in thinking_values, thought

            changed = call(process, 3, "session/set_config_option", {
                "sessionId": session_id, "configId": "thought_level", "value": "high",
            })
            assert "result" in changed, changed
            current = {option["id"]: option["currentValue"] for option in changed["result"]["configOptions"]}
            assert current["thought_level"] == "high", changed
            assert current["model"] == "acpctl/ctl-model", changed
            rejected = call(process, 4, "session/set_config_option", {
                "sessionId": session_id, "configId": "thought_level", "value": "turbo",
            })
            assert "error" in rejected, rejected
            unknown = call(process, 5, "session/set_config_option", {
                "sessionId": session_id, "configId": "nope", "value": "high",
            })
            assert "error" in unknown, unknown

            # The command list arrives as a session/update notification right
            # after the session/new response. Interleaved notifications are
            # captured while the request is in flight.
            commands = getattr(process, "commands", None)
            deadline = time.monotonic() + 10
            while commands is None and time.monotonic() < deadline:
                message = read_until(process, max(0.1, deadline - time.monotonic()))
                if message.get("method") != "session/update":
                    continue
                update = message["params"]["update"]
                if update.get("sessionUpdate") == "available_commands_update":
                    commands = update["availableCommands"]
            assert commands is not None, "no available_commands_update"
            names = {command["name"] for command in commands}
            assert "skill:acp-demo" in names, names
            for command in commands:
                assert isinstance(command["name"], str) and not command["name"].startswith("/"), command
                assert isinstance(command["description"], str) and command["description"], command

            assert "reload" in names, names

            def prompt(rid, text):
                result = call(process, rid, "session/prompt", {
                    "sessionId": session_id, "prompt": [{"type": "text", "text": text}],
                })
                assert result["result"]["stopReason"] == "end_turn", result

            def local_command(rid, text, expected):
                process.last_text = ""
                before = len(server.requests)
                prompt(rid, text)
                assert expected in process.last_text, process.last_text
                assert len(server.requests) == before, server.requests

            def check_config(key, value):
                updates = [u["configOptions"] for u in process.updates if u["sessionUpdate"] == "config_option_update"]
                assert len(updates) == 1 and len(updates[0]) == 3, updates
                assert {o["id"]: o["currentValue"] for o in updates[0]}[key] == value, updates

            def check_cost(value):
                usage = [u for u in process.updates if u["sessionUpdate"] == "usage_update"]
                assert len(usage) == 1 and abs(usage[0]["cost"]["amount"] - value) < 1e-12, usage

            local_command(None, "/plan on", "enabled")
            check_config("mode", "plan")
            local_command(21, "/plan off", "disabled")
            check_config("mode", "default")
            local_command(22, "/thinking low", "low")
            check_config("thought_level", "low")
            local_command(23, "/thinking high", "high")
            check_config("thought_level", "high")

            def link_prompt(rid, blocks):
                return call(process, rid, "session/prompt", {"sessionId": session_id, "prompt": blocks})

            link = {"type": "resource_link", "uri": (root / "note.txt").as_uri(),
                    "name": "/reload status @git:diff sample"}
            assert link_prompt(24, [dict(link, uri=1)])["error"]["code"] == -32602
            assert link_prompt(25, [link])["result"]["stopReason"] == "end_turn"
            assert json.loads(server.routes[-1][0]) == link
            check_cost(0.000064)
            assert link_prompt(26, [{"type": "text", "text": "before"}, link,
                                    {"type": "text", "text": "after"}])["result"]["stopReason"] == "end_turn"
            start, data, end = server.routes[-1][0].splitlines()
            assert (start, json.loads(data), end) == ("before", link, "after")
            check_cost(0.000128)
            local_command(27, "/reload status", "Models source")
            check_cost(0.000128)

            updated = json.loads(models.read_text())
            updated["providers"]["acpctl"]["models"][0]["cost"]["input"] = 2
            updated["providers"]["acpctl"]["models"].append({"id": "second"})
            models.write_text(json.dumps(updated))
            local_command(10, "/reload status", "Models source: --models-file")
            local_command(11, "/reload models", "Reloaded model and credentials: acpctl/ctl-model")
            after = {option["id"]: option for option in process.updated_config}
            assert after["thought_level"]["currentValue"] == "high", after
            assert "acpctl/second" in {v["value"] for v in after["model"]["options"]}, after
            check_cost(0.000128)
            prompt(28, "new price")
            check_cost(0.000234)
            local_command(29, "/model acpctl/second", "acpctl/second")
            check_config("model", "acpctl/second")
            local_command(30, "/model acpctl/ctl-model", "acpctl/ctl-model")
            check_config("model", "acpctl/ctl-model")
            models.write_text("{")
            local_command(12, "/reload", "Reload failed (active configuration unchanged)")
            local_command(13, "/reload plugins", "Usage: /reload")
            models.write_text(json.dumps(updated))

            # A slash command is executed before it reaches the model.
            before = len(server.requests)
            reply = call(process, 6, "session/prompt", {
                "sessionId": session_id,
                "prompt": [{"type": "text", "text": "/skill:acp-demo explain"}],
            })
            assert reply["result"]["stopReason"] == "end_turn", reply
            user_messages = []
            for request in server.requests[before:]:
                for message in request["messages"]:
                    if message.get("role") == "user":
                        content = message["content"]
                        user_messages.append(content if isinstance(content, str) else content[0]["text"])
            assert user_messages, "no provider request"
            assert any("Demo body." in text for text in user_messages), user_messages
            assert all(not text.startswith("/skill:acp-demo") for text in user_messages), user_messages

            # Hold a child across reload. Its tool follow-up must still own the old
            # endpoint and credentials, while the next main turn uses the new ones.
            (root / "fixture.txt").write_text("ok")

            prompt(14, "launch")
            assert server.child_started.wait(timeout=5), server.routes
            updated["providers"]["acpctl"].update(
                baseUrl=f"http://127.0.0.1:{server.server_port}/v2", apiKey="rotated")
            models.write_text(json.dumps(updated))
            local_command(15, "/reload", "Reloaded model")
            server.release_child.set()
            assert server.child_followup.wait(timeout=5), server.routes
            prompt(16, "next")
            assert ("hold", "tool", "/v1/chat/completions", "Bearer fixture") in server.routes, server.routes
            assert ("next", "user", "/v2/chat/completions", "Bearer rotated") in server.routes, server.routes
            # Resumed sessions cannot reconstruct historic prices. Never present
            # the partial total as the complete cost, even after a priced turn.
            saved = session_id
            session_id = call(process, 31, "session/new", {"cwd": str(root), "mcpServers": []})["result"]["sessionId"]
            prompt(32, "fresh session")
            check_cost(0.000106)
            local_command(33, "/model acpctl/second", "acpctl/second")
            prompt(34, "no known price")
            update, = [u for u in process.updates if u["sessionUpdate"] == "usage_update"]
            assert "cost" not in update, update
            assert "result" in call(process, 35, "session/load", {
                "cwd": str(root), "sessionId": saved, "mcpServers": [],
            })
            session_id = saved
            prompt(36, "resumed")
            update, = [u for u in process.updates if u["sessionUpdate"] == "usage_update"]
            assert "cost" not in update, update
            print("Zpi ACP controls passed: negotiation, resources, config, session costs and reload")
        finally:
            server.release_child.set()
            process.stdin.close()
            process.wait(timeout=10)
            server.shutdown()


if __name__ == "__main__":
    main()
