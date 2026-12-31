#!/usr/bin/env python3
"""Generate development versions and publish verified, versioned Nightly assets."""
from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time


NIGHTLY = re.compile(r"\d+\.\d+\.\d+-nightly\.(\d{8})\.([1-9]\d*)\.g[0-9a-f]{12}", re.ASCII)


def version(base: str, sha: str, run: str, pr: str, today: str) -> str:
    match = re.fullmatch(r"(\d+\.\d+)\.(\d+)(?:-[\w.-]+)?", base)
    if not match or not re.fullmatch(r"[0-9a-f]{40}", sha) or not re.fullmatch(r"[1-9]\d*", run):
        raise ValueError("Invalid distribution metadata")
    if not pr and not re.fullmatch("[0-9]{8}", today):
        raise ValueError("Invalid nightly date")
    if pr and not re.fullmatch(r"[1-9]\d*", pr):
        raise ValueError("Invalid pull request number")
    channel = f"pr.{pr}" if pr else f"nightly.{today}"
    result = f"{match[1]}.{int(match[2]) + 1}-{channel}.{run}.g{sha[:12]}"
    if len(result) > 64:
        raise ValueError("Development version exceeds the updater limit")
    return result


def archive_sdk(sdk: Path, sha: str, wasm: Path) -> None:
    # --add-file takes the prefix in effect at that point on the command line.
    root = sdk.name.removesuffix(".tar.gz") + "/"
    subprocess.run(["git", "archive", "--format=tar.gz", f"--output={sdk}",
                    f"--prefix={root}packages/zpi-core/", f"--add-file={wasm}",
                    f"--prefix={root}", sha, "packages", "include", "LICENSE"], check=True)


def assemble(dist: Path, sha: str, build: str, tag: str) -> None:
    """Verify the release matrix, then version every asset for concurrent readers."""
    match = re.fullmatch(r"\d+\.\d+\.\d+-(?:nightly\.\d{8}|pr\.([1-9]\d*))\.[1-9]\d*\.g[0-9a-f]{12}", build)
    if not match or len(build) > 64 or tag != (f"pr-{match[1]}" if match[1] else "nightly"):
        raise ValueError("Expected a development version")
    if not build.endswith(".g" + sha[:12]) or sha != subprocess.check_output(
            ["git", "rev-parse", "HEAD"], text=True).strip():
        raise ValueError("Archive source mismatch")
    check = [sys.executable, "scripts/check-release-artifacts.py"]
    subprocess.run([*check, "build-manifest", "--dir", str(dist), "--tag", tag, "--version", build,
                    "--source-sha", sha, "--run-id", os.environ.get("GITHUB_RUN_ID", "local"),
                    "--run-attempt", os.environ.get("GITHUB_RUN_ATTEMPT", "1")], check=True)
    subprocess.run([*check, "verify-manifest", "--dir", str(dist), "--expect-tag", tag,
                    "--expect-source-sha", sha], check=True)
    path = dist / "manifest.json"
    manifest = json.loads(path.read_text())
    prefix = f"zpi-{build}-"
    sdk = dist / (prefix + "sdk.tar.gz")
    archive_sdk(sdk, sha, dist / "zpi-core.wasm")
    wasm = dist / (prefix + "core.wasm")
    (dist / "zpi-core.wasm").rename(wasm)
    (dist / "zpi-core.wasm.sha256").unlink()
    entry = next(a for a in manifest["artifacts"] if a["target"] == "wasm")
    entry.update(filename=wasm.name, checksum_filename=wasm.name + ".sha256")
    (dist / entry["checksum_filename"]).write_text(f"{entry['sha256']}  {wasm.name}\n")

    digest = hashlib.sha256(sdk.read_bytes()).hexdigest()
    (dist / (sdk.name + ".sha256")).write_text(f"{digest}  {sdk.name}\n")
    manifest["artifacts"].append(dict(target="sdk", filename=sdk.name, checksum_filename=sdk.name + ".sha256",
                                      sha256=digest, archive_bytes=sdk.stat().st_size))
    (dist / (prefix + "manifest.json")).write_text(json.dumps(manifest, indent=2) + "\n")
    path.unlink()
    verify_bundle(dist, sha, build, tag)


def verify_bundle(dist: Path, sha: str, build: str, tag: str) -> None:
    subprocess.run([sys.executable, "scripts/check-release-artifacts.py", "verify-manifest",
                    "--dir", str(dist), "--development-version", build,
                    "--expect-tag", tag, "--expect-source-sha", sha], check=True)


def gh(*args: str) -> str:
    result = subprocess.run(["gh", *args], text=True, capture_output=True)
    if result.returncode != 0:
        if result.stderr:
            sys.stderr.write(result.stderr)
        raise subprocess.CalledProcessError(
            result.returncode, result.args, output=result.stdout, stderr=result.stderr
        )
    return result.stdout.strip()


def delete_stale_asset(name: str, attempts: int = 3, delay: float = 2.0) -> bool:
    for attempt in range(1, attempts + 1):
        try:
            gh("release", "delete-asset", "nightly", name, "--yes")
            return True
        except subprocess.CalledProcessError as exc:
            err = (exc.stderr or "").lower()
            if "not found" in err or "http 404" in err:
                return True
            if attempt < attempts:
                time.sleep(delay * attempt)
            else:
                print(f"[WARN] Failed to delete stale nightly asset {name}: {exc}", file=sys.stderr)
                return False
    return False


def published_nightly(sha: str) -> tuple[str, str]:
    """Only reuse a public prerelease whose full source and version agree."""
    try:
        release = json.loads(gh("release", "view", "nightly", "--json", "name,body,isDraft,isPrerelease"))
    except subprocess.CalledProcessError:
        return "", ""
    body = release.get("body") or ""
    title = release.get("name") or ""
    build = title.removeprefix("Zpi Nightly v")
    if (release["isDraft"] or not release["isPrerelease"] or title == build or
            not NIGHTLY.fullmatch(build) or len(build) > 64 or not build.endswith(".g" + sha[:12]) or
            f"Source: {sha}" not in body.splitlines()):
        return "", ""
    return build, body


def image_marker(build: str) -> str:
    return f"<!-- ghcr:nightly {build} -->"


def nightly_plan(sha: str) -> str:
    build, body = published_nightly(sha)
    if not build:
        return "build"
    return "skip" if image_marker(build) in body.splitlines() else build


def mark_image(sha: str, build: str) -> None:
    # Serialized with publish-nightly. A delayed run cannot mark a newer release.
    current, body = published_nightly(sha)
    if not current or current != build:
        raise ValueError("Nightly changed before image publication completed")
    marker = image_marker(build)
    if marker not in body.splitlines():
        gh("release", "edit", "nightly", "--notes", f"{body.rstrip()}\n\n{marker}")


def publish(dist: Path, sha: str, build: str) -> None:
    current = NIGHTLY.fullmatch(build)
    if not current or len(build) > 64:
        raise ValueError("Expected a nightly version")
    if not re.fullmatch("[0-9a-f]{40}", sha) or not build.endswith(".g" + sha[:12]):
        raise ValueError("Nightly source mismatch")
    verify_bundle(dist, sha, build, "nightly")
    title = f"Zpi Nightly v{build}"
    published = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
    notes = (
        f"Source: {sha}\n"
        f"Published: {published}\n\n"
        "Experimental build. Use ZPI_CHANNEL=nightly to install zpi-nightly."
    )
    # Never publish an outdated run, even after waiting for the release lock.
    def check_main():
        if gh("api", "repos/{owner}/{repo}/git/ref/heads/main", "--jq", ".object.sha") != sha:
            raise ValueError("main moved during verification")

    check_main()
    files = sorted(p for p in dist.iterdir() if p.is_file())
    if not files or any(not p.name.startswith(f"zpi-{build}-") for p in files):
        raise ValueError("Expected versioned nightly assets only")
    fields = "isDraft,isPrerelease,name,assets"
    try:
        previous = json.loads(gh("release", "view", "nightly", "--json", fields))
    except subprocess.CalledProcessError:
        # If the API was unavailable, creating an existing release also fails.
        gh("release", "create", "nightly", "--draft", "--prerelease", "--latest=false",
           "--target", sha, "--title", title, "--notes", notes)
        previous = {"isDraft": True, "isPrerelease": True, "assets": []}
    if not previous["isPrerelease"]:
        raise ValueError("Refusing to modify a non-prerelease")
    keep = (previous.get("name") or "").removeprefix("Zpi Nightly v")
    if not previous["isDraft"]:
        active = NIGHTLY.fullmatch(keep)
        if not active or tuple(map(int, current.groups())) < tuple(map(int, active.groups())):
            raise ValueError("Refusing to replace an unknown or newer nightly")
        if previous["name"] == title:
            return
    # Versioned filenames keep every link from the current release valid on failure.
    gh("release", "upload", "nightly", "--clobber", *(str(f) for f in files))
    assets = json.loads(gh("release", "view", "nightly", "--json", "assets"))["assets"]
    sizes = {a["name"]: a["size"] for a in assets}
    if any(sizes.get(f.name) != f.stat().st_size for f in files):
        raise ValueError("Incomplete nightly upload")
    check_main()
    if not previous["isDraft"]:
        gh("api", "--method", "PATCH", "repos/{owner}/{repo}/git/refs/tags/nightly", "-f", f"sha={sha}")
    gh("release", "edit", "nightly", "--target", sha, "--prerelease", "--latest=false",
       "--draft=false", "--title", title, "--notes", notes)
    # Keep one previous generation for in-flight downloads. Actions retains 14 days.
    # Cleanup is best-effort because the new nightly release is already live.
    for asset in previous["assets"]:
        name = asset["name"]
        if (re.match(r"^zpi-\d+\.\d+\.\d+-nightly\.\d+\.\d+\.g[0-9a-f]{12}-", name)
                and not name.startswith((f"zpi-{keep}-", f"zpi-{build}-"))):
            delete_stale_asset(name)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["version", "assemble", "publish", "nightly-plan", "mark-image"])
    parser.add_argument("--dir", type=Path)
    args = parser.parse_args()
    if args.action == "version":
        base = re.search(r'\.version\s*=\s*"([^"]+)"', Path("build.zig.zon").read_text())[1]
        date = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d")
        print(version(base, os.environ["GITHUB_SHA"], os.environ["GITHUB_RUN_NUMBER"],
                      os.environ.get("PR_NUMBER", ""), date))
    elif args.action == "nightly-plan":
        print(nightly_plan(os.environ["GITHUB_SHA"]))
    elif args.action == "mark-image":
        mark_image(os.environ["GITHUB_SHA"], os.environ["RELEASE_VERSION"])
    elif args.action == "assemble":
        assemble(args.dir, os.environ["GITHUB_SHA"], os.environ["RELEASE_VERSION"], os.environ["RELEASE_TAG"])
    else:
        publish(args.dir, os.environ["GITHUB_SHA"], os.environ["RELEASE_VERSION"])
