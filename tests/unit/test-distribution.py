#!/usr/bin/env python3
"""Offline development release routing and rolling publication tests."""
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tarfile
import tempfile
import textwrap
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import distribution


class DistributionTests(unittest.TestCase):
    def test_versions(self):
        sha = "0" * 40
        self.assertEqual(distribution.version("1.2.3", sha, "42", "", "20261229"),
                         "1.2.4-nightly.20261229.42.g000000000000")
        self.assertEqual(distribution.version("1.2.3", sha, "42", "9", "20261229"),
                         "1.2.4-pr.9.42.g000000000000")
        with self.assertRaises(ValueError):
            distribution.version("1.2.3", sha, "42", "9\nis_release=true", "20261229")

    def test_preflight(self):
        # Exercise the actual Bash routing with a local read-only gh stub.
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        script = textwrap.dedent(ci.split("        run: |\n", 1)[1].split("\n  build-release-assets:", 1)[0])
        sha = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True, cwd=ROOT).strip()
        with tempfile.TemporaryDirectory() as temp:
            gh = Path(temp) / "gh"
            gh.write_text('#!/bin/sh\nprintf "%s\\n" "$EXISTING_RELEASE"\n')
            gh.chmod(0o755)

            def plan(event, **changes):
                output = Path(temp) / "plan"
                output.write_text("")
                env = dict(PATH=f"{temp}:{os.environ['PATH']}", EVENT_NAME=event,
                           GITHUB_SHA=sha, GITHUB_RUN_NUMBER="42", GITHUB_OUTPUT=str(output),
                           GITHUB_REF_FULL="refs/heads/main", GITHUB_REF_SHORT="main",
                           DEFAULT_BRANCH="main", REPO_FULL="syuchua/zpi", DRY_RUN_RELEASE="false",
                           MACOS_OVERRIDE="auto", REFRESH_RELEASE="", FAST_VERIFY_OVERRIDE="auto",
                           PR_BASE_SHA="", PUSH_BEFORE_SHA="", PR_NUMBER="", NIGHTLY="false")
                env["EXISTING_RELEASE"] = json.dumps(dict(name="", body="", isDraft=True, isPrerelease=True))
                env.update(changes)
                subprocess.run(["bash", "-c", script], cwd=ROOT, check=True, env=env, capture_output=True)
                result = dict(line.split("=", 1) for line in output.read_text().splitlines())
                self.assertEqual(result["is_release"], "false")
                return result

            hosted = ["macos-26"]
            local = ["self-hosted", "macOS", "ARM64"]
            opt_in = {"ZPI_MACOS_ARM64_RUNNER": "self-hosted"}
            for event, changes, expected in [
                ("push", {}, hosted),
                ("schedule", {}, hosted),
                ("workflow_dispatch", dict(NIGHTLY="true"), hosted),
                ("push", opt_in, local),
                ("schedule", opt_in, local),
                ("workflow_dispatch", dict(NIGHTLY="true", **opt_in), local),
                ("workflow_dispatch", dict(MACOS_OVERRIDE="macos-15", **opt_in), ["macos-15"]),
                ("workflow_dispatch", dict(MACOS_OVERRIDE="self-hosted", REPO_FULL="fork/zpi"), local),
                ("push", dict(REPO_FULL="fork/zpi", DEFAULT_BRANCH="trunk", GITHUB_REF_FULL="refs/heads/trunk", **opt_in), local),
                ("push", dict(GITHUB_REF_FULL="refs/heads/feature", **opt_in), hosted),
                ("push", dict(ZPI_MACOS_ARM64_RUNNER="macos-15"), ["macos-15"]),
                ("push", dict(ZPI_MACOS_ARM64_RUNNER="unknown\nretry_image=true"), hosted),
                ("workflow_dispatch", dict(DRY_RUN_RELEASE="true", GITHUB_REF_FULL="refs/tags/v1.2.3",
                                           GITHUB_REF_SHORT="v1.2.3", **opt_in), local),
            ]:
                with self.subTest(event=event, changes=changes):
                    result = plan(event, **changes)
                    self.assertEqual(json.loads(result["macos_arm64_runs_on"]), expected)
                    self.assertEqual(result["retry_image"], "false")

            self.assertEqual(plan("push")["build_assets"], "false")
            self.assertEqual(plan("workflow_dispatch", DRY_RUN_RELEASE="true")["channel"], "stable")
            build = distribution.version("0.6.5", sha, "38", "", "20261228")
            release = dict(name=f"Zpi Nightly v{build}", body=f"Source: {sha}", isDraft=False, isPrerelease=True)
            retry = plan("schedule", EXISTING_RELEASE=json.dumps(release))
            self.assertEqual(retry["skip_ci"], "true")
            self.assertEqual(retry["retry_image"], "true")
            self.assertEqual(retry["release_version"], build)
            self.assertEqual(retry["build_assets"], "false")
            release["body"] += "\n" + distribution.image_marker(build)
            complete = plan("schedule", EXISTING_RELEASE=json.dumps(release))
            self.assertEqual(complete["skip_ci"], "true")
            self.assertEqual(complete["retry_image"], "false")
            self.assertEqual(complete["build_assets"], "false")
            for change in (dict(isDraft=True), dict(isPrerelease=False), dict(body="Source: old"),
                           dict(name="Zpi Nightly v1.2.3-nightly.foo")):
                rebuild = plan("schedule", EXISTING_RELEASE=json.dumps({**release, **change}))
                self.assertEqual(rebuild["build_assets"], "true")
                self.assertEqual(rebuild["retry_image"], "false")
            self.assertEqual(plan("schedule", REPO_FULL="fork/zpi")["build_assets"], "false")
            self.assertEqual(plan("schedule")["channel"], "nightly")
            self.assertEqual(plan("workflow_dispatch", NIGHTLY="true")["channel"], "nightly")
            with self.assertRaises(subprocess.CalledProcessError):
                plan("workflow_dispatch", NIGHTLY="true", DRY_RUN_RELEASE="true")
            with self.assertRaises(subprocess.CalledProcessError):
                plan("workflow_dispatch", NIGHTLY="true", GITHUB_REF_FULL="refs/heads/dev")
            pr = plan("pull_request", PR_NUMBER="9", GITHUB_REF_FULL="refs/pull/9/merge", **opt_in)
            self.assertEqual(pr["channel"], "preview")
            self.assertEqual(pr["build_assets"], "true")
            self.assertEqual(json.loads(pr["macos_arm64_runs_on"]), hosted)
            self.assertTrue(pr["release_version"].endswith(f"-pr.9.42.g{sha[:12]}"))

    @patch.object(distribution, "gh")
    def test_marker_is_scoped_to_one_public_build(self, gh):
        sha = "b" * 40
        current = distribution.version("0.6.5", sha, "42", "", "20261229")
        old = current.replace(".42.", ".41.")
        body = f"Source: {sha}\n" + distribution.image_marker(old)
        release = dict(name=f"Zpi Nightly v{current}", body=body, isDraft=False, isPrerelease=True)
        gh.return_value = json.dumps(release)
        self.assertEqual(distribution.nightly_plan(sha), current)
        with self.assertRaises(ValueError):
            distribution.mark_image(sha, old)
        self.assertFalse(any(c.args[:2] == ("release", "edit") for c in gh.call_args_list))
        distribution.mark_image(sha, current)
        self.assertEqual(gh.call_args.args[:4], ("release", "edit", "nightly", "--notes"))
        release["body"] = gh.call_args.args[-1]
        gh.return_value = json.dumps(release)
        self.assertEqual(distribution.nightly_plan(sha), "skip")

    def test_sdk_includes_verified_wasm(self):
        verify = runpy.run_path(str(ROOT / "scripts/check-release-artifacts.py"))["verify_sdk_wasm"]
        with tempfile.TemporaryDirectory() as temp:
            dist = Path(temp)
            wasm = dist / "zpi-core.wasm"
            wasm.write_bytes(b"fixture")
            sdk = dist / "zpi-test-sdk.tar.gz"
            distribution.archive_sdk(sdk, "HEAD", wasm)
            with tarfile.open(sdk) as archive:
                package = json.load(archive.extractfile("zpi-test-sdk/packages/zpi-core/package.json"))
                self.assertEqual(package["exports"]["./wasm"], "./zpi-core.wasm")
            standalone = wasm.rename(dist / "zpi-test-core.wasm")
            verify(dist, "test")
            standalone.write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "differs"):
                verify(dist, "test")

    @patch.object(distribution, "verify_bundle")
    @patch.object(distribution, "gh")
    def test_publish_only_after_complete_upload(self, gh, verify):
        sha = "a" * 40
        version = distribution.version("0.6.5", sha, "42", "", "20261229")
        with tempfile.TemporaryDirectory() as temp:
            dist = Path(temp)
            asset = dist / f"zpi-{version}-core.wasm"
            asset.write_bytes(b"fixture")
            previous = json.dumps(dict(isDraft=False, isPrerelease=True, name="Zpi Nightly v0.6.6-nightly.20261228.41.g123456789abc", assets=[]))
            uploaded = json.dumps(dict(assets=[dict(name=asset.name, size=7)]))
            for responses in (["b" * 40], [sha, previous.replace("20261228.41", "20261229.43")],
                              [sha, previous, "", '{"assets":[]}'],
                              [sha, previous, "", uploaded, "b" * 40]):
                gh.reset_mock()
                gh.side_effect = responses
                with self.assertRaises(ValueError):
                    distribution.publish(dist, sha, version)
                self.assertFalse(any(c.args[:2] == ("release", "edit") for c in gh.call_args_list))
            gh.reset_mock()
            gh.side_effect = [sha, previous, "", uploaded, sha, "", ""]
            distribution.publish(dist, sha, version)
            verify.assert_called_with(dist, sha, version, "nightly")
            edited = gh.call_args.args
            self.assertEqual(edited[:3], ("release", "edit", "nightly"))
            self.assertIn("--prerelease", edited)
            self.assertIn("--latest=false", edited)
            self.assertIn(f"Zpi Nightly v{version}", edited)
            notes = edited[edited.index("--notes") + 1]
            self.assertRegex(notes, r"(?m)^Published: \d{4}-\d{2}-\d{2} \d{2}:\d{2} UTC$")

            # The first publication stages a draft and makes it visible only after verification.
            gh.reset_mock()
            gh.side_effect = [sha, subprocess.CalledProcessError(1, "gh"), "", "", uploaded, sha, ""]
            distribution.publish(dist, sha, version)
            self.assertEqual(gh.call_args_list[2].args[:3], ("release", "create", "nightly"))
            self.assertIn("--draft", gh.call_args_list[2].args)
            self.assertIn("--draft=false", gh.call_args.args)
            self.assertNotIn("PATCH", [arg for call in gh.call_args_list for arg in call.args])

    @patch.object(distribution.time, "sleep")
    @patch.object(distribution, "verify_bundle")
    @patch.object(distribution, "gh")
    def test_stale_asset_cleanup_retries_and_does_not_abort_publish(self, gh, verify, sleep):
        sha = "a" * 40
        version = distribution.version("0.6.5", sha, "42", "", "20261229")
        keep = "0.6.6-nightly.20261228.41.g123456789abc"
        old1 = "zpi-0.6.6-nightly.20261227.40.g000000000001-macos-arm64.tar.gz"
        old2 = "zpi-0.6.6-nightly.20261227.40.g000000000001-linux-x64-gnu.tar.gz"
        old3 = "zpi-0.6.6-nightly.20261227.40.g000000000001-windows-x64.zip"
        kept = f"zpi-{keep}-core.wasm"
        with tempfile.TemporaryDirectory() as temp:
            dist = Path(temp)
            asset = dist / f"zpi-{version}-core.wasm"
            asset.write_bytes(b"fixture")
            previous = json.dumps(dict(
                isDraft=False,
                isPrerelease=True,
                name=f"Zpi Nightly v{keep}",
                assets=[{"name": n} for n in (kept, old1, old2, old3)],
            ))
            uploaded = json.dumps(dict(assets=[dict(name=asset.name, size=7)]))
            http_500 = subprocess.CalledProcessError(1, "gh", stderr="HTTP 500\n")
            not_found = subprocess.CalledProcessError(1, "gh", stderr="asset not found\n")
            gh.side_effect = [
                sha, previous, "", uploaded, sha, "", "",
                # old1: 500 after server-side delete -> 404/not found on retry
                http_500, not_found,
                # old2: persistent 500 -> warns and continues
                http_500, http_500, http_500,
                # old3: transient 500 then succeeds
                http_500, "",
            ]
            distribution.publish(dist, sha, version)
            verify.assert_called_with(dist, sha, version, "nightly")
            deleted = [c.args[3] for c in gh.call_args_list if c.args[:2] == ("release", "delete-asset")]
            self.assertEqual(deleted, [old1, old1, old2, old2, old2, old3, old3])
            self.assertEqual([c.args[0] for c in sleep.call_args_list], [2.0, 2.0, 4.0, 2.0])


if __name__ == "__main__":
    unittest.main()
