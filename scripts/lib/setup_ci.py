#!/usr/bin/env python3
"""Turn on automatic releases from GitHub Actions.

Run once through scripts/setup-ci on the Mac that holds the signing keys.
Secrets go to `gh` on standard input and are never printed. Running it again
is safe and keeps secrets that are already stored.
"""

import argparse
import base64
import getpass
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import shutil
import subprocess
import sys
import time
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ci_release import releasers  # noqa: E402
from lipsync_build import (REPO, ROOT, Config, Failure, choose_identity, clean_env, log,  # noqa: E402
                           run, sign_update, warn)

ENVIRONMENT = "release"
SWITCH = "LIPSYNC_CI_RELEASE"
PASSED_STEP = "Rehearsal passed"
POLL = 20
KEYS = Path.home() / ".config" / "lipsync"
API_PAGE = "https://appstoreconnect.apple.com/access/integrations/api"
CERT = ("MACOS_CERTIFICATE_P12", "MACOS_CERTIFICATE_PASSWORD")
API = ("APPLE_API_KEY_P8", "APPLE_API_KEY_ID", "APPLE_API_ISSUER_ID")
APPLE_ID = ("APPLE_ID", "APPLE_APP_PASSWORD")
OTA = {"OTA_PRIVATE_KEY": "release", "OTA_LAB_PRIVATE_KEY": "lab"}
ALL_SECRETS = CERT + API + APPLE_ID + ("SPARKLE_PRIVATE_KEY", "SPARKLE_LAB_PRIVATE_KEY") + tuple(OTA)
MAIN_RULES = "LipSync: only releasers update main"
GUARD_RULES = "LipSync: keep main"
TAG_RULES = "LipSync: protect release tags"
TEAM = "lipsync-releasers"
LABEL = "preview"


# ---------------------------------------------------------------- GitHub

def gh(*args, data=None, check=True):
    """Run gh. Errors name only the command, never what was sent."""
    result = subprocess.run(["gh", *args], input=data, text=True, capture_output=True, check=False,
                            env=clean_env(**{k: os.environ[k] for k in ("GH_TOKEN", "GITHUB_TOKEN")
                                             if k in os.environ}))
    if check and result.returncode:
        raise Failure(f"gh {' '.join(args[:4])} failed: {result.stderr.strip()}")
    return result


def api(path, method="GET", body=None, missing_ok=False):
    args = ["api", "-X", method, path]
    if body is not None:
        args += ["--input", "-"]
    result = gh(*args, data=json.dumps(body) if body is not None else None, check=False)
    if result.returncode:
        if missing_ok and ("HTTP 404" in result.stderr or "Not Found" in result.stderr):
            return None
        raise Failure(f"GitHub refused {method} {path}: {(result.stderr + ' ' + result.stdout).strip()}")
    return json.loads(result.stdout) if result.stdout.strip() else {}


def repo_api(path="", **kwargs):
    return api(f"repos/{REPO}{'/' + path if path else ''}", **kwargs)


def stored_secrets():
    found = repo_api(f"environments/{ENVIRONMENT}/secrets?per_page=100", missing_ok=True) or {}
    return {s["name"] for s in found.get("secrets", [])}


def store_secret(name, value):
    result = gh("secret", "set", name, "-R", REPO, "--env", ENVIRONMENT, data=value, check=False)
    if result.returncode:
        raise Failure(f"Could not store {name} on GitHub")
    print(f"    stored {name}")


def set_variable(name, value):
    gh("variable", "set", name, "-R", REPO, "--body", value)


# ---------------------------------------------------------------- protection

def check_access(names):
    if gh("auth", "status", check=False).returncode:
        raise Failure("Sign in to GitHub first: gh auth login")
    info = repo_api()
    if info.get("private"):
        raise Failure(f"{REPO} must be public")
    if not info.get("permissions", {}).get("admin"):
        raise Failure(f"This needs an admin of {REPO}")
    me = api("user")["login"]
    if me.lower() not in {n.lower() for n in names}:
        raise Failure(f"gh is signed in as {me}, who is not in LIPSYNC_RELEASERS. "
                      "Continuing would lock you out of main.")
    people = {}
    for name in names:
        people[name] = api(f"users/{name}")["id"]
        access = repo_api(f"collaborators/{name}/permission", missing_ok=True) or {}
        if access.get("permission") not in ("admin", "write", "maintain"):
            raise Failure(f"{name} needs write access to {REPO}")
    return me, people


def rulesets(actors):
    # No required status checks, so a preview build never holds up a merge.
    main = {"ref_name": {"include": ["refs/heads/main"], "exclude": []}}
    update = {"type": "update", "parameters": {"update_allows_fetch_and_merge": False}}
    return [
        {"name": MAIN_RULES, "target": "branch", "enforcement": "active", "conditions": main,
         "bypass_actors": actors, "rules": [update]},
        {"name": GUARD_RULES, "target": "branch", "enforcement": "active", "conditions": main,
         "bypass_actors": [], "rules": [{"type": "deletion"}, {"type": "non_fast_forward"}]},
        # Creating tags stays open because the release workflow creates them.
        {"name": TAG_RULES, "target": "tag", "enforcement": "active",
         "conditions": {"ref_name": {"include": ["refs/tags/v*"], "exclude": []}},
         "bypass_actors": actors, "rules": [update, {"type": "deletion"}]},
    ]


def save_rulesets(actors):
    existing = {r["name"]: r["id"] for r in repo_api("rulesets?per_page=100&includes_parents=false")}
    for rules in rulesets(actors):
        if rules["name"] in existing:
            repo_api(f"rulesets/{existing[rules['name']]}", method="PUT", body=rules)
        else:
            repo_api("rulesets", method="POST", body=rules)


def releaser_team(people):
    org, name = REPO.split("/")
    team = api(f"orgs/{org}/teams/{TEAM}", missing_ok=True) or api(
        f"orgs/{org}/teams", method="POST",
        body={"name": TEAM, "description": "People who may release LipSync", "privacy": "closed"})
    api(f"orgs/{org}/teams/{TEAM}/repos/{org}/{name}", method="PUT", body={"permission": "push"})
    for member in api(f"orgs/{org}/teams/{TEAM}/members?per_page=100"):
        if member["login"].lower() not in {p.lower() for p in people}:
            api(f"orgs/{org}/teams/{TEAM}/memberships/{member['login']}", method="DELETE")
    for person in people:
        api(f"orgs/{org}/teams/{TEAM}/memberships/{person}", method="PUT", body={"role": "member"})
    return team["id"]


def protect(people):
    log(f"Letting only {', '.join(people)} update main")
    try:
        save_rulesets([{"actor_id": i, "actor_type": "User", "bypass_mode": "always"} for i in people.values()])
    except Failure as exc:
        if "422" not in str(exc):
            raise
        team = releaser_team(people)
        save_rulesets([{"actor_id": team, "actor_type": "Team", "bypass_mode": "always"}])


def limit_environment():
    log(f"Limiting the '{ENVIRONMENT}' environment to main")
    path = f"environments/{ENVIRONMENT}"
    repo_api(path, method="PUT", body={
        "wait_timer": 0, "reviewers": [],
        "deployment_branch_policy": {"protected_branches": False, "custom_branch_policies": True}})
    policies = repo_api(f"{path}/deployment-branch-policies?per_page=100").get("branch_policies", [])
    kept = False
    for policy in policies:
        if policy["name"] == "main" and policy.get("type", "branch") == "branch":
            kept = True
        else:
            repo_api(f"{path}/deployment-branch-policies/{policy['id']}", method="DELETE")
    if not kept:
        repo_api(f"{path}/deployment-branch-policies", method="POST", body={"name": "main", "type": "branch"})
    policies = repo_api(f"{path}/deployment-branch-policies?per_page=100").get("branch_policies", [])
    if [(p["name"], p.get("type", "branch")) for p in policies] != [("main", "branch")]:
        raise Failure(f"The '{ENVIRONMENT}' environment is not limited to main. No secrets were uploaded.")


def remove_stray_secrets():
    """Repository secrets are readable from any branch."""
    found = {s["name"] for s in repo_api("actions/secrets?per_page=100").get("secrets", [])}
    for name in sorted(found & set(ALL_SECRETS)):
        repo_api(f"actions/secrets/{name}", method="DELETE")
        print(f"    removed the repository-wide copy of {name}")


def create_label():
    if repo_api(f"labels/{LABEL}", missing_ok=True) is None:
        repo_api("labels", method="POST", body={
            "name": LABEL, "color": "8a94a6", "description": "Build a downloadable Mac preview"})
        log(f"Created the '{LABEL}' label")


# ---------------------------------------------------------------- local keys

def ask(prompt):
    if not sys.stdin.isatty():
        raise Failure(f"{prompt} Run scripts/setup-ci in a terminal.")
    return input(f"{prompt} ").strip()


def ask_secret(prompt):
    if not sys.stdin.isatty():
        raise Failure(f"{prompt} Run scripts/setup-ci in a terminal.")
    return getpass.getpass(f"{prompt} ")


def ask_path(prompt):
    text = ask(prompt)
    if not text:
        return None
    if not Path(text).expanduser().exists():
        parts = shlex.split(text)  # Terminal escapes spaces in dropped paths.
        text = parts[0] if parts else text
    return Path(text).expanduser()


def sparkle_key(config, folder):
    path = Path(os.environ.get("SPARKLE_PRIVATE_KEY_FILE") or KEYS / "sparkle" / "sparkle.key").expanduser()
    if not path.is_file():
        raise Failure(f"No Sparkle key at {path}. Restore it from your backup.")
    key = path.read_text().strip()
    probe = Path(folder) / "probe"
    probe.write_bytes(b"lipsync")
    sign_update(config, probe, key, config.public_key("release"))
    return {"SPARKLE_PRIVATE_KEY": key}


def ota_keys(wanted):
    folder = Path(os.environ.get("LIPSYNC_OTA_KEY_DIR") or KEYS / "ota")
    found = {}
    for name in wanted:
        path = folder / f"{OTA[name]}.key"
        if path.is_file():
            found[name] = path.read_text()
        elif name == "OTA_PRIVATE_KEY":
            raise Failure(f"No iPhone update key at {path}. Restore it from your backup, or pass --skip-ota.")
    if found:
        # doctor compares each local key with its committed certificate.
        env = clean_env(LIPSYNC_OTA_KEY_DIR=str(folder))
        text = run(ROOT / "scripts/ota", "doctor", capture=True, check=False, env=env).stdout
        for name in found:
            if f"ok    {OTA[name]} local key" not in text:
                raise Failure(f"The {OTA[name]} iPhone update key in {folder} doesn't match its certificate")
    return found


def check_p12(path, password, identity, folder):
    """Import the file the way CI will and confirm it holds only this identity."""
    keychain = str(Path(folder) / "check.keychain-db")
    lock = secrets.token_hex(16)
    run("security", "create-keychain", "-p", lock, keychain, capture=True)
    try:
        if run("security", "import", path, "-k", keychain, "-P", password, "-f", "pkcs12",
               capture=True, check=False).returncode:
            raise Failure("Could not open that .p12 file. Check the password.")
        listing = run("security", "find-identity", keychain, capture=True).stdout
        held = set(re.findall(r"\d+\)\s+([0-9A-F]{40})\s", listing))
        if held != {identity}:
            raise Failure("The .p12 file must hold exactly the one Developer ID identity and its private key")
    finally:
        run("security", "delete-keychain", keychain, capture=True, check=False)


def certificate(config, given, folder):
    identity, name = choose_identity(config, "developer-id")
    path, password = given, ""
    if not path:
        path, password = Path(folder) / "identity.p12", secrets.token_hex(24)
        print(f"    Exporting {name}. Allow access if macOS asks.")
        result = run("xcrun", "swift", ROOT / "scripts/ci/export-identity.swift", identity, path,
                     input=password + "\n", capture=True, check=False)
        if result.returncode or not path.is_file():
            warn("Could not export the certificate automatically.")
            print(f"    In Keychain Access → My Certificates, right-click \"{name}\", choose Export,\n"
                  "    and save it as a .p12 with a password.")
            path = ask_path("    Drop the .p12 file here:")
            if not path:
                raise Failure("A Developer ID certificate is required")
            given = path
    if given:
        path = Path(given).expanduser()
        if not path.is_file():
            raise Failure(f"No file at {path}")
        password = ask_secret("    Password of the .p12 file:")
    check_p12(path, password, identity, folder)
    return {"MACOS_CERTIFICATE_P12": base64.b64encode(path.read_bytes()).decode(),
            "MACOS_CERTIFICATE_PASSWORD": password}


def find_api_key(given):
    if given:
        return Path(given).expanduser()
    if os.environ.get("APPLE_API_KEY_PATH"):
        return Path(os.environ["APPLE_API_KEY_PATH"]).expanduser()
    for folder in (KEYS, Path.home() / "Downloads"):
        found = sorted(folder.glob("AuthKey_*.p8"))
        if len(found) == 1:
            return found[0]
        if found:
            print(f"    Several API keys are in {folder}.")
            return None
    return None


def notary_works(*credentials):
    return run("xcrun", "notarytool", "history", *credentials, capture=True, check=False).returncode == 0


def notary(config, args):
    path = None if args.apple_id else find_api_key(args.api_key)
    if not path and not args.apple_id:
        print(f"    Notarization needs an App Store Connect API team key with the Developer role:\n    {API_PAGE}")
        path = ask_path("    Drop the AuthKey_….p8 file here, or press Return to use an app-specific password:")
    if path:
        if not path.is_file():
            raise Failure(f"No file at {path}")
        print(f"    Using {path}")
        text = path.read_text()
        if "PRIVATE KEY" not in text:
            raise Failure(f"{path} is not an App Store Connect API key")
        match = re.fullmatch(r"AuthKey_([A-Z0-9]+)", path.stem)
        key_id = os.environ.get("APPLE_API_KEY_ID") or (match[1] if match else ask("    Key ID:"))
        issuer = args.issuer or os.environ.get("APPLE_API_ISSUER_ID") or ask(f"    Issuer ID (shown at {API_PAGE}):")
        if not re.fullmatch(r"[0-9a-fA-F-]{36}", issuer):
            raise Failure("The issuer ID should look like 57246542-96fe-1a63-e053-0824d011072a")
        if not notary_works("--key", path, "--key-id", key_id, "--issuer", issuer):
            raise Failure("Apple rejected that API key for notarization. Check the issuer ID and that it is a team key.")
        return dict(zip(API, (text, key_id, issuer)))
    apple_id = args.apple_id or ask("    Apple Account email:")
    print("    Create an app-specific password at https://account.apple.com")
    password = ask_secret("    App-specific password:").strip()
    if not notary_works("--apple-id", apple_id, "--password", password, "--team-id", config.get("APPLE_TEAM_ID")):
        raise Failure("Apple rejected that email and app-specific password")
    return dict(zip(APPLE_ID, (apple_id, password)))


def collect(config, args, have):
    """Everything still missing, checked before anything changes on GitHub."""
    have = set() if args.replace else have
    values = {}
    with tempfile.TemporaryDirectory() as folder:
        log("Checking signing keys")
        if "SPARKLE_PRIVATE_KEY" not in have:
            values.update(sparkle_key(config, folder))
        if not args.skip_ota:
            values.update(ota_keys([n for n in OTA if n not in have]))
        notarized = set(API) <= have or set(APPLE_ID) <= have
        if not notarized or args.api_key or args.apple_id:
            values.update(notary(config, args))
        if not set(CERT) <= have or args.p12:
            values.update(certificate(config, args.p12, folder))
    return values


# ---------------------------------------------------------------- command

def workflow_ready():
    result = gh("api", "-H", "Accept: application/vnd.github.raw",
                f"repos/{REPO}/contents/.github/workflows/release.yml?ref=main", check=False)
    return result.returncode == 0 and SWITCH in result.stdout


def current_switch():
    found = repo_api(f"actions/variables/{SWITCH}", missing_ok=True)
    return found["value"] if found else ""


def start_rehearsal():
    runs = "actions/workflows/release.yml/runs?event=workflow_dispatch&branch=main&per_page=20"
    before = {r["id"] for r in repo_api(runs)["workflow_runs"]}
    started = repo_api("actions/workflows/release.yml/dispatches", method="POST",
                       body={"ref": "main", "inputs": {"mode": "rehearse"}})
    if started.get("workflow_run_id"):
        return started["workflow_run_id"]
    for _ in range(30):
        time.sleep(2)
        new = [r["id"] for r in repo_api(runs)["workflow_runs"] if r["id"] not in before]
        if new:
            return max(new)
    raise Failure("The signed test build did not start. Automatic releases stay off. Run scripts/setup-ci again.")


def rehearse():
    """Wait for a signed test build. Raises unless it passed."""
    run_id = start_rehearsal()
    url = f"https://github.com/{REPO}/actions/runs/{run_id}"
    log("Running a signed test build. This takes about 15 minutes and publishes nothing.")
    print(f"    {url}\n    Leave this open. Automatic releases turn on when it passes.", flush=True)
    misses = 0
    while True:
        try:
            state = repo_api(f"actions/runs/{run_id}")
            misses = 0
        except Failure:
            misses += 1
            if misses > 15:
                raise
            state = {}
        if state.get("status") == "completed":
            break
        time.sleep(POLL)
    passed = False
    if state.get("conclusion") == "success":
        jobs = repo_api(f"actions/runs/{run_id}/jobs?per_page=100")["jobs"]
        passed = any(step["name"] == PASSED_STEP and step.get("conclusion") == "success"
                     for job in jobs for step in job.get("steps", []))
    if not passed:
        raise Failure(f"The signed test build did not pass ({state.get('conclusion')}): {url}\n"
                      "Automatic releases stay off. Fix the problem and run scripts/setup-ci again.")
    log("The signed test build passed")


def setup(args):
    if not shutil.which("gh"):
        raise Failure("Install the GitHub CLI first: brew install gh")
    committed = Config(environ={}, local=False)
    config = Config()
    team = committed.get("LIPSYNC_PHONE_TEAM_ID")
    if config.get("APPLE_TEAM_ID", team) != team:
        raise Failure(f"APPLE_TEAM_ID is {config.get('APPLE_TEAM_ID')}, but releases are signed by {team}")
    config["APPLE_TEAM_ID"] = team
    config["SPARKLE_PUBLIC_KEY"] = committed.public_key("release")

    _, people = check_access(releasers(committed))
    if not workflow_ready():
        raise Failure("The automatic release workflow is not on main yet. Merge it first.")
    have = stored_secrets()
    values = collect(config, args, have)
    switch = current_switch()
    # New Mac signing secrets must pass a rehearsal before releases use them.
    proven = switch in ("on", "paused") and not set(values) - set(OTA)

    protect(people)
    limit_environment()
    create_label()
    if not proven:
        set_variable(SWITCH, "pending")
    log("Uploading secrets" if values else "All secrets are already stored")
    for name, value in values.items():
        store_secret(name, value)
    # The build prefers an API key, so drop the other kind when switching.
    for new, old in ((API, APPLE_ID), (APPLE_ID, API)):
        if new[0] in values:
            for name in sorted(set(old) & have):
                gh("secret", "delete", name, "-R", REPO, "--env", ENVIRONMENT)
    remove_stray_secrets()
    set_variable("APPLE_TEAM_ID", team)
    gh("workflow", "enable", "release.yml", "-R", REPO, check=False)
    gh("workflow", "enable", "ota.yml", "-R", REPO, check=False)
    if not proven:
        rehearse()
        set_variable(SWITCH, "on")
    elif switch == "paused":
        log("Automatic releases are still paused")
        print(f"    To resume: gh variable set {SWITCH} -R {REPO} --body on")
        return
    log("Automatic releases are on")
    print(f"    To pause: gh variable set {SWITCH} -R {REPO} --body paused")


def main(argv=None):
    parser = argparse.ArgumentParser(prog="scripts/setup-ci", description=__doc__.split("\n\n")[0])
    parser.add_argument("--api-key", metavar="PATH", help="App Store Connect AuthKey_….p8 (default: look in ~/Downloads)")
    parser.add_argument("--issuer", metavar="ID", help="issuer ID of that key")
    parser.add_argument("--apple-id", metavar="EMAIL", help="notarize with an app-specific password instead")
    parser.add_argument("--p12", metavar="PATH", help="an exported Developer ID certificate")
    parser.add_argument("--skip-ota", action="store_true", help="leave iPhone updates local")
    parser.add_argument("--replace", action="store_true", help="upload every secret again")
    args = parser.parse_args(argv)
    try:
        setup(args)
    except (Failure, OSError, subprocess.TimeoutExpired) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    except (KeyboardInterrupt, EOFError):
        print("\nStopped. Run scripts/setup-ci again to finish.", file=sys.stderr)
        return 130
    return 0


if __name__ == "__main__":
    sys.exit(main())
