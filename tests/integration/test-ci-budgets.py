#!/usr/bin/env python3
"""End-to-end tests for --max-cost, --timeout, --max-turns JSON termination, and zpi-action."""
from __future__ import annotations

import http.server
import json
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
BINARY = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "zig-out/bin/zpi"
ACTION_SCRIPT = ROOT / "scripts/zpi-action.sh"


class BudgetMockServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def sse_response(handler: http.server.BaseHTTPRequestHandler, events: list[dict]) -> None:
    handler.send_response(200)
    handler.send_header("Content-Type", "text/event-stream")
    handler.send_header("Cache-Control", "no-cache")
    handler.end_headers()
    for ev in events:
        handler.wfile.write(f"data: {json.dumps(ev)}\n\n".encode("utf-8"))
        handler.wfile.flush()
    handler.wfile.write(b"data: [DONE]\n\n")
    handler.wfile.flush()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length).decode("utf-8"))
        messages = body.get("messages", [])
        user_texts = [
            m.get("content", "")
            for m in messages
            if m.get("role") == "user" and isinstance(m.get("content"), str)
        ]
        all_user = "\n".join(user_texts)
        tool_results = [m for m in messages if m.get("role") == "tool"]

        # Scenario 1: slow stall for --timeout provider stream test
        if "STALL_FOREVER" in all_user:
            time.sleep(10.0)
            try:
                sse_response(self, [{
                    "choices": [{"index": 0, "delta": {"content": "late"}, "finish_reason": "stop"}],
                    "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15},
                }])
            except (BrokenPipeError, ConnectionResetError):
                pass
            return

        # Scenario 1b: active bash sleep tool call preempted by --timeout
        if "SLEEP_BASH_TOOL" in all_user:
            if not tool_results:
                sse_response(self, [{
                    "choices": [{
                        "index": 0,
                        "delta": {
                            "tool_calls": [{
                                "index": 0,
                                "id": "call_sleep_1",
                                "type": "function",
                                "function": {
                                    "name": "bash",
                                    "arguments": json.dumps({"command": "sleep 10"}),
                                },
                            }],
                        },
                        "finish_reason": "tool_calls",
                    }],
                    "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15},
                }])
                return
            sse_response(self, [{
                "choices": [{"index": 0, "delta": {"content": "done"}, "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15},
            }])
            return

        # Scenario 2: expensive turn 1 requesting a write tool call (must stop BEFORE write!)
        if "EXPENSIVE_TOOL_TURN" in all_user:
            sse_response(self, [{
                "choices": [{
                    "index": 0,
                    "delta": {
                        "tool_calls": [{
                            "index": 0,
                            "id": "call_budget_1",
                            "type": "function",
                            "function": {
                                "name": "write",
                                "arguments": json.dumps({"path": "should-not-exist.txt", "content": "boom"}),
                            },
                        }],
                    },
                    "finish_reason": "tool_calls",
                }],
                # $10/M input, $20/M output -> 10_000 in ($0.10) + 5_000 out ($0.10) = $0.20
                "usage": {"prompt_tokens": 10_000, "completion_tokens": 5_000, "total_tokens": 15_000},
            }])
            return

        # Scenario 2b: single-turn .stop response exceeding --max-cost must fail with code 3
        if "EXPENSIVE_STOP_TURN" in all_user:
            sse_response(self, [{
                "choices": [{"index": 0, "delta": {"content": "expensive final answer"}, "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 10_000, "completion_tokens": 5_000, "total_tokens": 15_000},
            }])
            return

        # Scenario 3: parent cheap turn delegates to subagent whose .stop turn burns $0.20
        if "SUBAGENT_COST_TEST" in all_user and not any("CHILD_SPEND_STOP" in t for t in user_texts):
            if not tool_results:
                sse_response(self, [{
                    "choices": [{
                        "index": 0,
                        "delta": {
                            "tool_calls": [{
                                "index": 0,
                                "id": "call_sa_1",
                                "type": "function",
                                "function": {
                                    "name": "subagent",
                                    "arguments": json.dumps({"name": "spender", "task": "CHILD_SPEND_STOP"}),
                                },
                            }],
                        },
                        "finish_reason": "tool_calls",
                    }],
                    # Cheap parent turn: 100 in + 50 out = $0.002
                    "usage": {"prompt_tokens": 100, "completion_tokens": 50, "total_tokens": 150},
                }])
                return
            sse_response(self, [{
                "choices": [{"index": 0, "delta": {"content": "parent resumed"}, "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 100, "completion_tokens": 50, "total_tokens": 150},
            }])
            return

        if "CHILD_SPEND_STOP" in all_user:
            # Child finishes on a single .stop turn burning $0.20 -> must still trigger CostBudgetExceeded!
            sse_response(self, [{
                "choices": [{"index": 0, "delta": {"content": "child spent too much"}, "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 10_000, "completion_tokens": 5_000, "total_tokens": 15_000},
            }])
            return

        # Scenario 4: max-turns exceeded (always asks for ls)
        if "LOOP_TURNS" in all_user:
            sse_response(self, [{
                "choices": [{
                    "index": 0,
                    "delta": {
                        "tool_calls": [{
                            "index": 0,
                            "id": f"call_ls_{len(tool_results)}",
                            "type": "function",
                            "function": {"name": "ls", "arguments": "{}"},
                        }],
                    },
                    "finish_reason": "tool_calls",
                }],
                "usage": {"prompt_tokens": 100, "completion_tokens": 50, "total_tokens": 150},
            }])
            return

        # Scenario 5: multi-turn tool call + final answer for zpi-action JSON output extraction
        if "MULTITURN_FINAL_ONLY" in all_user:
            if not tool_results:
                sse_response(self, [{
                    "choices": [{
                        "index": 0,
                        "delta": {
                            "content": "Let me inspect the directory first.",
                            "tool_calls": [{
                                "index": 0,
                                "id": "call_mt_1",
                                "type": "function",
                                "function": {"name": "ls", "arguments": "{}"},
                            }],
                        },
                        "finish_reason": "tool_calls",
                    }],
                    "usage": {"prompt_tokens": 100, "completion_tokens": 50, "total_tokens": 150},
                }])
                return
            sse_response(self, [{
                "choices": [{"index": 0, "delta": {"content": "FINAL_ANSWER_ONLY"}, "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 100, "completion_tokens": 50, "total_tokens": 150},
            }])
            return

        # Default: cheap normal response ($0.002)
        sse_response(self, [{
            "choices": [{"index": 0, "delta": {"content": "budget ok"}, "finish_reason": "stop"}],
            "usage": {"prompt_tokens": 100, "completion_tokens": 50, "total_tokens": 150},
        }])


def parse_jsonl(stdout: str) -> list[dict]:
    return [json.loads(line) for line in stdout.splitlines() if line.strip()]


def main() -> int:
    assert BINARY.is_file(), f"Missing binary: {BINARY}"
    server = BudgetMockServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            work = root / "work"
            work.mkdir()
            agent_dir = root / "agent"
            agent_dir.mkdir()
            (agent_dir / "models.json").write_text(json.dumps({
                "providers": {
                    "budget-fixture": {
                        "api": "openai-completions",
                        "baseUrl": f"http://127.0.0.1:{port}/v1",
                        "apiKey": "fixture-key",
                        "models": [{
                            "id": "priced-model",
                            "contextWindow": 32000,
                            "cost": {"input": 10.0, "output": 20.0},
                        }],
                    },
                },
            }), encoding="utf-8")

            base_env = dict(os.environ, PI_CODING_AGENT_DIR=str(agent_dir))
            base_args = [
                str(BINARY), "--no-proxy", "--no-session", "--cwd", str(work),
                "--provider", "budget-fixture", "--model", "priced-model",
            ]

            # 1. --max-cost stops BEFORE executing the write tool and exits with code 3 + structured JSON reason.
            p_cost = subprocess.run(
                base_args + ["--mode", "json", "--max-cost", "0.05", "EXPENSIVE_TOOL_TURN"],
                env=base_env, capture_output=True, text=True, timeout=15,
            )
            assert p_cost.returncode == 3, (p_cost.returncode, p_cost.stdout, p_cost.stderr)
            assert not (work / "should-not-exist.txt").exists(), "Tool should NOT have executed after cost budget breach"
            cost_events = parse_jsonl(p_cost.stdout)
            err_ev = next(e for e in cost_events if e.get("type") == "error")
            assert err_ev["error_code"] == "CostBudgetExceeded", err_ev
            assert err_ev["reason"] == "cost_budget_exceeded", err_ev
            assert abs(err_ev["estimated_cost_usd"] - 0.20) < 1e-6, err_ev
            assert abs(err_ev["max_cost_usd"] - 0.05) < 1e-6, err_ev

            # 1b. Single-turn .stop exceeding --max-cost also exits 3 and does NOT emit agent_settled.
            p_stop_cost = subprocess.run(
                base_args + ["--mode", "json", "--max-cost", "0.05", "EXPENSIVE_STOP_TURN"],
                env=base_env, capture_output=True, text=True, timeout=15,
            )
            assert p_stop_cost.returncode == 3, (p_stop_cost.returncode, p_stop_cost.stdout, p_stop_cost.stderr)
            stop_events = parse_jsonl(p_stop_cost.stdout)
            assert not any(e.get("type") == "agent_settled" for e in stop_events), stop_events
            assert any(e.get("type") == "error" and e.get("reason") == "cost_budget_exceeded" for e in stop_events), stop_events

            # 2. --max-cost aggregates subagent spend even on a single .stop child turn and stops with code 3.
            p_sub = subprocess.run(
                base_args + ["--mode", "json", "--tools", "ls,subagent", "--max-cost", "0.05", "SUBAGENT_COST_TEST"],
                env=base_env, capture_output=True, text=True, timeout=15,
            )
            assert p_sub.returncode == 3, (p_sub.returncode, p_sub.stdout, p_sub.stderr)
            sub_events = parse_jsonl(p_sub.stdout)
            sub_err = next(e for e in sub_events if e.get("type") == "error")
            assert sub_err["error_code"] == "CostBudgetExceeded", sub_err
            assert sub_err["reason"] == "cost_budget_exceeded", sub_err
            assert sub_err["estimated_cost_usd"] >= 0.20, sub_err

            # 3. --timeout preemptively aborts stalled provider stream and exits 124.
            t0 = time.monotonic()
            p_to = subprocess.run(
                base_args + ["--mode", "json", "--timeout", "1", "STALL_FOREVER"],
                env=base_env, capture_output=True, text=True, timeout=15,
            )
            elapsed = time.monotonic() - t0
            assert p_to.returncode == 124, (p_to.returncode, p_to.stdout, p_to.stderr)
            assert elapsed < 5.0, f"--timeout 1 took too long: {elapsed:.2f}s"
            to_events = parse_jsonl(p_to.stdout)
            to_err = next(e for e in to_events if e.get("type") == "error")
            assert to_err["error_code"] == "ExecutionTimeout", to_err
            assert to_err["reason"] == "timeout", to_err
            assert to_err["timeout_seconds"] == 1, to_err

            # 3b. --timeout preemptively cancels an active bash tool call and exits 124.
            if sys.platform != "win32":
                t1 = time.monotonic()
                p_bash_to = subprocess.run(
                    base_args + ["--mode", "json", "--sandbox", "off", "--timeout", "1", "SLEEP_BASH_TOOL"],
                    env=base_env, capture_output=True, text=True, timeout=15,
                )
                bash_elapsed = time.monotonic() - t1
                assert p_bash_to.returncode == 124, (p_bash_to.returncode, p_bash_to.stdout, p_bash_to.stderr)
                assert bash_elapsed < 5.0, f"bash --timeout 1 took too long: {bash_elapsed:.2f}s"

            # 3c. --timeout rejected in long-lived RPC/ACP modes with exit code 2.
            for mode in ("rpc", "acp"):
                p_bad = subprocess.run(
                    [str(BINARY), "--mode", mode, "--timeout", "10"],
                    env=base_env, capture_output=True, text=True, timeout=10,
                )
                assert p_bad.returncode == 2, (mode, p_bad.returncode, p_bad.stderr)
                assert "TimeoutRequiresSingleShotMode" in p_bad.stderr, p_bad.stderr

            # 4. --max-turns 1 emits structured turn_limit_exceeded reason.
            p_turns = subprocess.run(
                base_args + ["--mode", "json", "--max-turns", "1", "LOOP_TURNS"],
                env=base_env, capture_output=True, text=True, timeout=15,
            )
            assert p_turns.returncode == 1, (p_turns.returncode, p_turns.stdout, p_turns.stderr)
            turn_events = parse_jsonl(p_turns.stdout)
            turn_err = next(e for e in turn_events if e.get("type") == "error")
            assert turn_err["error_code"] == "TurnLimitExceeded", turn_err
            assert turn_err["reason"] == "turn_limit_exceeded", turn_err
            assert turn_err["max_turns"] == 1, turn_err

            # 5. Normal JSON completion reports estimated_cost_usd on agent_settled.
            p_ok = subprocess.run(
                base_args + ["--mode", "json", "--max-cost", "1.00", "--timeout", "10", "NORMAL_OK"],
                env=base_env, capture_output=True, text=True, timeout=15,
            )
            assert p_ok.returncode == 0, (p_ok.returncode, p_ok.stdout, p_ok.stderr)
            ok_events = parse_jsonl(p_ok.stdout)
            settled = ok_events[-1]
            assert settled["type"] == "agent_settled", settled
            assert abs(settled["estimated_cost_usd"] - 0.002) < 1e-6, settled

            # 6. End-to-end zpi-action.sh multi-turn JSON run returns ONLY final answer (not intermediate narration).
            if sys.platform != "win32":
                gh_out = root / "gh_output.txt"
                gh_out.write_text("", encoding="utf-8")
                act_env = dict(
                    base_env,
                    RUNNER_TEMP=str(root),
                    GITHUB_OUTPUT=str(gh_out),
                    ZPI_ACTION_BINARY_PATH=str(BINARY),
                    ZPI_ACTION_PROVIDER="budget-fixture",
                    ZPI_ACTION_MODEL="priced-model",
                    ZPI_ACTION_MODE="json",
                    ZPI_ACTION_SANDBOX="off",
                    ZPI_ACTION_MAX_TURNS="4",
                    ZPI_ACTION_MAX_COST="1.00",
                    ZPI_ACTION_TIMEOUT="15",
                    ZPI_ACTION_CWD=str(work),
                    ZPI_ACTION_PROMPT="MULTITURN_FINAL_ONLY",
                    NO_PROXY="127.0.0.1,localhost",
                )
                p_act = subprocess.run(["bash", str(ACTION_SCRIPT)], env=act_env, capture_output=True, text=True, timeout=15)
                assert p_act.returncode == 0, (p_act.returncode, p_act.stdout, p_act.stderr)
                gh_text = gh_out.read_text(encoding="utf-8")
                assert "termination-reason<<" in gh_text and "\ncompleted\n" in gh_text, gh_text
                assert "estimated-cost-usd<<" in gh_text and "\n0.004000\n" in gh_text, gh_text
                assert "\nFINAL_ANSWER_ONLY\n" in gh_text, gh_text
                assert "Let me inspect" not in gh_text, gh_text

    finally:
        server.shutdown()
        server.server_close()

    print("CI budget & zpi-action integration passed: --max-cost (.stop + tools + subagent .stop), --timeout (stream + bash + mode check), --max-turns JSON reason, multi-turn zpi-action")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
