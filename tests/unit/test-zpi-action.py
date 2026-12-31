#!/usr/bin/env python3
"""Offline unit tests for action.yml and scripts/zpi-action.sh."""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
ACTION_YML = ROOT / "action.yml"
ACTION_SCRIPT = ROOT / "scripts" / "zpi-action.sh"


def host_target() -> str:
    uname_s = subprocess.check_output(["uname", "-s"], text=True).strip()
    uname_m = subprocess.check_output(["uname", "-m"], text=True).strip()
    if uname_s == "Darwin":
        return "macos-arm64" if uname_m in ("arm64", "aarch64") else "macos-x64"
    return "linux-arm64-musl-headless" if uname_m in ("aarch64", "arm64") else "linux-x64-musl-headless"


def parse_github_output(path: Path) -> dict[str, str]:
    lines = path.read_text(encoding="utf-8").splitlines()
    out: dict[str, str] = {}
    i = 0
    while i < len(lines):
        line = lines[i]
        m = re.match(r"^([^<]+)<<(.+)$", line)
        assert m, f"Unexpected GITHUB_OUTPUT line: {line!r}"
        key, delim = m.group(1), m.group(2)
        i += 1
        buf: list[str] = []
        while i < len(lines) and lines[i] != delim:
            buf.append(lines[i])
            i += 1
        assert i < len(lines) and lines[i] == delim, f"Unterminated delimiter {delim}"
        out[key] = "\n".join(buf)
        i += 1
    return out


class ZpiActionTests(unittest.TestCase):
    def test_action_yml_has_no_direct_input_interpolation_in_run(self):
        text = ACTION_YML.read_text(encoding="utf-8")
        self.assertIn("using: 'composite'", text)
        for required in ("exit-code:", "termination-reason:", "output:", "output-file:", "events-file:", "estimated-cost-usd:"):
            self.assertIn(required, text)
        run_section = text.split("run:", 1)[1]
        self.assertNotIn("${{ inputs.", run_section, "inputs must be passed via env:, never interpolated into run:")

    def test_recipes_exist_and_use_safe_patterns(self):
        for name in ("pr-review.yml", "ci-diagnosis.yml", "issue-triage.yml"):
            path = ROOT / "examples" / "github-actions" / name
            self.assertTrue(path.is_file(), f"Missing recipe {name}")
            content = path.read_text(encoding="utf-8")
            self.assertIn("uses: syuchua/zpi@", content)
            self.assertIn("version: v0.6.6", content)
            self.assertIn("max-cost:", content)
            self.assertIn("timeout:", content)
            self.assertIn("permission-mode: deny", content)
            self.assertIn("prompt-file:", content)

    def test_action_runner_strips_secrets_extracts_final_turn_and_handles_large_prompt_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            temp = Path(tmp)
            stub = temp / "zpi-stub"
            stub.write_text(
                "#!/usr/bin/env python3\n"
                "import json, os, sys\n"
                "args = sys.argv[1:]\n"
                "assert '--api-key' not in args, 'secret must not be passed on argv'\n"
                "assert 'ZPI_ACTION_GITHUB_TOKEN' not in os.environ, 'github token leaked to zpi'\n"
                "assert 'ZPI_ACTION_API_KEY' not in os.environ, 'raw api-key leaked to zpi'\n"
                "assert os.environ.get('OPENAI_API_KEY') == 'sk-fixture-secret'\n"
                "stdin_prompt = sys.stdin.read()\n"
                "assert len(stdin_prompt) > 0, 'prompt must arrive on stdin'\n"
                "scenario = os.environ['STUB_SCENARIO']\n"
                "if scenario == 'ok_multiturn':\n"
                "    print(json.dumps({'type': 'session', 'format': 'zpi-events', 'version': 1}))\n"
                "    print(json.dumps({'type': 'provider_event', 'event': 'start'}))\n"
                "    print(json.dumps({'type': 'provider_event', 'event': {'text_delta': 'Let me inspect...'}}))\n"
                "    print(json.dumps({'type': 'provider_event', 'event': 'start'}))\n"
                "    print(json.dumps({'type': 'provider_event', 'event': {'text_delta': 'hello\\nEOF\\nworld'}}))\n"
                "    print(json.dumps({'type': 'message_end', 'message': {'role': 'assistant', 'content': [{'text': 'hello\\nEOF\\nworld'}]}}))\n"
                "    print(json.dumps({'type': 'agent_settled', 'estimated_cost_usd': 0.0125}))\n"
                "    sys.exit(0)\n"
                "elif scenario == 'large_prompt_print':\n"
                "    assert len(stdin_prompt) > 140_000, len(stdin_prompt)\n"
                "    print('large-ok')\n"
                "    sys.exit(0)\n"
                "elif scenario == 'turn_limit_print':\n"
                "    print('zpi: TurnLimitExceeded', file=sys.stderr)\n"
                "    sys.exit(1)\n"
                "elif scenario == 'cost':\n"
                "    print(json.dumps({'type': 'error', 'error_code': 'CostBudgetExceeded', 'reason': 'cost_budget_exceeded', 'estimated_cost_usd': 0.26, 'max_cost_usd': 0.25}))\n"
                "    print('zpi: CostBudgetExceeded', file=sys.stderr)\n"
                "    sys.exit(3)\n"
                "elif scenario == 'timeout':\n"
                "    print(json.dumps({'type': 'error', 'error_code': 'ExecutionTimeout', 'reason': 'timeout', 'timeout_seconds': 5}))\n"
                "    print('zpi: ExecutionTimeout', file=sys.stderr)\n"
                "    sys.exit(124)\n",
                encoding="utf-8",
            )
            stub.chmod(0o755)

            def run_action(extra_env: dict[str, str]):
                gh_out = temp / f"gh-out-{extra_env['STUB_SCENARIO']}-{extra_env.get('ZPI_ACTION_FAIL_ON_BUDGET', 'true')}"
                gh_out.write_text("", encoding="utf-8")
                env = dict(
                    os.environ,
                    RUNNER_TEMP=str(temp),
                    GITHUB_OUTPUT=str(gh_out),
                    ZPI_ACTION_BINARY_PATH=str(stub),
                    ZPI_ACTION_PROVIDER="openai",
                    ZPI_ACTION_MODEL="gpt-5-mini",
                    ZPI_ACTION_API_KEY="sk-fixture-secret",
                    ZPI_ACTION_GITHUB_TOKEN="ghs_fixture_should_not_leak",
                    ZPI_ACTION_MODE="json",
                    ZPI_ACTION_PROMPT="hello",
                    ZPI_ACTION_MAX_TURNS="5",
                    ZPI_ACTION_MAX_COST="0.25",
                    ZPI_ACTION_TIMEOUT="60",
                )
                env.update(extra_env)
                proc = subprocess.run(["bash", str(ACTION_SCRIPT)], env=env, capture_output=True, text=True)
                return proc, parse_github_output(gh_out)

            # 1. Multi-turn JSON extracts ONLY the final assistant message, strips secrets, handles EOF safely.
            proc, outputs = run_action({"STUB_SCENARIO": "ok_multiturn"})
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(outputs["exit-code"], "0")
            self.assertEqual(outputs["termination-reason"], "completed")
            self.assertEqual(outputs["output"], "hello\nEOF\nworld")
            self.assertEqual(outputs["estimated-cost-usd"], "0.012500")
            self.assertTrue(Path(outputs["output-file"]).is_file())
            self.assertTrue(Path(outputs["events-file"]).is_file())

            # 2. >140 KiB prompt-file delivered via stdin (no Linux 128 KiB E2BIG).
            large_prompt = temp / "large.txt"
            large_prompt.write_text("x" * 150_000 + "\n", encoding="utf-8")
            proc, outputs = run_action({
                "STUB_SCENARIO": "large_prompt_print",
                "ZPI_ACTION_MODE": "print",
                "ZPI_ACTION_PROMPT": "",
                "ZPI_ACTION_PROMPT_FILE": str(large_prompt),
            })
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(outputs["output"], "large-ok")

            # 3. Print mode TurnLimitExceeded detected via exact stderr line.
            proc, outputs = run_action({
                "STUB_SCENARIO": "turn_limit_print",
                "ZPI_ACTION_MODE": "print",
                "ZPI_ACTION_FAIL_ON_BUDGET": "false",
            })
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(outputs["exit-code"], "1")
            self.assertEqual(outputs["termination-reason"], "turn_limit_exceeded")

            # 4. Cost budget exceeded with fail-on-budget-exceeded=false succeeds step with reason output.
            proc, outputs = run_action({"STUB_SCENARIO": "cost", "ZPI_ACTION_FAIL_ON_BUDGET": "false"})
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(outputs["exit-code"], "3")
            self.assertEqual(outputs["termination-reason"], "cost_budget_exceeded")
            self.assertEqual(outputs["estimated-cost-usd"], "0.260000")

            # 5. Timeout with fail-on-budget-exceeded=true fails with exact exit code 124.
            proc, outputs = run_action({"STUB_SCENARIO": "timeout", "ZPI_ACTION_FAIL_ON_BUDGET": "true"})
            self.assertEqual(proc.returncode, 124, proc.stderr)
            self.assertEqual(outputs["exit-code"], "124")
            self.assertEqual(outputs["termination-reason"], "timeout")

    def test_action_downloads_verifies_sha256_caches_and_rejects_corruption(self):
        with tempfile.TemporaryDirectory() as tmp:
            temp = Path(tmp)
            target = host_target()
            target_archive = temp / f"zpi-0.6.6-{target}.tar.gz"
            inner = temp / "zpi"
            inner.write_text("#!/bin/sh\ncat >/dev/null\necho downloaded-ok\n", encoding="utf-8")
            inner.chmod(0o755)
            with tarfile.open(target_archive, "w:gz") as tf:
                tf.add(inner, arcname="zpi")

            good_digest = hashlib.sha256(target_archive.read_bytes()).hexdigest().upper()
            target_sha = temp / f"{target_archive.name}.sha256"
            # Intentionally uppercase + CRLF to verify checksum normalization.
            target_sha.write_bytes(f"{good_digest}  {target_archive.name}\r\n".encode("ascii"))

            meta = temp / "meta.json"
            meta.write_text(json.dumps({
                "tag_name": "v0.6.6",
                "name": "Zpi v0.6.6",
                "assets": [
                    {"name": target_archive.name, "browser_download_url": f"https://fixture/{target_archive.name}"},
                    {"name": target_sha.name, "browser_download_url": f"https://fixture/{target_sha.name}"},
                ],
            }), encoding="utf-8")

            curl_calls = temp / "curl-calls.log"
            fake_bin = temp / "bin"
            fake_bin.mkdir()
            fake_curl = fake_bin / "curl"
            fake_curl.write_text(
                "#!/usr/bin/env python3\n"
                "import shutil, sys\n"
                "out = sys.argv[sys.argv.index('-o') + 1]\n"
                "url = sys.argv[-1]\n"
                f"open({str(curl_calls)!r}, 'a').write(url + '\\n')\n"
                f"mapping = {{'releases/latest': {str(meta)!r}, {target_archive.name!r}: {str(target_archive)!r}, {target_sha.name!r}: {str(target_sha)!r}}}\n"
                "for k, v in mapping.items():\n"
                "    if url.endswith(k):\n"
                "        shutil.copyfile(v, out)\n"
                "        sys.exit(0)\n"
                "sys.exit(22)\n",
                encoding="utf-8",
            )
            fake_curl.chmod(0o755)

            cache_root = temp / "cache"
            gh_out = temp / "gh-out.txt"
            gh_out.write_text("", encoding="utf-8")
            env = dict(
                os.environ,
                PATH=f"{fake_bin}:{os.environ['PATH']}",
                RUNNER_TEMP=str(temp),
                RUNNER_TOOL_CACHE=str(cache_root),
                GITHUB_OUTPUT=str(gh_out),
                ZPI_ACTION_VERSION="latest",
                ZPI_ACTION_PROMPT="hi",
            )

            # 1. Valid SHA-256 downloads, verifies, atomically caches, and runs.
            proc = subprocess.run(["bash", str(ACTION_SCRIPT)], env=env, capture_output=True, text=True)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(parse_github_output(gh_out)["output"], "downloaded-ok")
            self.assertTrue((cache_root / "zpi" / "0.6.6" / target / "zpi").is_file())
            self.assertEqual(len(curl_calls.read_text().splitlines()), 3)

            # 2. Second run hits tool cache (only metadata fetch, no archive download).
            gh_out.write_text("", encoding="utf-8")
            proc2 = subprocess.run(["bash", str(ACTION_SCRIPT)], env=env, capture_output=True, text=True)
            self.assertEqual(proc2.returncode, 0, proc2.stderr)
            self.assertEqual(len(curl_calls.read_text().splitlines()), 4)

            # 3. Corrupted SHA-256 fails closed without polluting cache.
            target_sha.write_text("0" * 64 + f"  {target_archive.name}\n", encoding="utf-8")
            bad_cache = temp / "bad-cache"
            bad_env = dict(env, RUNNER_TOOL_CACHE=str(bad_cache))
            proc_bad = subprocess.run(["bash", str(ACTION_SCRIPT)], env=bad_env, capture_output=True, text=True)
            self.assertEqual(proc_bad.returncode, 2)
            self.assertIn("SHA-256 mismatch", proc_bad.stderr)
            self.assertFalse((bad_cache / "zpi").exists())


if __name__ == "__main__":
    unittest.main()
