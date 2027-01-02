#!/usr/bin/env python3
"""Build, sign, notarize and package the LipSync Mac app.

Run through scripts/lab or scripts/release. Uses only the standard library
and runs on the Python 3.9 that ships with Xcode.
"""

import argparse
import base64
import binascii
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from email.utils import format_datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
from urllib.parse import quote, urlsplit
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
BUILD = Path(os.environ.get("LIPSYNC_BUILD_DIR") or ROOT / ".build" / "lipsync").resolve()
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
CHANNELS = {"lab": "LipSync Lab", "release": "LipSync"}
REPO = "cawd/lipsync"  # Hosts downloads and update feeds. Installed apps depend on it.
# Never compiled into a public build.
FORBIDDEN_RELEASE_FLAGS = ("LIPSYNC_CLIP_PREVIEW", "LIPSYNC_MESH_PHONE", "LIPSYNC_LOOPBACK_TEST")
SECRET_ENV = ("SPARKLE_PRIVATE_KEY", "SPARKLE_LAB_PRIVATE_KEY", "APPLE_APP_PASSWORD",
              "APPLE_API_KEY_P8", "MACOS_CERTIFICATE_P12", "MACOS_CERTIFICATE_PASSWORD",
              "GH_TOKEN", "GITHUB_TOKEN")


class Failure(Exception):
    pass


def log(message):
    print(f"==> {message}", flush=True)


def warn(message):
    prefix = "::warning::" if os.environ.get("GITHUB_ACTIONS") else "warning: "
    print(prefix + message, file=sys.stderr, flush=True)


def clean_env(**extra):
    env = {k: v for k, v in os.environ.items() if k not in SECRET_ENV}
    env.update(extra)
    return env


def run(*cmd, capture=False, check=True, env=None, **kwargs):
    cmd = [str(c) for c in cmd]
    result = subprocess.run(cmd, env=env or clean_env(), text=True, check=False,
                            stdout=subprocess.PIPE if capture else None,
                            stderr=subprocess.PIPE if capture else None, **kwargs)
    if check and result.returncode:
        detail = f"\n{(result.stdout or '') + (result.stderr or '')}".rstrip() if capture else ""
        raise Failure(f"{Path(cmd[0]).name} failed with exit code {result.returncode}{detail}")
    return result


def output(*cmd, **kwargs):
    return run(*cmd, capture=True, **kwargs).stdout.strip()


def remove(path):
    path = Path(path)
    if path.is_symlink() or path.is_file():
        path.unlink()
    elif path.exists():
        shutil.rmtree(path)


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


# ---------------------------------------------------------------- settings

def read_env_file(path):
    values = {}
    if not Path(path).is_file():
        return values
    for number, line in enumerate(Path(path).read_text().splitlines(), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        match = re.fullmatch(r"([A-Z][A-Z0-9_]*)=(.*)", line)
        if not match:
            raise Failure(f"{path}:{number}: expected KEY=value")
        values[match[1]] = match[2].strip().strip("\"'")
    return values


def read_xcconfig(path):
    values = {}
    if Path(path).is_file():
        for line in Path(path).read_text().splitlines():
            match = re.match(r"\s*([A-Z_]+)\s*=\s*(.*?)\s*$", line.split("//")[0])
            if match:
                values[match[1]] = match[2]
    return values


class Config(dict):
    """Environment, then Config/release.local.env, then Config/release.env."""

    def __init__(self, root=ROOT, environ=None, local=True):
        super().__init__(read_env_file(Path(root) / "Config" / "release.env"))
        self.explicit = {}
        if local:
            self.explicit.update({k: v for k, v in read_env_file(
                Path(root) / "Config" / "release.local.env").items() if v})
        environ = os.environ if environ is None else environ
        for key in list(self) + ["LIPSYNC_SIGN_IDENTITY", "LIPSYNC_KEYCHAIN", "APPLE_TEAM_ID",
                                 "LIPSYNC_NOTARY_PROFILE"]:
            if environ.get(key):
                self.explicit[key] = environ[key]
        self.update(self.explicit)
        self.xcconfig = read_xcconfig(Path(root) / "Config" / "Local.xcconfig")

    def get(self, key, default=""):
        return super().get(key) or default

    @property
    def repo(self):
        return REPO

    @property
    def lab_tag(self):
        tag = self.get("LIPSYNC_LAB_TAG", "lab")
        if not re.fullmatch(r"[\w.-]+", tag):
            raise Failure(f"Invalid LIPSYNC_LAB_TAG {tag!r}")
        return tag

    def bundle_id(self, channel):
        prefix = self.explicit.get("LIPSYNC_BUNDLE_ID_PREFIX")
        if not prefix and channel == "lab":
            prefix = self.xcconfig.get("BUNDLE_ID_PREFIX")
        prefix = prefix or self.get("LIPSYNC_BUNDLE_ID_PREFIX")
        if not re.fullmatch(r"[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+", prefix):
            raise Failure(f"Invalid LIPSYNC_BUNDLE_ID_PREFIX {prefix!r}")
        return f"{prefix}.lipsync.viewer" + (".lab" if channel == "lab" else "")

    def tag(self, channel, version):
        return self.lab_tag if channel == "lab" else f"v{version}"

    def download_base(self, channel, version):
        return f"https://github.com/{self.repo}/releases/download/{self.tag(channel, version)}"

    def feed_url(self, channel):
        override = self.get(f"LIPSYNC_{channel.upper()}_FEED_URL")
        if override:
            check_url(override, allow_local=channel == "lab")
            return override
        if channel == "lab":
            return f"https://github.com/{self.repo}/releases/download/{self.lab_tag}/appcast.xml"
        return f"https://github.com/{self.repo}/releases/latest/download/appcast.xml"

    def app_store_url(self, channel):
        # Channels can't pair with each other, so lab never falls back.
        name = "LIPSYNC_LAB_APP_STORE_URL" if channel == "lab" else "LIPSYNC_APP_STORE_URL"
        url = self.get(name)
        if url and (len(url.encode()) > 512 or not re.fullmatch(
                r"https://(apps\.apple\.com/[\w./%-]*id\d+(\?[\w=&%.-]*)?|testflight\.apple\.com/join/[A-Za-z0-9]+)",
                url, re.ASCII)):
            raise Failure(f"{name} must be an App Store or TestFlight link, got {url!r}")
        return url

    def public_key(self, channel):
        key = (self.get("SPARKLE_LAB_PUBLIC_KEY") if channel == "lab" else "") or self.get("SPARKLE_PUBLIC_KEY")
        if key:
            check_base64(key, 32, "Sparkle public key")
        return key


def check_url(url, allow_local=False):
    parts = urlsplit(url)
    local = allow_local and parts.scheme == "http" and parts.hostname in ("localhost", "127.0.0.1")
    if not parts.hostname or not (parts.scheme == "https" or local):
        raise Failure(f"Expected an https URL, got {url!r}")


def check_base64(value, size, what):
    try:
        raw = base64.b64decode(value, validate=True)
    except (binascii.Error, ValueError):
        raw = b""
    if len(raw) != size:
        raise Failure(f"{what} must be {size} base64-encoded bytes")


def parse_version(text):
    match = re.fullmatch(r"v?((0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*))", text or "")
    if not match:
        raise Failure(f"Version must look like 1.2.3 or v1.2.3, got {text!r}")
    return match[1]


def default_version(config):
    tags = run("git", "-C", ROOT, "tag", "--merged", "HEAD", "--list", "v*", "--sort=-v:refname",
               capture=True, check=False).stdout.split()
    for tag in tags:
        if re.fullmatch(r"v\d+\.\d+\.\d+", tag):
            return parse_version(tag)
    return parse_version(config.get("LIPSYNC_VERSION", "1.0.0"))


def default_build():
    # Seconds since 1970 only grow, across local and CI builds alike.
    return str(int(time.time()))


# ---------------------------------------------------------------- Info.plist

def stamp(info, channel, bundle_id, version, build, feed="", key="", commit="", dev_models="", app_store=""):
    info = dict(info)
    name = CHANNELS[channel]
    info.update(CFBundleIdentifier=bundle_id, CFBundleName=name, CFBundleDisplayName=name,
                CFBundleShortVersionString=version, CFBundleVersion=build, LipSyncChannel=channel)
    for stale in ("SUFeedURL", "SUPublicEDKey", "LipSyncDevModels", "LipSyncCommit", "LipSyncAppStoreURL"):
        info.pop(stale, None)
    if feed and key:
        info.update(SUFeedURL=feed, SUPublicEDKey=key)
    if commit:
        info["LipSyncCommit"] = commit
    if app_store:
        info["LipSyncAppStoreURL"] = app_store
    if channel == "release":
        # A static clip link switches first-time setup to the legacy USB path.
        info.pop("LipSyncClipURL", None)
    elif dev_models:
        info["LipSyncDevModels"] = dev_models
    return info


def read_plist(path):
    with open(path, "rb") as stream:
        return plistlib.load(stream)


def write_plist(path, value):
    with open(path, "wb") as stream:
        plistlib.dump(value, stream)


# ---------------------------------------------------------------- Xcode

def check_flags(channel, flags):
    if channel == "release":
        for flag in FORBIDDEN_RELEASE_FLAGS:
            if flag in flags:
                raise Failure(f"{flag} is for development only and cannot go into a public release")
        if os.environ.get("LIPSYNC_CLIP_URL"):
            raise Failure("LIPSYNC_CLIP_URL must stay unset for public releases")


def xcode_build(configuration, flags):
    derived = BUILD / "xcode"
    log_path = BUILD / "xcodebuild.log"
    cmd = ["xcodebuild", "-project", ROOT / "LipSync.xcodeproj", "-scheme", "LipSync Mac",
           "-configuration", configuration, "-destination", "platform=macOS,arch=arm64",
           "-derivedDataPath", derived, "ARCHS=arm64", "ONLY_ACTIVE_ARCH=YES",
           "CODE_SIGNING_ALLOWED=NO", "CODE_SIGN_IDENTITY=-", "DEVELOPMENT_TEAM=",
           "COMPILER_INDEX_STORE_ENABLE=NO"]
    if flags:
        cmd.append("SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) " + " ".join(flags))
    if (ROOT / "LipSync.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved").exists():
        cmd.insert(1, "-onlyUsePackageVersionsFromResolvedFile")
    log(f"Compiling LipSync Mac ({configuration})")
    with open(log_path, "w") as stream:
        result = subprocess.run([str(c) for c in cmd] + ["build"], stdout=stream,
                                stderr=subprocess.STDOUT, env=clean_env(), check=False)
    if result.returncode:
        lines = log_path.read_text(errors="replace").splitlines()
        errors = [line for line in lines if "error:" in line] or lines[-40:]
        raise Failure("xcodebuild failed:\n" + "\n".join(errors[:40]) + f"\nFull log: {log_path}")
    return derived / "Build" / "Products" / configuration / "LipSync.app"


# ---------------------------------------------------------------- engine

PRUNE = ["BUILD", "include", "share", "lib/pkgconfig", "lib/itcl*", "lib/tcl*", "lib/tk*",
         "lib/thread*", "lib/libtcl*", "lib/libtk*", "lib/libpython*",
         "lib/python3.*/EXTERNALLY-MANAGED", "lib/python3.*/config-*", "lib/python3.*/ensurepip",
         "lib/python3.*/idlelib", "lib/python3.*/tkinter", "lib/python3.*/turtledemo",
         "lib/python3.*/lib2to3", "lib/python3.*/test",
         "lib/python3.*/lib-dynload/_tkinter*",
         "lib/python3.*/site-packages/pip", "lib/python3.*/site-packages/pip-*",
         "lib/python3.*/site-packages/numpy/*/tests", "lib/python3.*/site-packages/numpy/tests",
         "lib/python3.*/site-packages/numpy/_core/include",
         "lib/python3.*/site-packages/mlx/lib/cmake", "lib/python3.*/site-packages/mlx/share"]


def need(tool, hint):
    if not shutil.which(tool):
        raise Failure(f"{tool} is required. {hint}")


def build_runtime(config):
    """A relocatable CPython with the locked runtime dependencies, cached."""
    need("uv", "Install it from https://docs.astral.sh/uv/")
    version, minos = config.get("LIPSYNC_PYTHON_VERSION"), config.get("LIPSYNC_MIN_MACOS")
    key = hashlib.sha256(b"\0".join([
        version.encode(), minos.encode(), (ROOT / "Engine/uv.lock").read_bytes(),
        (ROOT / "Engine/pyproject.toml").read_bytes(), repr(PRUNE).encode(), b"1"])).hexdigest()[:16]
    cache = BUILD / "cache"
    runtime = cache / f"python-{key}"
    if runtime.is_dir():
        return runtime
    cache.mkdir(parents=True, exist_ok=True)
    for old in cache.glob("python-*"):
        remove(old)
    log(f"Assembling Python {version} runtime")
    env = clean_env(MACOSX_DEPLOYMENT_TARGET=minos)
    for name in ("VIRTUAL_ENV", "UV_PROJECT_ENVIRONMENT", "PYTHONPATH", "PYTHONHOME"):
        env.pop(name, None)
    request = f"cpython-{version}-macos-aarch64-none"
    run("uv", "python", "install", "--no-bin", request, env=env, capture=True)
    found = Path(output("uv", "python", "find", "--managed-python", "--no-project", request, env=env))
    source = found.resolve().parents[1]
    with tempfile.TemporaryDirectory(dir=cache) as temp:
        stage = Path(temp) / "python"
        shutil.copytree(source, stage, symlinks=True,
                        ignore=shutil.ignore_patterns("__pycache__"))
        minor = ".".join(version.split(".")[:2])
        python = stage / "bin" / f"python{minor}"
        requirements = Path(temp) / "requirements.txt"
        run("uv", "export", "--project", ROOT / "Engine", "--frozen", "--no-default-groups",
            "--no-emit-project", "--no-header", "--quiet", "-o", requirements, env=env)
        # The explicit platform makes uv honor MACOSX_DEPLOYMENT_TARGET when picking wheels.
        run("uv", "pip", "install", "--quiet", "--python", python, "--python-platform",
            "aarch64-apple-darwin", "--break-system-packages", "--require-hashes",
            "--only-binary", ":all:", "--link-mode", "clone", "--no-config", "-r", requirements, env=env)
        for pattern in PRUNE:
            for path in stage.glob(pattern):
                remove(path)
        for path in (stage / "bin").iterdir():
            if path != python:
                remove(path)
        (stage / "bin" / "python").symlink_to(python.name)
        (stage / "bin" / "python3").symlink_to(python.name)
        # Hash-based bytecode stays valid however the files are copied.
        run(python, "-I", "-m", "compileall", "-q", "-f", "-j", "0", "--invalidation-mode",
            "unchecked-hash", "-s", stage, "-p", "/Engine/.venv", stage / "lib",
            env=env, capture=True, check=False)
        stage.rename(runtime)
    return runtime


def engine_files(root=ROOT):
    """Tracked and new engine sources. Ignored folders such as models stay out."""
    listing = output("git", "-C", root, "ls-files", "-z", "--cached", "--others",
                     "--exclude-standard", "--", "Engine")
    files = []
    for name in sorted(set(filter(None, listing.split("\0")))):
        relative = Path(name).relative_to("Engine")
        if (relative.name.startswith("test_") or relative.name in ("conftest.py", "pyproject.toml", "uv.lock")
                or relative.suffix == ".md" or any(p.startswith(".") for p in relative.parts)
                or relative.parts[0] in ("models", "runs", "tests")):
            continue
        if (Path(root) / name).is_file():
            files.append(relative)
    return files


def embed_engine(config, app):
    runtime = build_runtime(config)
    target = app / "Contents/Resources/Engine"
    remove(target)
    target.mkdir(parents=True)
    log("Embedding the engine")
    run("cp", "-cR", runtime, target / ".venv")
    for relative in engine_files():
        (target / relative).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / "Engine" / relative, target / relative)
    run(target / ".venv/bin/python", "-I", "-m", "compileall", "-q", "--invalidation-mode",
        "unchecked-hash", "-x", r"/\.venv/", "-s", target, "-p", "/Engine", target, capture=True)


SMOKE = r"""
import importlib, sys
sys.path.insert(0, sys.argv[1])
import numpy, safetensors, tokenizers
import os
import runner, confidence, corrections, timing
if os.path.exists(os.path.join(sys.argv[1], "install.py")):
    importlib.import_module("install")
import mlx.core as mx
for name in ("visual", "plain", "rerank"):
    importlib.import_module(name)
if not mx.metal.is_available():
    raise SystemExit("Metal is unavailable")
value = mx.compile(lambda x: (x * 2 + 1).sum())(mx.ones((64, 64)))
assert value.item() == 64 * 64 * 3, value
print("MLX", mx.__version__, "ok")
"""


def smoke_test(app):
    engine = app / "Contents/Resources/Engine"
    python = engine / ".venv/bin/python"
    log("Checking the bundled engine")
    with tempfile.TemporaryDirectory() as home:
        env = {"HOME": home, "TMPDIR": home, "PATH": "/usr/bin:/bin", "HF_HUB_OFFLINE": "1",
               "TRANSFORMERS_OFFLINE": "1", "TOKENIZERS_PARALLELISM": "false"}
        base = [python, "-B", "-E", "-s", "-u"]
        result = run(*base, "-c", SMOKE, engine, capture=True, check=False,
                     env=env, cwd=engine, timeout=300)
        if result.returncode:
            raise Failure("Bundled engine check failed:\n" + result.stdout + result.stderr)
        reply = output(*base, engine / "runner.py", "--memory-only", "--corrections",
                       Path(home) / "c.json", input='{"memory": "list"}\n', env=env, cwd=engine, timeout=120)
        if not json.loads(reply.splitlines()[0]).get("ready"):
            raise Failure(f"Bundled runner did not start: {reply}")


# ---------------------------------------------------------------- signing

def macho_type(path):
    """Return the Mach-O file type, or None for other files."""
    try:
        with open(path, "rb") as stream:
            head = stream.read(32)
            if len(head) < 16:
                return None
            magic = head[:4]
            if magic == b"\xca\xfe\xba\xbe":
                count = struct.unpack(">I", head[4:8])[0]
                if not 0 < count < 20:  # Java class files share this magic.
                    return None
                stream.seek(struct.unpack(">I", head[16:20])[0])
                head = stream.read(16)
                magic = head[:4]
            if magic in (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe"):
                return struct.unpack("<I", head[12:16])[0]
    except OSError:
        pass
    return None


MH_EXECUTE, MH_DYLIB, MH_BUNDLE = 2, 6, 8
BUNDLE_SUFFIXES = (".app", ".xpc", ".appex", ".framework", ".bundle")


def bundle_executable(bundle):
    if bundle.suffix == ".framework":
        current = bundle / "Versions/Current"
        base = current.resolve() if current.exists() else bundle
        plist = base / "Resources/Info.plist"
        name = read_plist(plist).get("CFBundleExecutable", bundle.stem) if plist.exists() else bundle.stem
        return (base / name).resolve()
    plist = bundle / "Contents/Info.plist"
    if plist.exists():
        name = read_plist(plist).get("CFBundleExecutable")
        return (bundle / "Contents/MacOS" / name).resolve() if name else None
    return None


def signing_plan(app):
    """Loose binaries first, then nested bundles from the inside out."""
    app = Path(app).resolve()
    binaries, bundles = [], []
    for folder, dirs, files in os.walk(app):
        folder = Path(folder)
        for name in dirs:
            path = folder / name
            if name.endswith(BUNDLE_SUFFIXES) and not path.is_symlink() and bundle_executable(path):
                bundles.append(path)
        for name in files:
            path = folder / name
            if not path.is_symlink() and macho_type(path) in (MH_EXECUTE, MH_DYLIB, MH_BUNDLE):
                binaries.append(path)
    owned = {bundle_executable(b) for b in bundles + [app]}
    binaries = [b for b in binaries if b not in owned]
    bundles.sort(key=lambda b: len(b.parts), reverse=True)
    return binaries, bundles


def identities(keychain=""):
    text = output("security", "find-identity", "-v", "-p", "codesigning", *([keychain] if keychain else []))
    return re.findall(r'\d+\)\s+([0-9A-F]{40})\s+"(.+)"', text)


def choose_identity(config, kind, requested=""):
    """kind is 'dev', 'adhoc' or 'developer-id'. Returns (hash or '-', name)."""
    requested = requested or config.get("LIPSYNC_SIGN_IDENTITY")
    if kind == "adhoc" or (requested == "-" and kind == "dev"):
        return "-", "ad hoc"
    available = identities(config.get("LIPSYNC_KEYCHAIN"))
    if requested:
        matches = [i for i in available if requested.upper() == i[0] or requested in i[1]]
        if len(matches) != 1:
            raise Failure(f"Expected one signing identity matching {requested!r}, found {len(matches)}")
        if kind == "developer-id" and not matches[0][1].startswith("Developer ID Application:"):
            raise Failure(f"{matches[0][1]} is not a Developer ID Application identity")
        return matches[0]
    if kind == "developer-id":
        team = config.get("APPLE_TEAM_ID") or config.xcconfig.get("DEVELOPMENT_TEAM", "")
        if not team:
            # Never guess: the only certificate on this Mac may belong to another team.
            raise Failure("Set APPLE_TEAM_ID to choose a Developer ID Application identity, "
                          "or name one with LIPSYNC_SIGN_IDENTITY. See docs/releasing.md.")
        matches = [i for i in available if i[1].startswith("Developer ID Application:")
                   and i[1].endswith(f"({team})")]
        if len(matches) != 1:
            raise Failure(f"Expected one Developer ID Application identity for team {team}, found {len(matches)}. "
                          "Set APPLE_TEAM_ID or LIPSYNC_SIGN_IDENTITY. See docs/releasing.md.")
        return matches[0]
    matches = [i for i in available if i[1].startswith("Apple Development:")]
    if len(matches) == 1:
        return matches[0]
    warn("No single Apple Development identity found, so this build is ad hoc signed. "
         "macOS may ask for permissions again after each rebuild.")
    return "-", "ad hoc"


class Signer:
    def __init__(self, identity, name, keychain="", timestamp=False):
        self.identity, self.name = identity, name
        self.base = ["codesign", "--force", "--sign", identity,
                     "--timestamp" if timestamp else "--timestamp=none"]
        if keychain:
            self.base += ["--keychain", keychain]

    @property
    def adhoc(self):
        return self.identity == "-"

    def entitlements(self, name, folder):
        values = read_plist(ROOT / "Config/Entitlements" / f"{name}.entitlements")
        if self.adhoc:
            # Ad hoc code has no team, so library validation would reject every library.
            values["com.apple.security.cs.disable-library-validation"] = True
        path = Path(folder) / f"{name}.plist"
        write_plist(path, values)
        return path

    def sign(self, path, entitlements=None, preserve=False):
        cmd = self.base + ["--options", "runtime"]
        if entitlements:
            cmd += ["--entitlements", entitlements]
        elif preserve:
            cmd.append("--preserve-metadata=entitlements")
        run(*cmd, path, capture=True)

    def sign_app(self, app):
        app = Path(app).resolve()
        run("xattr", "-cr", app)
        binaries, bundles = signing_plan(app)
        log(f"Signing {len(binaries) + len(bundles) + 1} items with {self.name}")
        engine = app / "Contents/Resources/Engine"
        with tempfile.TemporaryDirectory() as temp:
            engine_ent = self.entitlements("Engine", temp)
            app_ent = self.entitlements("Mac", temp)

            def one(path):
                if engine in path.parents and macho_type(path) == MH_EXECUTE:
                    self.sign(path, engine_ent)
                else:
                    self.sign(path, preserve=True)
            with ThreadPoolExecutor(max_workers=4) as pool:
                list(pool.map(one, binaries))
            for bundle in bundles:
                # Keeps the entitlements Sparkle ships on its XPC services.
                self.sign(bundle, preserve=True)
            self.sign(app, app_ent)

    def sign_dmg(self, dmg):
        run(*self.base, dmg, capture=True)


def load_commands(text):
    """Linked libraries and minimum macOS from `otool -l` output."""
    deps, minos = [], None
    for block in text.split("Load command")[1:]:
        cmd = re.search(r"cmd (\w+)", block)
        cmd = cmd[1] if cmd else ""
        if cmd in ("LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_REEXPORT_DYLIB", "LC_LOAD_UPWARD_DYLIB"):
            deps.append(re.search(r"name (.+) \(offset", block)[1])
        elif cmd in ("LC_BUILD_VERSION", "LC_VERSION_MIN_MACOSX"):
            found = re.search(r"(?:minos|version) (\d+)\.(\d+)", block)
            minos = (int(found[1]), int(found[2]))
    return deps, minos


def verify_app(app, config, channel, distributable=False):
    app = Path(app).resolve()
    log("Verifying the app bundle")
    run("codesign", "--verify", "--deep", "--strict", app, capture=True)
    details = run("codesign", "-dvv", app, capture=True).stderr
    if "runtime" not in details:
        raise Failure("The app is not signed with the hardened runtime")
    info = read_plist(app / "Contents/Info.plist")
    if info.get("LipSyncChannel") != channel:
        raise Failure("LipSyncChannel was not stamped")
    executable = app / "Contents/MacOS" / info["CFBundleExecutable"]
    if channel == "release" and ("LipSyncClipURL" in info or b"ClipPreview.py" in executable.read_bytes()):
        raise Failure("A public release must not include the App Clip link or preview")
    minimum = tuple(int(p) for p in config.get("LIPSYNC_MIN_MACOS").split("."))
    binaries, _ = signing_plan(app)
    team = re.search(r"TeamIdentifier=(\S+)", details)[1]
    def inspect(path):
        signature = run("codesign", "-dvv", path, capture=True, check=False)
        if signature.returncode or f"TeamIdentifier={team}" not in signature.stderr:
            raise Failure(f"{path.relative_to(app)} is not signed by the app's team")
        deps, minos = load_commands(output("otool", "-arch", "arm64", "-l", path))
        for dep in deps:
            if dep.startswith("/") and not dep.startswith(("/usr/lib/", "/System/")):
                raise Failure(f"{path.relative_to(app)} links to {dep} outside the bundle")
        if minos and minos > minimum:
            raise Failure(f"{path.relative_to(app)} needs macOS {minos[0]}.{minos[1]}")
    with ThreadPoolExecutor(max_workers=8) as pool:
        list(pool.map(inspect, binaries + [executable]))
    for path in app.rglob("*"):
        if path.is_symlink() and (os.path.isabs(os.readlink(path)) or app not in path.resolve().parents
                                  or not path.exists()):
            raise Failure(f"{path.relative_to(app)} is a broken or external link")
        if path.suffix in (".safetensors", ".pt", ".gguf", ".mlmodelc", ".mlpackage", ".mlmodel") \
                or path.name.lower().startswith("orosense"):
            raise Failure(f"Model weights must not be bundled: {path.relative_to(app)}")
    if distributable:
        if "Authority=Developer ID Application:" not in details:
            raise Failure("Distribution needs a Developer ID Application signature")
        check_distributable(app)


# What first-run model setup reads from the bundled engine.
SETUP_FILES = ("models.json", "install.py", "prepare.py", "MODEL-LICENSES.txt", ".venv/bin/python")


def check_distributable(app):
    """A shipped app must be able to update itself and fetch its models."""
    if not (app / "Contents/Frameworks/Sparkle.framework").is_dir():
        raise Failure("Sparkle.framework is missing from the app, so it could never update")
    for name in SETUP_FILES:
        if not (app / "Contents/Resources/Engine" / name).is_file():
            raise Failure(f"Engine/{name} is missing, so the app could not set up its models")
    plist = app / "Contents/Info.plist"
    if not (plist.is_file() and read_plist(plist).get("SUVerifyUpdateBeforeExtraction") is True):
        raise Failure("SUVerifyUpdateBeforeExtraction is off, so the app could not install .aar updates")


# ---------------------------------------------------------------- notarization

def notary_credentials(config, folder):
    profile = config.get("LIPSYNC_NOTARY_PROFILE")
    if profile:
        return ["--keychain-profile", profile]
    env = os.environ
    key, key_id, issuer = (env.get(k, "") for k in ("APPLE_API_KEY_P8", "APPLE_API_KEY_ID", "APPLE_API_ISSUER_ID"))
    if key and key_id:
        path = Path(folder) / "AuthKey.p8"
        data = key.encode() if "BEGIN" in key else base64.b64decode(key)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
        return ["--key", str(path), "--key-id", key_id] + (["--issuer", issuer] if issuer else [])
    apple_id, password, team = env.get("APPLE_ID"), env.get("APPLE_APP_PASSWORD"), config.get("APPLE_TEAM_ID")
    if apple_id and password and team:
        return ["--apple-id", apple_id, "--password", password, "--team-id", team]
    raise Failure("No notarization credentials. Set LIPSYNC_NOTARY_PROFILE, or APPLE_API_KEY_P8, "
                  "APPLE_API_KEY_ID and APPLE_API_ISSUER_ID, or APPLE_ID, APPLE_APP_PASSWORD and "
                  "APPLE_TEAM_ID. See docs/releasing.md.")


def notarize(path, credentials):
    log(f"Notarizing {Path(path).name} (this can take several minutes)")
    result = run("xcrun", "notarytool", "submit", path, *credentials, "--wait", "--timeout", "60m",
                 "--output-format", "json", capture=True, check=False)
    try:
        reply = json.loads(result.stdout)
    except ValueError:
        raise Failure(f"notarytool failed: {result.stderr.strip() or result.stdout.strip()}") from None
    if reply.get("status") != "Accepted":
        details = ""
        if reply.get("id"):
            details = run("xcrun", "notarytool", "log", reply["id"], *credentials,
                          capture=True, check=False).stdout
        raise Failure(f"Notarization ended with {reply.get('status')}: {reply.get('message', '')}\n{details}")


def staple(path):
    for attempt in range(5):
        if run("xcrun", "stapler", "staple", path, capture=True, check=False).returncode == 0:
            run("xcrun", "stapler", "validate", path, capture=True)
            return
        time.sleep(5 * (attempt + 1))
    raise Failure(f"Could not staple the notarization ticket to {path}")


# ---------------------------------------------------------------- packaging

def make_zip(app, target):
    remove(target)
    run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, target)


def make_update_archive(app, target):
    """An Apple Archive, which Sparkle unpacks many times faster than a zip.

    Sparkle accepts .aar only in apps with SUVerifyUpdateBeforeExtraction,
    which every release since 1.0.0 has. Ownership and extended attributes
    of the build machine are left out.
    """
    app = Path(app).resolve()
    remove(target)
    run("/usr/bin/aa", "archive", "-a", "lzma", "-b", "8m", "-exclude-field", "uid,gid,xat,acl",
        "-D", app, "-o", target, capture=True)
    # Unpack it the way Sparkle will, so an unusable update is never published.
    with tempfile.TemporaryDirectory(dir=BUILD) as temp, open(target, "rb") as stream:
        run("/usr/bin/aa", "extract", "-d", temp, stdin=stream, capture=True)
        run("codesign", "--verify", "--deep", "--strict", Path(temp) / app.name, capture=True)


def dmg_command(app, target, volume):
    """dmgbuild lays out the drag-to-install window described in Config/dmg."""
    folder = ROOT / "Config" / "dmg"
    return ["uv", "tool", "run", "--quiet", "--no-config", "--managed-python", "--python", "3.12",
            "--from", "dmgbuild", "--with-requirements", folder / "requirements.txt", "dmgbuild",
            "--settings", folder / "settings.py", "--detach-retries", "8",
            "-D", f"here={folder}", "-D", f"app={Path(app).resolve()}", volume, Path(target).resolve()]


def make_dmg(app, target, volume):
    log(f"Creating {Path(target).name}")
    need("uv", "Install it from https://docs.astral.sh/uv/")
    env = clean_env()
    for name in ("VIRTUAL_ENV", "UV_PROJECT_ENVIRONMENT", "PYTHONPATH", "PYTHONHOME"):
        env.pop(name, None)
    with tempfile.TemporaryDirectory(dir=BUILD) as temp:
        image = Path(temp) / "image.dmg"
        for attempt in range(4):
            # Disk images intermittently report "Resource busy" on CI runners.
            result = run(*dmg_command(app, image, volume), capture=True, check=False, env=env)
            if result.returncode == 0:
                break
            if attempt == 3:
                raise Failure(f"dmgbuild failed: {(result.stdout + result.stderr).strip()}")
            time.sleep(5 * (attempt + 1))
        remove(target)
        shutil.move(str(image), str(target))
    run("hdiutil", "verify", "-quiet", target, capture=True)


def sparkle_tools(config):
    version, digest = config.get("LIPSYNC_SPARKLE_VERSION"), config.get("LIPSYNC_SPARKLE_SHA256")
    folder = BUILD / "cache" / f"sparkle-{version}"
    if not (folder / "bin/sign_update").exists():
        folder.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=folder.parent) as temp:
            archive = Path(temp) / "sparkle.tar.xz"
            run("curl", "-fsSL", "--proto", "=https", "--retry", "3", "-o", archive,
                f"https://github.com/sparkle-project/Sparkle/releases/download/{version}/Sparkle-{version}.tar.xz")
            if sha256(archive) != digest:
                raise Failure("Sparkle download does not match LIPSYNC_SPARKLE_SHA256")
            stage = Path(temp) / "sparkle"
            stage.mkdir()
            run("tar", "-xf", archive, "-C", stage)
            stage.rename(folder)
    return folder / "bin"


def sparkle_private_key(channel):
    key = os.environ.get("SPARKLE_LAB_PRIVATE_KEY", "") if channel == "lab" else ""
    key = key or os.environ.get("SPARKLE_PRIVATE_KEY", "")
    path = os.environ.get("SPARKLE_PRIVATE_KEY_FILE")
    if not key and path:
        key = Path(path).expanduser().read_text()
    return key.strip()


VERIFY_SWIFT = """
import CryptoKit
import Foundation
let a = CommandLine.arguments
let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: a[1])!)
let data = try Data(contentsOf: URL(fileURLWithPath: a[3]), options: .mappedIfSafe)
exit(key.isValidSignature(Data(base64Encoded: a[2])!, for: data) ? 0 : 1)
"""


def sign_update(config, archive, private_key, public_key):
    tool = sparkle_tools(config) / "sign_update"
    result = run(tool, "--ed-key-file", "-", "-p", archive, input=private_key + "\n",
                 capture=True, check=False)
    if result.returncode:
        raise Failure("Sparkle could not sign the update. Check SPARKLE_PRIVATE_KEY.")
    signature = result.stdout.strip()
    check_base64(signature, 64, "Sparkle signature")
    with tempfile.TemporaryDirectory() as temp:
        script = Path(temp) / "verify.swift"
        script.write_text(VERIFY_SWIFT)
        if run("xcrun", "swift", script, public_key, signature, archive, capture=True, check=False).returncode:
            raise Failure("The Sparkle private key does not match the public key in the app")
    return signature


def appcast(name, version, build, url, length, signature, minos, date=None, notes=""):
    ET.register_namespace("sparkle", SPARKLE_NS)
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = name
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"{name} {version} ({build})"
    ET.SubElement(item, "pubDate").text = format_datetime(date or datetime.now(timezone.utc))
    for tag, value in (("version", build), ("shortVersionString", version),
                       ("minimumSystemVersion", minos), ("hardwareRequirements", "arm64")):
        ET.SubElement(item, f"{{{SPARKLE_NS}}}{tag}").text = value
    if notes:
        description = ET.SubElement(item, "description", {f"{{{SPARKLE_NS}}}format": "plain-text"})
        description.text = notes
    ET.SubElement(item, "enclosure", {"url": url, "length": str(length), "type": "application/octet-stream",
                                      f"{{{SPARKLE_NS}}}edSignature": signature})
    ET.indent(rss)
    return '<?xml version="1.0" encoding="utf-8"?>\n' + ET.tostring(rss, encoding="unicode") + "\n"


def release_notes(channel, version):
    # Only notes written for the release. CI passes generated ones in a file.
    given = os.environ.get("LIPSYNC_RELEASE_NOTES_FILE")
    path = Path(given) if given else ROOT / "docs/release-notes" / f"{version}.md"
    if channel == "release" and path.is_file():
        return path.read_text().strip()
    return ""


# ---------------------------------------------------------------- commands

def git_commit():
    commit = run("git", "-C", ROOT, "rev-parse", "--short=10", "HEAD", capture=True, check=False).stdout.strip()
    dirty = run("git", "-C", ROOT, "status", "--porcelain", capture=True, check=False).stdout.strip()
    return commit + ("-dirty" if dirty else "")


def assemble(config, args, channel, version, build, updates, dev_models=""):
    flags = args.flag or []
    check_flags(channel, flags)
    app_store = config.app_store_url(channel)
    BUILD.mkdir(parents=True, exist_ok=True)
    built = xcode_build(getattr(args, "configuration", "Release"), flags)
    folder = BUILD / channel
    remove(folder)
    folder.mkdir(parents=True)
    app = folder / f"{CHANNELS[channel]}.app"
    run("ditto", built, app)
    plist = app / "Contents/Info.plist"
    key = config.public_key(channel) if updates else ""
    write_plist(plist, stamp(read_plist(plist), channel, config.bundle_id(channel), version, build,
                             config.feed_url(channel) if key else "", key, git_commit(), dev_models, app_store))
    if not getattr(args, "no_engine", False):
        embed_engine(config, app)
    return app


def package(config, app, signer, channel, version, build, credentials=None, private_key="",
            base_url="", dmg_only=False):
    out = BUILD / channel / "dist"
    remove(out)
    out.mkdir(parents=True)
    stem = CHANNELS[channel].replace(" ", "-")
    archive = out / (f"{stem}-{version}-{build}.aar" if channel == "lab" else f"{stem}-{version}.aar")
    dmg = out / f"{stem}.dmg"
    if credentials:
        with tempfile.TemporaryDirectory(dir=BUILD) as temp:
            upload = Path(temp) / "notarize.zip"
            make_zip(app, upload)
            notarize(upload, credentials)
        staple(app)
        run("spctl", "--assess", "--type", "execute", app, capture=True)
    if not dmg_only:
        log(f"Creating {archive.name}")
        make_update_archive(app, archive)
    make_dmg(app, dmg, CHANNELS[channel])
    if not signer.adhoc:
        signer.sign_dmg(dmg)
    if credentials:
        notarize(dmg, credentials)
        staple(dmg)
        run("spctl", "--assess", "--type", "open", "--context", "context:primary-signature", dmg, capture=True)
    files = [dmg] if dmg_only else [dmg, archive]
    notes = release_notes(channel, version)
    if private_key:
        signature = sign_update(config, archive, private_key, config.public_key(channel))
        base = (base_url or config.download_base(channel, version)).rstrip("/")
        feed = out / "appcast.xml"
        feed.write_text(appcast(CHANNELS[channel], version, build, f"{base}/{quote(archive.name)}",
                                archive.stat().st_size, signature, config.get("LIPSYNC_MIN_MACOS"),
                                notes=notes))
        files.append(feed)
    sums = out / "SHA256SUMS"
    sums.write_text("".join(f"{sha256(f)}  {f.name}\n" for f in files))
    files.append(sums)
    (out.parent / "release.json").write_text(json.dumps({
        "channel": channel, "version": version, "build": build, "repo": config.repo,
        "tag": config.tag(channel, version), "notarized": bool(credentials),
        "notes": notes, "commit": git_commit(), "files": [f.name for f in files]}, indent=2) + "\n")
    log(f"Packages are in {out}")
    return out


PREVIEW = "LipSync Preview"


def preview_info(info, config):
    """A pull request build that installs beside LipSync and pairs with the same iPhone app.

    It has its own bundle ID and no updater. Mac/ keys its separate data and
    pairing name on the ".preview" suffix.
    """
    info = dict(info)
    info.update(CFBundleIdentifier=config.bundle_id("release") + ".preview",
                CFBundleName=PREVIEW, CFBundleDisplayName=PREVIEW)
    info.pop("SUFeedURL", None)
    info.pop("SUPublicEDKey", None)
    return info


def cmd_preview(args):
    config = Config()
    version = parse_version(args.version) if args.version else default_version(config)
    build = args.build or default_build()
    args.flag = []
    built = assemble(config, args, "release", version, build, updates=False)
    folder = BUILD / "preview"
    remove(folder)
    folder.mkdir(parents=True)
    app = folder / f"{PREVIEW}.app"
    built.rename(app)
    plist = app / "Contents/Info.plist"
    write_plist(plist, preview_info(read_plist(plist), config))
    Signer("-", "ad hoc").sign_app(app)
    verify_app(app, config, "release")
    smoke_test(app)
    name = re.sub(r"[^\w.-]+", "-", args.name or "LipSync-Preview")
    dmg = folder / f"{name}.dmg"
    make_dmg(app, dmg, PREVIEW)
    log(f"Built {dmg} ({version}, build {build})")


def cmd_lab(args):
    config = Config()
    version = parse_version(args.version) if args.version else default_version(config)
    build = args.build or default_build()
    private_key = sparkle_private_key("lab") if args.package else ""
    if private_key and not config.public_key("lab"):
        raise Failure("A Sparkle private key is set but SPARKLE_PUBLIC_KEY is empty")
    identity = choose_identity(config, "adhoc" if args.adhoc else "dev", args.identity)
    dev_models = args.models or ""
    if not dev_models and not args.ci and (ROOT / "Engine/models/visual.safetensors").exists():
        dev_models = str((ROOT / "Engine/models").resolve())
    if dev_models:
        dev_models = str(Path(dev_models).expanduser().resolve())
    # Local builds follow the lab feed only when asked, so they are not replaced unexpectedly.
    app = assemble(config, args, "lab", version, build, args.updates or bool(private_key), dev_models)
    signer = Signer(*identity, keychain=config.get("LIPSYNC_KEYCHAIN"))
    signer.sign_app(app)
    verify_app(app, config, "lab")
    if not args.no_engine:
        smoke_test(app)
        run("codesign", "--verify", "--deep", "--strict", app, capture=True)
    if args.package:
        package(config, app, signer, "lab", version, build, private_key=private_key, base_url=args.base_url,
                dmg_only=args.ci and not private_key)
    log(f"Built {app} ({version}, build {build})")
    if args.install:
        target = Path.home() / "Applications" / app.name
        if run("pgrep", "-f", f"^{re.escape(str(target))}/Contents/MacOS/", capture=True, check=False).returncode == 0:
            raise Failure("Quit LipSync Lab before installing a new build")
        if target.exists() and read_plist(target / "Contents/Info.plist").get("LipSyncChannel") != "lab":
            raise Failure(f"{target} exists and is not a LipSync Lab build")
        target.parent.mkdir(exist_ok=True)
        remove(target)
        run("ditto", app, target)
        app = target
        log(f"Installed {app}")
    if args.open:
        run("open", app)


def cmd_release(args):
    channel = args.channel
    config = Config()
    if channel == "release" and not args.version:
        raise Failure("Pass --version X.Y.Z")
    version = parse_version(args.version) if args.version else default_version(config)
    build = args.build or default_build()
    if not re.fullmatch(r"[1-9]\d*", build):
        raise Failure("--build must be a positive integer")
    check_flags(channel, args.flag or [])
    if args.notes_file:
        if not Path(args.notes_file).is_file():
            raise Failure(f"No release notes at {args.notes_file}")
        os.environ["LIPSYNC_RELEASE_NOTES_FILE"] = args.notes_file
    if args.dry_run:
        app = assemble(config, args, channel, version, build, updates=False)
        signer = Signer("-", "ad hoc")
        signer.sign_app(app)
        verify_app(app, config, channel)
        smoke_test(app)
        package(config, app, signer, channel, version, build)
        log("Dry run finished. These ad hoc packages cannot be published.")
        return
    private_key = sparkle_private_key(channel)
    if not config.public_key(channel) or not private_key:
        raise Failure("SPARKLE_PUBLIC_KEY and SPARKLE_PRIVATE_KEY are required. See docs/releasing.md.")
    identity = choose_identity(config, "developer-id", args.identity)
    with tempfile.TemporaryDirectory() as temp:
        credentials = notary_credentials(config, temp)
        # Fail on a mismatched key before spending time on the build.
        probe = Path(temp) / "probe"
        probe.write_bytes(b"lipsync")
        sign_update(config, probe, private_key, config.public_key(channel))
        run("xcrun", "notarytool", "history", *credentials, capture=True)
        app = assemble(config, args, channel, version, build, updates=True)
        check_distributable(app)
        signer = Signer(*identity, keychain=config.get("LIPSYNC_KEYCHAIN"), timestamp=True)
        signer.sign_app(app)
        verify_app(app, config, channel, distributable=True)
        smoke_test(app)
        package(config, app, signer, channel, version, build, credentials, private_key)


def cmd_doctor(args):
    config = Config()
    print("Signing identities:")
    for _, name in identities(config.get("LIPSYNC_KEYCHAIN")) or [("", "none")]:
        print(f"  {name}")
    for channel in CHANNELS:
        print(f"{CHANNELS[channel]}: {config.bundle_id(channel)}")
        print(f"  feed: {config.feed_url(channel)}")
        print(f"  iPhone app: {config.app_store_url(channel) or 'no link set'}")
        print(f"  updates: {'configured' if config.public_key(channel) else 'off (no Sparkle public key)'}")
    profile = config.get("LIPSYNC_NOTARY_PROFILE")
    if profile:
        ok = run("xcrun", "notarytool", "history", "--keychain-profile", profile,
                 capture=True, check=False).returncode == 0
        print(f"Notary profile {profile}: {'ok' if ok else 'not usable'}")
    else:
        print("Notary profile: LIPSYNC_NOTARY_PROFILE is not set")


def cmd_sparkle_tools(args):
    print(sparkle_tools(Config()))


def main(argv=None):
    parser = argparse.ArgumentParser(prog="scripts", description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    def common(p):
        p.add_argument("--version", help="marketing version X.Y.Z")
        p.add_argument("--build", help="build number (default: current Unix time)")
        p.add_argument("--identity", default="", help="signing identity name or hash")
        p.add_argument("--flag", action="append", metavar="NAME", help="extra Swift compilation condition")

    lab = sub.add_parser("lab", prog="scripts/lab", description="Build LipSync Lab for development.")
    common(lab)
    lab.add_argument("--open", action="store_true", help="open the app after building")
    lab.add_argument("--install", action="store_true", help="copy the app to ~/Applications")
    lab.add_argument("--debug", dest="configuration", action="store_const", const="Debug", default="Release")
    lab.add_argument("--adhoc", action="store_true", help="sign ad hoc")
    lab.add_argument("--no-engine", action="store_true", help="use Engine/ in this checkout")
    lab.add_argument("--models", help="read model weights from this folder")
    lab.add_argument("--updates", action="store_true", help="follow the lab update feed")
    lab.add_argument("--package", action="store_true", help="also create a DMG and an update archive")
    lab.add_argument("--base-url", default="", help="download base URL for a test appcast")
    lab.add_argument("--ci", action="store_true", help=argparse.SUPPRESS)
    lab.set_defaults(func=cmd_lab)

    rel = sub.add_parser("release", prog="scripts/release",
                         description="Build, sign, notarize and package a distributable app.")
    common(rel)
    rel.add_argument("--channel", choices=sorted(CHANNELS), default="release")
    rel.add_argument("--dry-run", action="store_true", help="package ad hoc without credentials")
    rel.add_argument("--notes-file", help="release notes to use instead of docs/release-notes/X.Y.Z.md")
    rel.set_defaults(func=cmd_release)

    pre = sub.add_parser("preview", description="Build an ad hoc signed preview of a pull request.")
    pre.add_argument("--version")
    pre.add_argument("--build")
    pre.add_argument("--name", help="file name of the disk image, without .dmg")
    pre.set_defaults(func=cmd_preview)

    sub.add_parser("doctor", prog="scripts/doctor", description="Show signing and update setup."
                   ).set_defaults(func=cmd_doctor)
    sub.add_parser("sparkle-tools").set_defaults(func=cmd_sparkle_tools)

    args = parser.parse_args(argv)
    try:
        args.func(args)
    except (Failure, subprocess.TimeoutExpired) as exc:
        prefix = "::error::" if os.environ.get("GITHUB_ACTIONS") else "error: "
        print(f"{prefix}{exc}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130
    return 0


if __name__ == "__main__":
    sys.exit(main())
