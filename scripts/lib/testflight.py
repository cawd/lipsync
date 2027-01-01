#!/usr/bin/env python3
"""Archive the public iPhone app and upload it to App Store Connect for TestFlight.

Run through scripts/testflight. See docs/releasing.md.
"""

import argparse
import base64
import binascii
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lipsync_build import (REPO, ROOT, Config, Failure, clean_env, default_build, log, output,  # noqa: E402
                           parse_version, read_env_file, read_plist, remove, run, warn, write_plist)

OUT = ROOT / ".build" / "phone" / "release"
ARCHIVE = OUT / "LipSync.xcarchive"
COMMIT_FILE = "LipSyncCommit"
# What the native core and its statically linked libraries use.
PRIVACY_CATEGORIES = ("UserDefaults", "SystemBootTime", "FileTimestamp", "DiskSpace")
# The OroSense model's license is unclear, so no model ships in the app.
FORBIDDEN_SUFFIXES = (".mlmodel", ".mlmodelc", ".mlpackage")
# Frameworks Apple requires to carry their own privacy manifest (ITMS-91061).
MANIFEST_FRAMEWORKS = ("SDWebImage", "Lottie", "ReachabilitySwift")


def team_id(config, root=ROOT):
    """The committed team. One Apple login can belong to several teams, so never guess."""
    team = read_env_file(Path(root) / "Config" / "release.env").get("LIPSYNC_PHONE_TEAM_ID", "")
    if not re.fullmatch(r"[A-Z0-9]{10}", team):
        raise Failure("Set LIPSYNC_PHONE_TEAM_ID in Config/release.env to a ten-character Apple team ID")
    for name, other in (("LIPSYNC_PHONE_TEAM_ID", config.get("LIPSYNC_PHONE_TEAM_ID")),
                        ("APPLE_TEAM_ID", config.get("APPLE_TEAM_ID")),
                        ("DEVELOPMENT_TEAM in Config/Local.xcconfig", config.xcconfig.get("DEVELOPMENT_TEAM", ""))):
        if other and other != team:
            raise Failure(f"{name} is {other}, but Config/release.env pins the iPhone app to team {team}")
    return team


def bundle_id(config):
    return config.bundle_id("release").replace(".lipsync.viewer", ".lipsync.capture")


def parse_build(text):
    if not re.fullmatch(r"[1-9]\d{0,17}", text or ""):
        raise Failure(f"Build number must be a positive integer, got {text!r}")
    return text


def source_commit(root=ROOT):
    """The checked-out commit, or "" when there are local changes."""
    if output("git", "-C", root, "status", "--porcelain"):
        return ""
    return output("git", "-C", root, "rev-parse", "HEAD")


def check_source(commit, any_branch, root=ROOT):
    if not re.fullmatch(r"[0-9a-f]{40,64}", commit):
        raise Failure("Uploads need a build of a clean checkout. Commit or stash local changes and rebuild.")
    if any_branch:
        return
    run("git", "-C", root, "fetch", "--quiet", "origin", "+refs/heads/main:refs/remotes/origin/main", capture=True)
    if run("git", "-C", root, "merge-base", "--is-ancestor", commit, "refs/remotes/origin/main",
           capture=True, check=False).returncode:
        raise Failure("Public builds come from origin/main. Pass --allow-branch to upload from another branch.")


def credentials(config, folder, env=None):
    """xcodebuild flags for an App Store Connect API key, or none to use Xcode's account."""
    env = os.environ if env is None else env
    path = env.get("APPLE_API_KEY_PATH") or config.get("APPLE_API_KEY_PATH")
    inline = env.get("APPLE_API_KEY_P8", "")
    key_id = env.get("APPLE_API_KEY_ID") or config.get("APPLE_API_KEY_ID")
    issuer = env.get("APPLE_API_ISSUER_ID") or config.get("APPLE_API_ISSUER_ID")
    if not (path or inline or key_id or issuer):
        return []
    if not ((path or inline) and key_id and issuer):
        raise Failure("An API key needs APPLE_API_KEY_PATH (or APPLE_API_KEY_P8), "
                      "APPLE_API_KEY_ID and APPLE_API_ISSUER_ID")
    if path:
        path = Path(path).expanduser().resolve()
        if not path.is_file():
            raise Failure(f"No API key at {path}")
    else:
        try:
            data = inline.encode() if "BEGIN" in inline else base64.b64decode(inline, validate=True)
        except (binascii.Error, ValueError):
            raise Failure("APPLE_API_KEY_P8 is neither a .p8 key nor base64") from None
        path = Path(folder) / f"AuthKey_{key_id}.p8"
        with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as stream:
            stream.write(data)
    return ["-authenticationKeyPath", str(path), "-authenticationKeyID", key_id,
            "-authenticationKeyIssuerID", issuer]


def updates_mode(without_updates, dry_run, root=ROOT):
    if without_updates:
        return "off"
    if (Path(root) / "Mobile/certs/release.crt").is_file():
        return "require"
    if dry_run:
        warn("Mobile/certs/release.crt is missing, so this dry run has over-the-air updates off")
        return "off"
    raise Failure("Mobile/certs/release.crt is missing and this build could never receive over-the-air "
                  "updates. Run scripts/ota keygen (docs/ota.md), or pass --without-updates.")


def build_env(team, version, build, updates, auth):
    env = {k: v for k, v in clean_env().items()
           if not k.startswith(("EXPO_PUBLIC_", "LIPSYNC_OTA", "OTA_", "APPLE_API_"))}
    env.update(LIPSYNC_CHANNEL="release", LIPSYNC_VERSION=version, LIPSYNC_BUILD=build, LIPSYNC_OTA=updates,
               APPLE_TEAM_ID=team, EXPO_NO_DOTENV="1", EXPO_NO_TELEMETRY="1")
    if auth:
        env.update(APPLE_API_KEY_PATH=auth[1], APPLE_API_KEY_ID=auth[3], APPLE_API_ISSUER_ID=auth[5])
    return env


def find_app(folder):
    apps = sorted(Path(folder).glob("*.app"))
    if len(apps) != 1:
        raise Failure(f"Expected one app in {folder}, found {len(apps)}")
    return apps[0]


def problems(app, bundle, version, build, updates):
    """Everything that would make this app unfit to upload."""
    app = Path(app)
    found = []
    info = read_plist(app / "Info.plist")
    expected = {"CFBundleIdentifier": bundle, "CFBundleShortVersionString": version, "CFBundleVersion": build,
                "LipSyncChannel": "release", "NSBonjourServices": ["_lipsync._tcp"], "UIDeviceFamily": [1]}
    for key, value in expected.items():
        if info.get(key) != value:
            found.append(f"{key} is {info.get(key)!r}, expected {value!r}")
    if info.get("ITSAppUsesNonExemptEncryption") is not False:
        found.append("ITSAppUsesNonExemptEncryption must be false")
    for key in ("NSCameraUsageDescription", "NSLocalNetworkUsageDescription"):
        if not info.get(key):
            found.append(f"{key} is missing")
    if info.get("NSAppTransportSecurity", {}).get("NSAllowsArbitraryLoads"):
        found.append("NSAllowsArbitraryLoads is on")
    if not info.get("CFBundleIcons", {}).get("CFBundlePrimaryIcon"):
        found.append("The app icon is missing")
    if not (app / "main.jsbundle").is_file():
        found.append("The JavaScript bundle is missing")
    for path in app.rglob("*"):
        if path.suffix in FORBIDDEN_SUFFIXES:
            found.append(f"{path.name} must not ship")

    for name in MANIFEST_FRAMEWORKS:
        framework = app / "Frameworks" / f"{name}.framework"
        if framework.is_dir() and not any(framework.rglob("PrivacyInfo.xcprivacy")):
            found.append(f"{framework.name} has no privacy manifest")

    manifest = app / "PrivacyInfo.xcprivacy"
    if not manifest.is_file():
        found.append("PrivacyInfo.xcprivacy is missing")
    else:
        privacy = read_plist(manifest)
        if privacy.get("NSPrivacyTracking") is not False:
            found.append("NSPrivacyTracking must be false")
        declared = {a.get("NSPrivacyAccessedAPIType") for a in privacy.get("NSPrivacyAccessedAPITypes", [])
                    if a.get("NSPrivacyAccessedAPITypeReasons")}
        for category in PRIVACY_CATEGORIES:
            if f"NSPrivacyAccessedAPICategory{category}" not in declared:
                found.append(f"PrivacyInfo.xcprivacy gives no reason for {category}")

    expo = read_plist(app / "Expo.plist") if (app / "Expo.plist").is_file() else {}
    enabled = bool(expo.get("EXUpdatesEnabled"))
    if updates == "off" and enabled:
        found.append("Over-the-air updates are on")
    if updates == "require":
        runtime = expo.get("EXUpdatesRuntimeVersion", "")
        feed = f"https://github.com/{REPO}/releases/download/ota-release/manifest-{runtime}.multipart"
        if not enabled:
            found.append("Over-the-air updates are off")
        elif not re.fullmatch(r"release-\d+", runtime) or expo.get("EXUpdatesURL") != feed:
            found.append(f"Unexpected update feed {expo.get('EXUpdatesURL')!r}")
        elif "BEGIN CERTIFICATE" not in expo.get("EXUpdatesCodeSigningCertificate", ""):
            found.append("The update signing certificate is missing")
    return found


def signature_problems(details, entitlements, team, bundle, distribution=False):
    found = []
    signed = re.search(r"^TeamIdentifier=(.+)$", details, re.M)
    if not signed or signed[1] != team:
        found.append(f"Signed by team {signed[1] if signed else 'none'}, expected {team}")
    if entitlements.get("application-identifier") != f"{team}.{bundle}":
        found.append(f"Entitlements are for {entitlements.get('application-identifier')!r}")
    if distribution:
        if not re.search(r"^Authority=(Apple|iPhone) Distribution:", details, re.M):
            found.append("Not signed with a distribution certificate")
        if entitlements.get("get-task-allow") or not entitlements.get("beta-reports-active"):
            found.append("Not signed for App Store Connect")
    return found


def check_signature(app, team, bundle, distribution=False):
    run("codesign", "--verify", "--deep", "--strict", app, capture=True)
    details = run("codesign", "-dvv", app, capture=True).stderr
    raw = run("codesign", "-d", "--entitlements", "-", "--xml", app, capture=True).stdout
    entitlements = plistlib.loads(raw.encode()) if raw.strip() else {}
    return signature_problems(details, entitlements, team, bundle, distribution)


def ensure(found, what):
    if found:
        raise Failure(f"{what} is not fit for TestFlight:\n" + "\n".join(f"- {p}" for p in found))


def export_options(team, upload, internal_only=False):
    options = {"method": "app-store-connect", "destination": "upload" if upload else "export",
               "teamID": team, "signingStyle": "automatic", "uploadSymbols": True,
               # Keep the build number that was checked.
               "manageAppVersionAndBuildNumber": False}
    if internal_only:
        options["testFlightInternalTestingOnly"] = True
    return options


def export(archive, dest, options, auth, bundle):
    remove(dest)
    dest.mkdir(parents=True)
    plist = dest / "ExportOptions.plist"
    write_plist(plist, options)
    result = run("xcodebuild", "-exportArchive", "-archivePath", archive, "-exportPath", dest / "out",
                 "-exportOptionsPlist", plist, "-allowProvisioningUpdates", *auth, capture=True, check=False)
    text = result.stdout + result.stderr
    (dest / "export.log").write_text(text)
    if result.returncode:
        hint = ""
        if re.search(r"app record|No suitable application|application records", text, re.I):
            hint = f"\nCreate the app record for {bundle} in App Store Connect first."
        errors = "\n".join(line for line in text.splitlines() if "error" in line.lower()) or text.strip()
        raise Failure(f"xcodebuild -exportArchive failed (log: {dest / 'export.log'}):\n{errors}{hint}")
    return dest / "out"


def keep(archive, version, build):
    """Keep each uploaded archive, with its symbols, for crash reports."""
    kept = OUT / "archives" / f"LipSync-{version}-{build}.xcarchive"
    kept.parent.mkdir(parents=True, exist_ok=True)
    remove(kept)
    shutil.move(str(archive), str(kept))
    return kept


def main(argv=None):
    parser = argparse.ArgumentParser(prog="scripts/testflight", description=__doc__.split("\n")[0])
    parser.add_argument("--version", help="marketing version X.Y.Z (default: LIPSYNC_VERSION)")
    parser.add_argument("--build", help="build number (default: current Unix time)")
    parser.add_argument("--dry-run", action="store_true", help="export a signed .ipa without uploading")
    parser.add_argument("--internal-only", action="store_true",
                        help="limit the build to internal testers; allows branches other than main")
    parser.add_argument("--allow-branch", action="store_true", help="allow a commit that isn't on origin/main")
    parser.add_argument("--without-updates", action="store_true",
                        help="ship a build that can never receive over-the-air updates")
    parser.add_argument("--archive", type=Path, help="use an existing archive instead of building one")
    args = parser.parse_args(argv)
    try:
        config = Config()
        team, bundle = team_id(config), bundle_id(config)
        updates = updates_mode(args.without_updates, args.dry_run)
        if args.archive:
            record = args.archive.resolve() / COMMIT_FILE
            commit = record.read_text().strip() if record.is_file() else ""
        else:
            commit = source_commit()
        if not args.dry_run:
            check_source(commit, args.internal_only or args.allow_branch)
        with tempfile.TemporaryDirectory() as temp:
            auth = credentials(config, temp)
            if args.archive:
                archive = args.archive.resolve()
                info = read_plist(find_app(archive / "Products/Applications") / "Info.plist")
                version = parse_version(args.version or info.get("CFBundleShortVersionString"))
                build = parse_build(args.build or info.get("CFBundleVersion"))
            else:
                version = parse_version(args.version or config.get("LIPSYNC_VERSION", "1.0.0"))
                build = parse_build(args.build or default_build())
                log(f"Archiving {bundle} {version} ({build}) for team {team}")
                OUT.mkdir(parents=True, exist_ok=True)
                logfile = OUT / "archive.log"
                with open(logfile, "w") as stream:
                    result = subprocess.run([str(ROOT / "scripts/phone"), "--release", "--archive"],
                                            env=build_env(team, version, build, updates, auth),
                                            stdout=stream, stderr=subprocess.STDOUT, check=False)
                if result.returncode:
                    tail = "\n".join(logfile.read_text(errors="replace").splitlines()[-30:])
                    raise Failure(f"Archiving failed (log: {logfile}):\n{tail}")
                archive = ARCHIVE
                (archive / COMMIT_FILE).write_text(commit + "\n")

            app = find_app(archive / "Products/Applications")
            ensure(problems(app, bundle, version, build, updates)
                   + check_signature(app, team, bundle), "The archive")

            if args.dry_run:
                log("Exporting a distribution build")
                exported = export(archive, OUT / "export", export_options(team, False), auth, bundle)
                ipas = list(exported.glob("*.ipa"))
                if len(ipas) != 1:
                    raise Failure(f"Expected one .ipa in {exported}")
                unpacked = Path(temp) / "ipa"
                run("ditto", "-x", "-k", ipas[0], unpacked)
                shipped = find_app(unpacked / "Payload")
                ensure(problems(shipped, bundle, version, build, updates)
                       + check_signature(shipped, team, bundle, distribution=True), "The exported app")
                log(f"Dry run finished. No build was uploaded. {ipas[0]}")
                return 0

            log(f"Uploading {version} ({build}) to App Store Connect")
            export(archive, OUT / "upload", export_options(team, True, args.internal_only), auth, bundle)
        if not args.archive:
            archive = keep(archive, version, build)
        log(f"Uploaded {version} ({build}). It appears in TestFlight after processing. Archive: {archive}")
    except (Failure, OSError, subprocess.TimeoutExpired) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130
    return 0


if __name__ == "__main__":
    sys.exit(main())
