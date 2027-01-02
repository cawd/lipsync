#!/usr/bin/env python3
"""Publish everything merged to main since the last release as a new Mac version.

GitHub Actions picks the next version, writes the notes, signs, notarizes and
publishes. See docs/releasing.md.
"""

import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import changelog  # noqa: E402
import ci_release as ci  # noqa: E402
import publish  # noqa: E402
from lipsync_build import REPO, Config, Failure, log, parse_version, release_notes  # noqa: E402
from platforms import Platforms  # noqa: E402

RUNS = f"repos/{REPO}/actions/workflows/release.yml/runs?event=workflow_dispatch&branch=main&per_page=20"


def api(path, body=None):
    if body is None:
        return json.loads(publish.gh("api", path).stdout)
    result = subprocess.run(["gh", "api", "-X", "POST", path, "--input", "-"], input=json.dumps(body),
                            text=True, capture_output=True, check=False)
    if result.returncode:
        raise Failure(f"GitHub refused to start the release: {result.stderr.strip()}")
    return json.loads(result.stdout) if result.stdout.strip() else {}


def runs():
    return api(RUNS)["workflow_runs"]


def start(inputs):
    """Start the workflow on main and return the run id."""
    before = {r["id"] for r in runs()}
    started = api(f"repos/{REPO}/actions/workflows/release.yml/dispatches", {"ref": "main", "inputs": inputs})
    if started.get("workflow_run_id"):
        return started["workflow_run_id"]
    for _ in range(30):
        time.sleep(2)
        new = [r["id"] for r in runs() if r["id"] not in before]
        if new:
            return max(new)
    raise Failure(f"Could not find the run. See https://github.com/{REPO}/actions/workflows/release.yml")


def check_ready(config):
    if not shutil.which("gh"):
        raise Failure("Install the GitHub CLI first: brew install gh")
    if publish.gh("auth", "status", check=False).returncode:
        raise Failure("Sign in to GitHub first: gh auth login")
    me = api("user")["login"]
    if me.lower() not in {n.lower() for n in ci.releasers(config)}:
        raise Failure(f"{me} may not release. Releasers: {', '.join(ci.releasers(config))}")
    found = publish.gh("api", f"repos/{REPO}/actions/variables/LIPSYNC_CI_RELEASE", "--jq", ".value", check=False)
    if found.returncode or found.stdout.strip() not in ("on", "paused"):
        raise Failure("Releases from GitHub aren't set up yet, or the signed test build hasn't passed. "
                      "Run scripts/setup-ci.")
    for run in runs():
        if run["status"] != "completed":
            raise Failure(f"A release is already running: {run['html_url']}")


def preview(args, config, git):
    """(version, notes) that the workflow will most likely use."""
    git("fetch", "--quiet", "--tags", "origin", f"+refs/heads/main:{ci.MAIN}")
    commit = git.commit(ci.MAIN)
    stable = publish.stable_tags(publish.releases(REPO))
    latest = stable[0] if stable else ""
    base = git.commit(f"refs/tags/{latest}") if latest else ""
    platforms = Platforms()
    if base and not (args.version or args.notes or args.bump) and not any(
            platforms.ships(f, "desktop") for f in git.changed(base, commit)):
        raise Failure(f"Nothing in the Mac app changed since {latest}. "
                      f"To release anyway: scripts/ship {ci.bump(latest)}")
    found = ci.changes(git, platforms, REPO, base, commit)
    version = ci.choose_version(git, latest, commit, config, found, args.version, args.bump)
    if latest and publish.version_key(version) <= publish.version_key(latest):
        raise Failure(f"{version} is not newer than {latest}")
    notes = changelog.from_input(args.notes) or release_notes("release", version) or changelog.generate(found)
    return latest, version, notes


def run(args, git=None):
    config = Config(environ={}, local=False)
    if args.version in ci.BUMPS:
        args.bump, args.version = args.version, ""
    elif args.version:
        args.version = parse_version(args.version)
    if args.notes_file:
        args.notes = Path(args.notes_file).read_text()
    check_ready(config)
    latest, version, notes = preview(args, config, git or ci.Git())
    print(f"LipSync {version}" + (f" (after {latest})" if latest else "") + f"\n\n{notes}\n")
    if args.dry_run:
        print("Nothing was started.")
        return
    if not args.yes:
        if not sys.stdin.isatty():
            raise Failure("Add --yes to release without a terminal")
        if not re.fullmatch(r"y(es)?", input(f"Release {version} to everyone? [y/N] ").strip(), re.I):
            raise Failure("Cancelled")
    # Pin what was shown, so a merge landing meanwhile can't change the version.
    inputs = {"mode": "publish", "version": version}
    if args.notes:
        inputs["notes"] = args.notes
    run_id = start(inputs)
    url = f"https://github.com/{REPO}/actions/runs/{run_id}"
    log(f"Releasing {version}. It takes about 15 minutes. {url}")
    if args.no_wait:
        return
    print("You can close this window. The release continues on GitHub.", flush=True)
    if subprocess.run(["gh", "run", "watch", str(run_id), "-R", REPO, "--exit-status", "--interval", "15"],
                      check=False).returncode:
        raise Failure(f"The release did not finish. See {url}")
    log(f"Published https://github.com/{REPO}/releases/tag/v{version}")


def main(argv=None):
    parser = argparse.ArgumentParser(prog="scripts/ship", description=__doc__.split("\n\n")[0])
    parser.add_argument("version", nargs="?", default="", help="minor, major or X.Y.Z (default: next patch)")
    parser.add_argument("-m", "--notes", default="", help='your own notes, separated by " | "')
    parser.add_argument("--notes-file", help="file with your own notes")
    parser.add_argument("-y", "--yes", action="store_true", help="don't ask for confirmation")
    parser.add_argument("-n", "--dry-run", action="store_true", help="show the version and notes only")
    parser.add_argument("--no-wait", action="store_true", help="return once the release has started")
    args = parser.parse_args(argv)
    args.bump = ""
    try:
        run(args)
    except (Failure, OSError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    except (KeyboardInterrupt, EOFError):
        return 130
    return 0


if __name__ == "__main__":
    sys.exit(main())
