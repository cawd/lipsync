#!/usr/bin/env python3
"""Decide what .github/workflows/release.yml releases, and publish it.

    ci_release.py plan --notes FILE     Choose the version and notes. Writes GITHUB_OUTPUT.
    ci_release.py publish FOLDER        Publish the build at the checked-out commit.
    ci_release.py authorize             Fail unless a releaser started this run.

Reads the event from the environment GitHub Actions provides.
"""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import changelog  # noqa: E402
import publish  # noqa: E402
from lipsync_build import ROOT, Config, Failure, parse_version, release_notes  # noqa: E402
from platforms import Platforms  # noqa: E402

MAIN = "refs/remotes/origin/main"
MODES = ("publish", "rehearse", "dry-run")
BUMPS = ("patch", "minor", "major")


def releasers(config):
    names = [n for n in re.split(r"[\s,]+", config.get("LIPSYNC_RELEASERS")) if n]
    if not names:
        raise Failure("Set LIPSYNC_RELEASERS in Config/release.env")
    return names


def bump(version, part="patch"):
    major, minor, patch = publish.version_key(version)
    if part == "major":
        return f"{major + 1}.0.0"
    if part == "minor":
        return f"{major}.{minor + 1}.0"
    return f"{major}.{minor}.{patch + 1}"


def next_version(latest, floor, part="patch"):
    """The next version. A higher LIPSYNC_VERSION in Config/release.env wins."""
    floor = parse_version(floor)
    if not latest:
        return floor
    candidate = bump(latest, part)
    return max(candidate, floor, key=publish.version_key)


class Git:
    def __init__(self, root=ROOT):
        self.root = root

    def __call__(self, *args, check=True):
        result = subprocess.run(["git", "-C", str(self.root), *args], capture_output=True, text=True)
        if check and result.returncode:
            raise Failure(f"git {' '.join(args[:2])} failed: {result.stderr.strip()}")
        return result.stdout.strip() if check else result

    def commit(self, ref):
        result = self("rev-parse", "--verify", "-q", f"{ref}^{{commit}}", check=False)
        return result.stdout.strip() if result.returncode == 0 else ""

    def contains(self, newer, older):
        return self("merge-base", "--is-ancestor", older, newer, check=False).returncode == 0

    def changed(self, old, new):
        return [n for n in self("diff", "--name-only", "--no-renames", "-z", old, new).split("\0") if n]

    def tags(self):
        return [t for t in self("tag", "--list", "v*").split() if re.fullmatch(r"v\d+\.\d+\.\d+", t)]

    def history(self, old, new):
        """(sha, subject, body) along main's first parents, newest first."""
        args = ["log", "--first-parent", "--format=%H%x1f%s%x1f%b%x1e"]
        out = self(*args, f"{old}..{new}", check=False) if old else self(*args, "-1", new, check=False)
        if out.returncode:
            raise Failure(f"git log failed: {out.stderr.strip()}")
        return [tuple(entry.lstrip("\n").split("\x1f")) for entry in out.stdout.split("\x1e") if "\x1f" in entry]

    def touched(self, sha):
        parent = self.commit(f"{sha}^1")
        return self.changed(parent, sha) if parent else []


def describe(sha, subject, body, repo):
    """(title, description) for one commit on main."""
    merge = re.match(r"Merge pull request #(\d+) ", subject)
    squash = re.search(r"\(#(\d+)\)$", subject)
    number = (merge or squash)[1] if (merge or squash) else ""
    title = (body.strip().splitlines() or [subject])[0] if merge else subject
    if not number:
        return title, ""
    result = publish.gh("api", f"repos/{repo}/pulls/{number}", check=False)
    if result.returncode:
        return title, ""
    try:
        pull = json.loads(result.stdout)
    except ValueError:
        return title, ""
    return pull.get("title") or title, pull.get("body") or ""


def changes(git, platforms, repo, old, new):
    """Every desktop change since the last release, newest first."""
    found = []
    for sha, subject, body in git.history(old, new):
        if old and not any(platforms.ships(f, "desktop") for f in git.touched(sha)):
            continue
        found.append(describe(sha, subject, body, repo))
    return found


def requested_bump(found):
    titles = " ".join(title.lower() for title, _ in found)
    for part in ("major", "minor"):
        if f"[release {part}]" in titles:
            return part
    return "patch"


def event_inputs(env):
    path = env.get("GITHUB_EVENT_PATH")
    if not path or not Path(path).is_file():
        return {}
    return json.loads(Path(path).read_text()).get("inputs") or {}


def authorize(env, config):
    """Only releasers start releases, and only on main."""
    if env.get("GITHUB_REPOSITORY", "").lower() != config.repo.lower():
        raise Failure(f"Releases can only be published from {config.repo}")
    if env.get("GITHUB_REF") != "refs/heads/main":
        raise Failure("Releases run only on main")
    event = env.get("GITHUB_EVENT_NAME")
    if event != "workflow_dispatch":
        raise Failure(f"Releases start only on request, not on {event}")
    actor = env.get("GITHUB_TRIGGERING_ACTOR") or env.get("GITHUB_ACTOR", "")
    if actor.lower() not in {n.lower() for n in releasers(config)}:
        raise Failure(f"{actor or 'This account'} may not release. Releasers are listed in "
                      "LIPSYNC_RELEASERS in Config/release.env.")


def choose_version(git, latest, commit, config, found, version="", part=""):
    if version:
        return parse_version(version.strip())
    if part in ("", "patch"):
        part = requested_bump(found)
    version = next_version(latest, config.get("LIPSYNC_VERSION", "1.0.0"), part)
    # Step over a tag left behind without a release.
    taken = set(git.tags())
    while f"v{version}" in taken and git.commit(f"refs/tags/v{version}") != commit:
        version = bump(version)
    return version


def plan(env, git=None, platforms=None, config=None):
    """Returns a dict with mode, version, commit and notes."""
    git, platforms = git or Git(), platforms or Platforms()
    config = config or Config(environ=env, local=False)
    inputs = event_inputs(env)
    authorize(env, config)
    mode = inputs.get("mode") or "publish"
    part = inputs.get("bump") or ""
    if mode not in MODES or (part and part not in BUMPS):
        raise Failure(f"Unknown mode {mode!r} or bump {part!r}")
    commit = git.commit("HEAD")
    if not git.contains(MAIN, commit):
        raise Failure(f"{commit[:10]} is not on main")

    stable = publish.stable_tags(publish.releases(config.repo))
    latest = stable[0] if stable else ""
    base = git.commit(f"refs/tags/{latest}") if latest else ""
    if latest and not base:
        raise Failure(f"Cannot find tag {latest} in this checkout")
    if base and base != commit and git.contains(base, commit):
        raise Failure(f"{latest} was built from a newer commit than {commit[:10]}")
    asked = part in ("minor", "major") or any((inputs.get(k) or "").strip() for k in ("version", "notes"))
    if mode == "publish" and base and not asked and not any(
            platforms.ships(f, "desktop") for f in git.changed(base, commit)):
        raise Failure(f"Nothing in the desktop app changed since {latest}. "
                      "Name a version to release anyway.")

    found = changes(git, platforms, config.repo, base, commit)
    version = choose_version(git, latest, commit, config, found, inputs.get("version") or "", part)
    if mode == "publish":
        publish.check(config.repo, "release", f"v{version}")
    notes = changelog.from_input(inputs.get("notes") or "") or release_notes("release", version) \
        or changelog.generate(found)
    return {"mode": mode, "version": version, "commit": commit, "notes": notes}


def emit(env, result):
    if env.get("GITHUB_OUTPUT"):
        with open(env["GITHUB_OUTPUT"], "a") as out:
            out.write(f"mode={result['mode']}\nversion={result['version']}\ncommit={result['commit']}\n")
    text = f"### LipSync {result['version']} ({result['mode']})\n\nCommit `{result['commit'][:10]}`\n\n{result['notes']}\n"
    print(text)
    if env.get("GITHUB_STEP_SUMMARY"):
        with open(env["GITHUB_STEP_SUMMARY"], "a") as out:
            out.write(text)


def ship(folder, env, git=None):
    git = git or Git()
    config = Config(environ=env, local=False)
    authorize(env, config)
    try:
        publish.upload(folder, git.commit("HEAD"))
    except publish.TagRefused as exc:
        raise Failure(f"{exc} Nothing was published. Run scripts/ship again.") from None
    meta = json.loads((Path(folder) / "release.json").read_text())
    if env.get("GITHUB_STEP_SUMMARY"):
        with open(env["GITHUB_STEP_SUMMARY"], "a") as out:
            out.write(f"Published https://github.com/{config.repo}/releases/tag/{meta['tag']}\n")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("plan").add_argument("--notes", required=True)
    sub.add_parser("publish").add_argument("folder")
    sub.add_parser("authorize")
    args = parser.parse_args(argv)
    env = dict(os.environ)
    try:
        if args.command == "plan":
            result = plan(env)
            Path(args.notes).write_text(result["notes"] + "\n")
            emit(env, result)
        elif args.command == "authorize":
            authorize(env, Config(environ=env, local=False))
        else:
            ship(args.folder, env)
    except Failure as exc:
        print(f"::error::{exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
