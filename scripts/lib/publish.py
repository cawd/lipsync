#!/usr/bin/env python3
"""Publish packaged builds to GitHub Releases in this repository with the gh CLI.

    publish.py check <channel> [version]   Verify access and that the tag is free.
    publish.py upload <folder>             Upload the output of scripts/release.
"""

import argparse
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lipsync_build import CHANNELS, SPARKLE_NS, Config, Failure, log, parse_version, sha256  # noqa: E402

KEEP_LAB_BUILDS = 3


def gh(*args, check=True):
    result = subprocess.run(["gh", *map(str, args)], text=True, capture_output=True, check=False)
    if check and result.returncode:
        raise Failure(f"gh {' '.join(map(str, args[:2]))} failed: {result.stderr.strip()}")
    return result


def releases(repo):
    text = gh("api", "--paginate", f"repos/{repo}/releases?per_page=100", "--jq",
              ".[] | {id, tag_name, draft, prerelease} | @json").stdout
    return [json.loads(line) for line in text.splitlines() if line]


def is_ota(tag):
    """iPhone over-the-air feeds share the repository. See docs/ota.md."""
    return tag.startswith("ota-")


def find(repo, tag):
    return next((r for r in releases(repo) if r["tag_name"] == tag), None)


def published_build(repo, tag):
    with tempfile.TemporaryDirectory() as temp:
        result = gh("release", "download", tag, "-R", repo, "-p", "appcast.xml", "-D", temp, check=False)
        path = Path(temp) / "appcast.xml"
        if result.returncode or not path.exists():
            if "no assets" in result.stderr or "not found" in result.stderr:
                return 0
            raise Failure(f"Could not read the published appcast: {result.stderr.strip()}")
        return newest_build(path.read_text())


def newest_build(xml):
    return max((int(e.text) for e in ET.fromstring(xml).iter(f"{{{SPARKLE_NS}}}version")), default=0)


def version_key(tag):
    return tuple(int(p) for p in tag.lstrip("v").split("."))


def check(repo, channel, tag):
    if is_ota(tag):
        raise Failure(f"{tag} is reserved for iPhone updates. Choose another LIPSYNC_LAB_TAG.")
    actions = os.environ.get("GITHUB_ACTIONS") == "true"
    if actions and os.environ.get("GITHUB_REPOSITORY", repo).lower() != repo.lower():
        raise Failure(f"Releases can only be published from {repo}")
    info = json.loads(gh("repo", "view", repo, "--json", "visibility,viewerPermission").stdout)
    if info["visibility"] != "PUBLIC":
        raise Failure(f"{repo} must be public so installed apps can download updates")
    # GITHUB_TOKEN reports no viewer permission. The workflow grants contents: write.
    if not actions and info["viewerPermission"] not in ("WRITE", "MAINTAIN", "ADMIN"):
        raise Failure(f"The token cannot write to {repo}")
    existing = [r for r in releases(repo) if not is_ota(r["tag_name"])]
    current = next((r for r in existing if r["tag_name"] == tag), None)
    if channel == "lab":
        if re.fullmatch(r"v\d+\.\d+\.\d+", tag):
            raise Failure(f"{tag} is reserved for releases. Choose another LIPSYNC_LAB_TAG.")
        return current, published_build(repo, tag) if current else 0
    if current and not current["draft"]:
        raise Failure(f"{tag} is already published in {repo}. Tag a new version.")
    stable = [r["tag_name"] for r in existing if not r["draft"] and not r["prerelease"]]
    for other in stable:
        try:
            parse_version(other)
        except Failure:
            continue
        if version_key(other) >= version_key(tag):
            raise Failure(f"{tag} is not newer than the published {other}")
    latest = gh("api", f"repos/{repo}/releases/latest", "--jq", ".tag_name", check=False)
    if latest.returncode and "404" not in latest.stderr:
        raise Failure(f"Could not read the latest release: {latest.stderr.strip()}")
    if latest.returncode:
        return current, 0
    newest = latest.stdout.strip()
    if is_ota(newest) or newest == Config(local=False).lab_tag:
        # Someone marked a lab or OTA feed latest. Compare with the newest Mac release instead.
        versions = []
        for other in stable:
            try:
                parse_version(other)
            except Failure:
                continue
            versions.append(other)
        if not versions:
            return current, 0
        newest = max(versions, key=version_key)
    return current, published_build(repo, newest)


def load(folder):
    folder = Path(folder)
    meta = json.loads((folder / "release.json").read_text())
    dist = folder / "dist"
    if not meta.get("notarized"):
        raise Failure("Refusing to publish a build that was not notarized")
    if "appcast.xml" not in meta["files"]:
        raise Failure("Refusing to publish without appcast.xml")
    for line in (dist / "SHA256SUMS").read_text().splitlines():
        digest, name = line.split("  ", 1)
        if sha256(dist / name) != digest:
            raise Failure(f"{name} does not match its checksum")
    if newest_build((dist / "appcast.xml").read_text()) != int(meta["build"]):
        raise Failure("appcast.xml does not match release.json")
    return meta, [dist / name for name in meta["files"]]


def stale_lab_assets(names, keep=KEEP_LAB_BUILDS):
    builds = []
    for name in names:
        stem = name[:-4] if name.endswith((".aar", ".zip")) else ""
        number = stem.rsplit("-", 1)[-1]
        if stem.startswith("LipSync-Lab-") and number.isdigit():
            builds.append((int(number), name))
    return [name for _, name in sorted(builds, reverse=True)[keep:]]


def upload(folder):
    meta, files = load(folder)
    repo, channel, tag = meta["repo"], meta["channel"], meta["tag"]
    current, previous = check(repo, channel, tag)
    if int(meta["build"]) <= previous:
        raise Failure(f"Build {meta['build']} is not newer than the published build {previous}")
    name = CHANNELS[channel]
    if channel == "release":
        if current:  # Leftover draft from an interrupted run.
            gh("api", "-X", "DELETE", f"repos/{repo}/releases/{current['id']}")
        log(f"Uploading {tag} to {repo}")
        # gh uploads assets to a draft and publishes only once all of them arrived.
        gh("release", "create", tag, "-R", repo, "--latest", "--title", f"{name} {meta['version']}",
           "--notes", meta["notes"] or f"{name} {meta['version']}", *files)
    else:
        notes = f"Development build {meta['version']} ({meta['build']})."
        if not current:
            gh("release", "create", tag, "-R", repo, "--prerelease", "--latest=false",
               "--title", name, "--notes", notes)
        log(f"Uploading build {meta['build']} to {repo}@{tag}")
        # The archive goes up before the feed that points at it.
        gh("release", "upload", tag, "-R", repo, "--clobber", *[f for f in files if f.name != "appcast.xml"])
        gh("release", "upload", tag, "-R", repo, "--clobber", *[f for f in files if f.name == "appcast.xml"])
        gh("release", "edit", tag, "-R", repo, "--prerelease", "--latest=false", "--notes", notes)
        assets = gh("release", "view", tag, "-R", repo, "--json", "assets", "--jq", ".assets[].name").stdout.split()
        for old in stale_lab_assets(assets):
            gh("release", "delete-asset", tag, old, "-R", repo, "--yes")
    log(f"Published https://github.com/{repo}/releases/tag/{tag}")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    c = sub.add_parser("check")
    c.add_argument("channel", choices=sorted(CHANNELS))
    c.add_argument("version", nargs="?", default="")
    u = sub.add_parser("upload")
    u.add_argument("folder")
    args = parser.parse_args(argv)
    try:
        if args.command == "check":
            config = Config(local=False)
            version = parse_version(args.version) if args.channel == "release" else ""
            check(config.repo, args.channel, config.tag(args.channel, version))
            log(f"{config.repo} is ready")
        else:
            upload(args.folder)
    except Failure as exc:
        print(("::error::" if os.environ.get("GITHUB_ACTIONS") else "error: ") + str(exc), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
