import base64
from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime, timezone
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import changelog  # noqa: E402
import ci_release as ci  # noqa: E402
import lipsync_build as lb  # noqa: E402
import platforms  # noqa: E402
import publish  # noqa: E402
import setup_ci  # noqa: E402
import ship  # noqa: E402

SIG = base64.b64encode(bytes(64)).decode()
WORKFLOWS = lb.ROOT / ".github/workflows"


def done(out="", code=0, err=""):
    return subprocess.CompletedProcess([], code, out if isinstance(out, str) else json.dumps(out), err)


class PlatformTests(unittest.TestCase):
    def setUp(self):
        self.p = platforms.Platforms()

    def test_repository_is_classified(self):
        self.assertEqual(platforms.problems(), [])

    def test_owners(self):
        for path, owner in (("Mac/Viewer.swift", "desktop"), ("Engine/runner.py", "desktop"),
                            ("Engine/uv.lock", "desktop"), ("Engine/test_runner.py", "none"),
                            ("Engine/README.md", "none"), ("Mobile/src/App.tsx", "ios"),
                            ("Mobile/src/a/b.test.tsx", "none"), ("Phone/Core/BridgeGate.swift", "ios"),
                            ("Shared/FaceWire.swift", "shared"), ("site/app.js", "none"),
                            ("scripts/lib/lipsync_build.py", "desktop"), ("scripts/check", "none"),
                            ("Unknown/file", None)):
            self.assertEqual(self.p.owner(path), owner, path)

    def test_shared_code_triggers_both(self):
        for app in ("desktop", "ios"):
            self.assertTrue(self.p.ships("Shared/FaceWire.swift", app))
            self.assertIn("Shared/**", self.p.filters(app))

    def test_filters_agree_with_rules(self):
        files = platforms.tracked()
        for app in ("desktop", "ios"):
            filters = [(f.startswith("!"), platforms.glob(f.lstrip("!"))) for f in self.p.filters(app)]
            for name in files:
                hit = False
                for negative, regex in filters:
                    if regex.fullmatch(name):
                        hit = not negative
                self.assertEqual(hit, self.p.ships(name, app), f"{app}: {name}")

    def test_build_inputs_are_found(self):
        found = set(platforms.inputs())
        for pair in (("desktop", "Mac/"), ("desktop", "Shared/"), ("ios", "Phone/"),
                     ("ios", "Phone/Camera.swift"), ("ios", "Shared/LipSync.icon/")):
            self.assertIn(pair, found)


class WorkflowTests(unittest.TestCase):
    def jobs(self, name):
        text = (WORKFLOWS / name).read_text()
        head, body = text.split("\njobs:\n")
        return head, re.split(r"\n(?=  \w+:\n)", "\n" + body)

    def test_secrets_only_inside_the_environment(self):
        for path in WORKFLOWS.glob("*.yml"):
            head, jobs = self.jobs(path.name)
            self.assertNotIn("secrets.", head, path.name)
            self.assertNotIn("pull_request_target", head, path.name)
            self.assertNotIn("workflow_run", head, path.name)
            for job in jobs:
                if "secrets." in job:
                    self.assertIn(f"\n    environment: {setup_ci.ENVIRONMENT}\n", job, path.name)
                    self.assertNotIn("pull_request", head, path.name)

    def test_preview_has_no_secrets(self):
        text = (WORKFLOWS / "preview.yml").read_text()
        self.assertNotIn("secrets.", text)
        self.assertNotIn("environment:", text)
        self.assertNotIn("contents: write", text)

    def test_preview_runs_on_request_and_never_blocks_merging(self):
        head, jobs = self.jobs("preview.yml")
        self.assertIn("types: [labeled, synchronize, reopened]", head)
        self.assertIn("workflow_dispatch:", head)
        self.assertNotIn("concurrency", head)
        build = next(j for j in jobs if j.lstrip().startswith("build:"))
        self.assertIn(f"labels.*.name, '{setup_ci.LABEL}'", build)
        self.assertIn("cancel-in-progress: true", build)
        for rules in setup_ci.rulesets([]):
            self.assertNotIn("required_status_checks", [r["type"] for r in rules["rules"]])

    def test_rehearsal_step_exists(self):
        self.assertIn(f"- name: {setup_ci.PASSED_STEP}\n", (WORKFLOWS / "release.yml").read_text())

    def test_release_triggers(self):
        head, _ = self.jobs("release.yml")
        self.assertNotIn("push:", head)
        self.assertIn("workflow_dispatch:", head)
        self.assertNotIn("tags:", head)
        self.assertIn("cancel-in-progress: false", head)
        self.assertIn(f"vars.{setup_ci.SWITCH}", (WORKFLOWS / "release.yml").read_text())
        for name in setup_ci.CERT + setup_ci.API + setup_ci.APPLE_ID + ("SPARKLE_PRIVATE_KEY",):
            self.assertIn(f"secrets.{name} ", (WORKFLOWS / "release.yml").read_text())


class ChangelogTests(unittest.TestCase):
    def test_generate(self):
        notes = changelog.generate([("fix(mac): steadier tracking (#12)", ""), ("ci: cache things", ""),
                                    ("Internal title", "Intro\n\n## Release notes\n- **Fast.** Opens sooner.\n\n## Tests\n- ran"),
                                    ("Hidden", "## Release notes\nNone."), ("Add themes [release minor]", "")])
        self.assertEqual(notes, "- Steadier tracking.\n- **Fast.** Opens sooner.\n- Add themes.")
        self.assertEqual(changelog.generate([]), f"- {changelog.FALLBACK}")

    def test_input_and_entries(self):
        self.assertEqual(changelog.from_input("One | - Two\\nThree"), "- One\n- Two\n- Three")
        self.assertEqual(changelog.entries("- **Fast:** Opens `now`.\n- Plain [link](https://x)\n  more"),
                         [["Fast.", "Opens now."], ["", "Plain link more"]])

    def test_site_data(self):
        now = datetime(2027, 1, 2, 2, 0, tzinfo=timezone.utc)
        old = {"changelog": [{"version": "1.0.0", "date": "2026-12-31", "notes": [["", "x"]]}]}
        data = json.loads(changelog.site_data({"version": "1.0.1", "build": "5", "repo": "o/r", "notes": "- A."},
                                              118_879_683, "abc", old, now))
        self.assertEqual(data["download"]["size"], "119 MB")
        self.assertEqual(data["date"], "2027-01-01")
        self.assertEqual([e["version"] for e in data["changelog"]], ["1.0.1", "1.0.0"])


class FakeGitHub:
    def __init__(self, git):
        self.git, self.released, self.pulls, self.calls = git, [], {}, []
        self.refuse, self.site = False, {}

    def __call__(self, *args, check=True):
        args = [str(a) for a in args]
        self.calls.append(args)
        result = self.answer(args)
        if check and result.returncode:
            raise lb.Failure(result.stderr)
        return result

    def answer(self, args):
        joined = " ".join(args)
        if args[:2] == ["repo", "view"]:
            return done({"visibility": "PUBLIC", "viewerPermission": ""})
        if "/releases?" in joined:
            return done("\n".join(json.dumps({"id": i, "tag_name": t, "draft": False, "prerelease": False})
                                  for i, t in enumerate(self.released)))
        if "/releases/latest" in joined:
            return done(self.released[-1]) if self.released else done(code=1, err="HTTP 404")
        if "/pulls/" in joined:
            pull = self.pulls.get(args[1].rsplit("/", 1)[1])
            return done(pull) if pull else done(code=1, err="HTTP 404")
        if "/git/ref/tags/" in joined:
            return done({}) if self.git.commit("refs/tags/" + args[1].rsplit("/", 1)[1]) else done(code=1, err="HTTP 404")
        if "/commits/main" in joined:
            return done(self.git.commit(ci.MAIN))
        if "/commits/refs/tags/" in joined:
            return done(self.git.commit("refs/tags/" + args[1].rsplit("/", 1)[1]))
        if joined.endswith("/git/refs") or "/git/refs " in joined:
            if self.refuse:
                return done(code=1, err="gh: Resource not accessible by integration (HTTP 403)")
            self.git("tag", args[5].split("/")[-1], args[7].split("=")[1])
            return done({})
        if args[:2] == ["release", "download"]:
            folder, name = Path(args[-1]), args[6]
            if name == "appcast.xml":
                (folder / name).write_text(lb.appcast("L", "1.0.0", "1", "https://x", 1, SIG, "15.0"))
            elif args[2] in self.site:
                (folder / name).write_text(json.dumps(self.site[args[2]]))
            else:
                return done(code=1, err="no assets")
            return done()
        if args[:2] == ["release", "create"]:
            self.released.append(args[2])
            for a in args:
                if a.endswith(changelog.SITE_FILE):
                    self.site[args[2]] = json.loads(Path(a).read_text())
            return done()
        if args[:2] == ["workflow", "run"]:
            return done()
        raise AssertionError(joined)


class PlanTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name) / "repo"
        self.root.mkdir()
        self.temp = Path(temp.name)
        env = {"GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "t",
               "GIT_AUTHOR_EMAIL": "t@e.x", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@e.x",
               "GITHUB_ACTIONS": "true", "GITHUB_REPOSITORY": lb.REPO}
        patch = mock.patch.dict(os.environ, env)
        patch.start()
        self.addCleanup(patch.stop)
        self.git = ci.Git(self.root)
        self.git("init", "-q", "-b", "main")
        self.hub = FakeGitHub(self.git)
        patch = mock.patch.object(publish, "gh", self.hub)
        patch.start()
        self.addCleanup(patch.stop)
        self.config = lb.Config(environ={"LIPSYNC_RELEASERS": "alice,Bob", "LIPSYNC_VERSION": "1.0.0"}, local=False)
        self.n = 0
        self.commit("Mac/A.swift", "Start")
        self.release("v1.2.3")

    def commit(self, path, subject, body=""):
        self.n += 1
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(str(self.n))
        self.git("add", "-A")
        self.git("commit", "-q", "-m", subject, "-m", body)
        self.git("update-ref", ci.MAIN, "HEAD")
        return self.git.commit("HEAD")

    def release(self, tag):
        self.git("tag", tag)
        self.hub.released.append(tag)

    def env(self, inputs=None, actor="alice", **extra):
        env = {"GITHUB_REPOSITORY": lb.REPO, "GITHUB_REF": "refs/heads/main", "GITHUB_EVENT_NAME": "push",
               "GITHUB_TRIGGERING_ACTOR": actor}
        event = self.temp / "event.json"
        event.write_text(json.dumps({"inputs": inputs or {}}))
        env.update(GITHUB_EVENT_NAME="workflow_dispatch", GITHUB_EVENT_PATH=str(event))
        env.update(extra)
        return env

    def plan(self, inputs=None, **extra):
        return ci.plan(self.env(inputs, **extra), self.git, platforms.Platforms(), self.config)

    def test_versions(self):
        self.assertEqual(ci.next_version("", "1.0.0"), "1.0.0")
        self.assertEqual(ci.next_version("v1.2.9", "1.0.0"), "1.2.10")
        self.assertEqual(ci.next_version("v1.2.9", "1.0.0", "minor"), "1.3.0")
        self.assertEqual(ci.next_version("v1.2.9", "2.0.0"), "2.0.0")

    def test_release_covers_every_desktop_change_since_the_last(self):
        self.commit("Mobile/a.ts", "Phone only")
        with self.assertRaisesRegex(lb.Failure, "Nothing in the desktop app"):
            self.plan({"mode": "publish", "bump": "patch"})
        self.commit("Shared/B.swift", "Merge pull request #7 from o/b", "Faster pairing")
        self.hub.pulls["7"] = {"title": "Faster pairing", "body": ""}
        head = self.commit("Mac/A.swift", "Calmer pill")
        result = self.plan({"mode": "publish", "bump": "patch"})
        self.assertEqual((result["version"], result["commit"], result["mode"]), ("1.2.4", head, "publish"))
        self.assertEqual(result["notes"], "- Calmer pill.\n- Faster pairing.")

    def test_long_batches_keep_every_note(self):
        notes = changelog.generate([(f"Change {i}", "") for i in range(60)])
        self.assertEqual(len(notes.splitlines()), 60)

    def test_markers_and_stray_tags(self):
        self.commit("Mac/A.swift", "Big change [release minor]")
        self.git("tag", "v1.3.0", "v1.2.3")
        self.assertEqual(self.plan({"bump": "patch"})["version"], "1.3.1")

    def test_manual(self):
        result = self.plan({"mode": "rehearse", "bump": "minor", "notes": "One | Two"}, actor="bob")
        self.assertEqual((result["mode"], result["version"], result["notes"]), ("rehearse", "1.3.0", "- One\n- Two"))
        self.assertEqual(self.plan({"mode": "rehearse"})["version"], "1.2.4")
        self.assertEqual(self.plan({"version": "3.0.0"})["version"], "3.0.0")
        with self.assertRaises(lb.Failure):
            self.plan({"version": "1.0.0"})
        with self.assertRaisesRegex(lb.Failure, "may not release"):
            self.plan({}, actor="mallory")
        with self.assertRaisesRegex(lb.Failure, "only on request"):
            self.plan({}, GITHUB_EVENT_NAME="push")
        with self.assertRaisesRegex(lb.Failure, "only on main"):
            self.plan({}, GITHUB_REF="refs/heads/dev")
        with self.assertRaises(lb.Failure):
            self.plan(GITHUB_REPOSITORY="fork/lipsync")

    def command(self, *argv, switch="on", user="stockeh", active=False):
        started = []
        runs = [{"id": 1, "status": "in_progress" if active else "completed", "html_url": "https://run/1"}]

        def api(path, body=None):
            if path == "user":
                return {"login": user}
            if body:
                started.append(body)
                return {"workflow_run_id": 2}
            return {"workflow_runs": runs}

        def gh(*args, check=True):
            if args[:2] == ("auth", "status"):
                return done()
            if "/actions/variables/" in args[1]:
                return done(switch)
            return self.hub(*args, check=check)

        self.git("remote", "remove", "origin", check=False)
        self.git("remote", "add", "origin", str(self.root))
        out = io.StringIO()
        with mock.patch.object(ship, "api", api), mock.patch.object(publish, "gh", gh), \
                mock.patch.object(ci, "Git", return_value=self.git), \
                mock.patch.object(ship.shutil, "which", return_value="gh"), \
                mock.patch.object(sys.stdin, "isatty", return_value=False), \
                redirect_stdout(out), redirect_stderr(out):
            code = ship.main(list(argv))
        return code, out.getvalue(), started

    def test_ship_command(self):
        code, out, _ = self.command("--yes")
        self.assertEqual(code, 1)
        self.assertIn("scripts/ship 1.2.4", out)
        self.commit("Mac/A.swift", "Calmer pill")
        code, out, started = self.command("--dry-run")
        self.assertEqual((code, started), (0, []))
        self.assertIn("LipSync 1.2.4 (after v1.2.3)\n\n- Calmer pill.", out)
        self.assertIn("--yes", self.command()[1])
        code, out, started = self.command("--yes", "--no-wait")
        self.assertEqual(code, 0, out)
        self.assertEqual(started, [{"ref": "main", "inputs": {"mode": "publish", "version": "1.2.4"}}])
        self.assertEqual(self.command("minor", "-y", "--no-wait", "-m", "Hi")[2][0]["inputs"],
                         {"mode": "publish", "version": "1.3.0", "notes": "Hi"})
        for extra, message in (({"switch": "pending"}, "setup-ci"), ({"user": "mallory"}, "may not release"),
                               ({"active": True}, "already running")):
            code, out, started = self.command("-y", **extra)
            self.assertEqual((code, started), (1, []))
            self.assertIn(message, out)

    def build(self, version, build):
        folder = self.temp / f"out-{version}"
        dist = folder / "dist"
        dist.mkdir(parents=True)
        (dist / "LipSync.dmg").write_bytes(b"dmg")
        (dist / "appcast.xml").write_text(lb.appcast("L", version, build, "https://x", 3, SIG, "15.0"))
        (dist / "SHA256SUMS").write_text("".join(f"{lb.sha256(dist / n)}  {n}\n" for n in ("LipSync.dmg", "appcast.xml")))
        (folder / "release.json").write_text(json.dumps({
            "channel": "release", "version": version, "build": build, "repo": lb.REPO, "tag": f"v{version}",
            "notarized": True, "notes": "- New.", "files": ["LipSync.dmg", "appcast.xml", "SHA256SUMS"]}))
        return folder

    def ship(self, folder):
        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            ci.ship(folder, self.env(actor="stockeh"), self.git)

    def test_publish_pins_the_commit_and_extends_the_changelog(self):
        head = self.commit("Mac/A.swift", "One")
        self.commit("site/a.js", "Later")
        self.git("checkout", "-q", head)
        self.ship(self.build("1.2.4", "10"))
        self.assertEqual(self.git.commit("refs/tags/v1.2.4"), head)
        self.assertIn("--verify-tag", next(c for c in self.hub.calls if c[:2] == ["release", "create"]))
        self.git("checkout", "-q", "main")
        self.commit("Mac/A.swift", "Two")
        self.ship(self.build("1.2.5", "11"))
        self.assertEqual([e["version"] for e in self.hub.site["v1.2.5"]["changelog"]], ["1.2.5", "1.2.4"])

    def test_refused_tag_publishes_nothing(self):
        self.commit("Mac/A.swift", "One")
        self.hub.refuse = True
        with self.assertRaisesRegex(lb.Failure, "scripts/ship again"):
            self.ship(self.build("1.2.4", "10"))
        self.assertEqual(self.hub.released, ["v1.2.3"])


class PreviewTests(unittest.TestCase):
    def test_preview_is_separate_and_never_updates(self):
        config = lb.Config(environ={}, local=False)
        info = lb.preview_info(lb.stamp({}, "release", config.bundle_id("release"), "1.0.0", "1",
                                        feed="https://x", key="k"), config)
        self.assertTrue(info["CFBundleIdentifier"].endswith(".preview"))
        self.assertEqual(info["LipSyncChannel"], "release")
        self.assertNotIn("SUFeedURL", info)
        for name in ("ReaderProcess", "ReadingSession", "Viewer"):
            self.assertIn('hasSuffix(".preview")', (lb.ROOT / f"Mac/{name}.swift").read_text())


class SetupTests(unittest.TestCase):
    def setUp(self):
        self.calls, self.policies, self.secrets, self.variables, self.rules = [], [], {}, {}, []
        self.stray, self.reject_users = ["SPARKLE_PRIVATE_KEY"], False
        self.labels = []
        self.runs, self.outcome, self.step, self.returns_id = [], "success", "success", True
        patch = mock.patch.object(setup_ci.time, "sleep")
        patch.start()
        self.addCleanup(patch.stop)
        patch = mock.patch.object(setup_ci, "gh", self.gh)
        patch.start()
        self.addCleanup(patch.stop)

    def gh(self, *args, data=None, check=True):
        self.calls.append(args)
        if args[0] in ("auth",):
            return done()
        if args[:2] == ("secret", "set"):
            self.assertEqual(args[-2:], ("--env", "release"))
            self.secrets[args[2]] = data
            return done()
        if args[:2] == ("variable", "set"):
            self.variables[args[2]] = args[-1]
            return done()
        if args[0] == "workflow":
            return done()
        if "-H" in args:
            return done((WORKFLOWS / "release.yml").read_text())
        method, path, body = args[2], args[3], json.loads(data) if data else None
        path = path.replace(f"repos/{lb.REPO}", "").lstrip("/").split("?")[0]
        missing = done(code=1, err="gh: Not Found (HTTP 404)")
        if path == "":
            return done({"private": False, "permissions": {"admin": True}})
        if path == "user":
            return done({"login": "stockeh"})
        if path.startswith("users/"):
            return done({"id": len(path)})
        if path.startswith("collaborators/"):
            return done({"permission": "write"})
        if path == "rulesets":
            if method == "GET":
                return done(self.rules)
            if self.reject_users and any(a["actor_type"] == "User" for a in body["bypass_actors"]):
                return done(code=1, err="HTTP 422")
            self.rules.append({"id": len(self.rules), **body})
            return done({})
        if path == "labels/preview":
            return done({"name": "preview"}) if self.labels else missing
        if path == "labels":
            self.labels.append(body["name"])
            return done(body)
        if path == "actions/variables/LIPSYNC_CI_RELEASE":
            value = self.variables.get("LIPSYNC_CI_RELEASE")
            return done({"value": value}) if value else missing
        if path == "actions/workflows/release.yml/dispatches":
            self.assertEqual(body["inputs"], {"mode": "rehearse"})
            self.assertEqual(self.variables["LIPSYNC_CI_RELEASE"], "pending")
            self.runs.append(len(self.runs) + 1)
            return done({"workflow_run_id": self.runs[-1]}) if self.returns_id else done()
        if path == "actions/workflows/release.yml/runs":
            return done({"workflow_runs": [{"id": r} for r in self.runs]})
        if path.endswith("/jobs"):
            return done({"jobs": [{"steps": [{"name": "Rehearsal passed", "conclusion": self.step}]}]})
        if path.startswith("actions/runs/"):
            return done({"status": "completed", "conclusion": self.outcome})
        if path.startswith("rulesets/"):
            return done({})
        if path.startswith("orgs/"):
            if path.endswith("/teams/lipsync-releasers"):
                return missing
            if path.endswith("/teams"):
                return done({"id": 99})
            return done([]) if path.endswith("/members") else done()
        if path == "environments/release":
            self.assertEqual(body["reviewers"], [])
            return done({})
        if path == "environments/release/deployment-branch-policies":
            if method == "POST":
                self.policies.append({"id": 50, **body})
                return done({})
            return done({"branch_policies": self.policies})
        if path.startswith("environments/release/deployment-branch-policies/"):
            self.policies = [p for p in self.policies if str(p["id"]) != path.rsplit("/", 1)[1]]
            return done()
        if path == "environments/release/secrets":
            return done({"secrets": [{"name": n} for n in self.secrets]})
        if path == "actions/secrets":
            return done({"secrets": [{"name": n} for n in self.stray + ["OTHER"]]})
        if path.startswith("actions/secrets/"):
            self.stray.remove(path.rsplit("/", 1)[1])
            return done()
        raise AssertionError(args)

    def setup(self, *argv):
        out = io.StringIO()
        values = {"SPARKLE_PRIVATE_KEY": "very-secret"}
        with mock.patch.object(setup_ci.shutil, "which", return_value="gh"), \
                mock.patch.object(setup_ci, "collect", side_effect=lambda c, a, have: {} if have else values), \
                mock.patch.dict(os.environ, {"APPLE_TEAM_ID": ""}), redirect_stdout(out), redirect_stderr(out):
            code = setup_ci.main(list(argv))
        return code, out.getvalue()

    def test_setup(self):
        self.policies = [{"id": 1, "name": "*", "type": "branch"}]
        code, out = self.setup()
        self.assertEqual(code, 0, out)
        self.assertNotIn("very-secret", out)
        self.assertFalse(any("very-secret" in " ".join(c) for c in self.calls))
        self.assertEqual(self.secrets, {"SPARKLE_PRIVATE_KEY": "very-secret"})
        self.assertEqual([p["name"] for p in self.policies], ["main"])
        self.assertEqual(self.stray, [])
        self.assertEqual(self.variables["LIPSYNC_CI_RELEASE"], "on")
        self.assertEqual(len(self.rules[0]["bypass_actors"]), 2)
        order = [c[0] + " " + c[2] for c in self.calls if c[0] in ("secret", "variable")]
        self.assertEqual(order[0], "variable LIPSYNC_CI_RELEASE")
        self.assertEqual(order[-1], "variable LIPSYNC_CI_RELEASE")
        self.assertEqual(self.runs, [1])
        self.assertNotIn("LIPSYNC_OTA_AUTO", self.variables)
        self.assertEqual(self.setup()[0], 0)
        self.assertEqual(self.runs, [1])
        self.assertEqual(self.labels, ["preview"])
        self.variables["LIPSYNC_CI_RELEASE"] = "paused"
        self.assertEqual(self.setup()[0], 0)
        self.assertEqual(self.variables["LIPSYNC_CI_RELEASE"], "paused")

    def test_releases_stay_off_until_a_rehearsal_passes(self):
        self.returns_id = False
        self.outcome = "failure"
        code, out = self.setup()
        self.assertEqual(code, 1)
        self.assertIn("stay off", out)
        self.assertEqual(self.variables["LIPSYNC_CI_RELEASE"], "pending")
        self.outcome, self.step = "success", "skipped"
        self.assertEqual(self.setup()[0], 1)
        self.assertEqual(self.variables["LIPSYNC_CI_RELEASE"], "pending")
        self.step = "success"
        self.assertEqual(self.setup()[0], 0)
        self.assertEqual(self.variables["LIPSYNC_CI_RELEASE"], "on")
        self.assertEqual(len(self.runs), 3)

    def test_falls_back_to_a_team(self):
        self.reject_users = True
        self.assertEqual(self.setup()[0], 0)
        self.assertEqual(self.rules[0]["bypass_actors"][0]["actor_type"], "Team")

    def test_nothing_changes_when_keys_are_missing(self):
        with mock.patch.object(setup_ci, "KEYS", Path("/nonexistent")), \
                mock.patch.dict(os.environ, {"SPARKLE_PRIVATE_KEY_FILE": ""}):
            with self.assertRaisesRegex(lb.Failure, "No Sparkle key"):
                setup_ci.sparkle_key(lb.Config(environ={}, local=False), "/tmp")

    def test_notary_key(self):
        with tempfile.TemporaryDirectory() as temp:
            key = Path(temp) / "AuthKey_ABC123.p8"
            key.write_text("-----BEGIN PRIVATE KEY-----\nx\n")
            args = mock.Mock(api_key=str(key), apple_id=None, issuer="57246542-96fe-1a63-e053-0824d011072a")
            with mock.patch.object(setup_ci, "notary_works", return_value=True), redirect_stdout(io.StringIO()):
                self.assertEqual(setup_ci.notary({}, args)["APPLE_API_KEY_ID"], "ABC123")
            with mock.patch.object(setup_ci, "notary_works", return_value=False), redirect_stdout(io.StringIO()), \
                    self.assertRaisesRegex(lb.Failure, "rejected"):
                setup_ci.notary({}, args)


if __name__ == "__main__":
    unittest.main()
