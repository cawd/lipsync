#!/usr/bin/env python3
"""Restore verified LipSync release artifacts without touching the installed app."""

import argparse
from hashlib import sha256
import json
import os
from pathlib import Path, PurePosixPath
import re
import stat
import subprocess
import sys
from tempfile import TemporaryDirectory
import zipfile

ROOT = Path(__file__).resolve().parents[1]
REPOSITORY = "ParkerSm1th/lipsync"
ALLOWED_ROOTS = ("server/models/", "server/data/prime-pilot/", "model-recovery/")
CHUNK = 1024 * 1024


def require(value, reason):
    if not value:
        raise ValueError(reason)


def valid_file(entry):
    return (type(entry["size"]) is int and 0 < entry["size"] < 2**31
            and re.fullmatch(r"[0-9a-f]{64}", entry["sha256"]))


def read_manifest(path):
    data = json.loads(path.read_bytes())
    require(data["version"] == 1 and data["repository"] == REPOSITORY and
            re.fullmatch(r"snapshot-\d{4}-\d{2}-\d{2}", data["tag"]), "Unexpected release")
    destinations = set()
    for name, package in data["packages"].items():
        require(re.fullmatch(r"[a-z0-9-]+", name) and package["archive"] == name + ".zip"
                and valid_file(package) and package["files"], "Invalid package descriptor")
        for item in package["files"]:
            key = item["path"]
            require(key.startswith(ALLOWED_ROOTS) and str(PurePosixPath(key)) == key
                    and not any(part.startswith(".") for part in PurePosixPath(key).parts)
                    and "\\" not in key and key.casefold() not in destinations
                    and valid_file(item), "Unsafe, duplicate or incomplete weight path")
            destinations.add(key.casefold())
    return data


def hash_stream(source, target=None):
    h = sha256()
    while True:
        chunk = source.read(CHUNK)
        if not chunk:
            return h.hexdigest()
        h.update(chunk)
        if target is not None:
            target.write(chunk)


def verify(path, expected):
    require(not path.is_symlink() and path.is_file() and path.stat().st_size == expected["size"],
            f"Missing or unexpected file size for {path.name}")
    with path.open("rb") as f:
        require(hash_stream(f) == expected["sha256"], f"Checksum mismatch for {path.name}")


def destination(root, key):
    path = root / key
    require(root in path.parents and path.resolve() == path, f"Refusing a linked path for {key}")
    return path


def unpack(archive, package, staging):
    # Never execute an uploaded model. Extract only exact manifest members.
    verify(archive, package)
    members = {f["path"]: f for f in package["files"]}
    with zipfile.ZipFile(archive) as z:
        require(len(z.infolist()) == len(members) and set(z.namelist()) == set(members),
                "Archive has omitted, duplicate or unlisted members")
        for info in z.infolist():
            item = members[info.filename]
            require(info.file_size == item["size"] and not info.is_dir()
                    and not stat.S_ISLNK(info.external_attr >> 16), "Invalid archive member")
            path = destination(staging, info.filename)
            path.parent.mkdir(parents=True, exist_ok=True)
            with z.open(info) as src, path.open("xb") as dst:
                require(hash_stream(src, dst) == item["sha256"], f"Bad contents for {info.filename}")


def restore(data, names, root, archives=None, check=False):
    root = root.resolve()
    if not check:
        root.mkdir(parents=True, exist_ok=True)
    packages = data["packages"]
    # Check the entire request before downloading. Never overwrite an existing reader.
    missing = {}
    for name in names:
        for f in packages[name]["files"]:
            path = destination(root, f["path"])
            if path.exists() or check:
                verify(path, f)
            else:
                missing.setdefault(name, []).append(f["path"])
    if not missing:
        print("Verified all selected files.")
        return

    # Keep the temporary files on the same volume for exclusive hard-link installation.
    for name, keys in missing.items():
        package = packages[name]
        filename = package["archive"]
        print(f"Restoring {filename} ({package['size'] / 1e6:.1f} MB)", flush=True)
        with TemporaryDirectory(prefix=".lipsync-restore-", dir=root) as tmp:
            staging = Path(tmp)
            if archives is None:
                archive = staging / filename
                subprocess.run(["gh", "release", "download", data["tag"],
                                "--repo", "github.com/" + REPOSITORY,
                                "--pattern", filename, "--output", str(archive)], check=True)
            else:
                archive = archives / filename
            unpack(archive, package, staging)
            for key in keys:
                path = destination(root, key)
                path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                os.link(staging / key, destination(root, key))
    print("Verified and restored selected files. No installed app or preferences were changed.")


def selection(packages, requested):
    require(requested, "Choose a package, or use --list")
    if "all" in requested:
        require(len(requested) == 1, "Use all by itself")
        requested = list(packages)
    require(set(requested) <= packages.keys(), "Unknown package. Use --list to see available names.")
    chosen = set(requested)
    if chosen.intersection(("mac", "iphone")):
        chosen.add("shared")
    # Install a bundled Mac reader last, after any FP16 sources it can also be built from.
    return sorted(chosen, key=lambda name: (name == "mac", name))


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("packages", nargs="*", help="mac, iphone, personal, stock, other package names or all")
    cli.add_argument("--list", action="store_true", help="List available packages and sizes")
    cli.add_argument("--check", action="store_true", help="Verify existing files without downloading anything")
    cli.add_argument("--root", type=Path, default=ROOT, help="Output root, defaults to this checkout")
    cli.add_argument("--archives", type=Path, help="Use previously downloaded release ZIPs instead of gh")
    args = cli.parse_args()
    os.umask(0o077)
    try:
        data = read_manifest(ROOT / "models/manifest.json")
        packages = data["packages"]
        if args.list:
            for name, p in packages.items():
                print(f"{name:16} {p['size']/1e6:7.1f} MB  {p['summary']}")
            print("Mac and iPhone automatically include shared. Personal stages a separate offline copy.")
            return 0
        restore(data, selection(packages, args.packages), args.root, args.archives, args.check)
    except (OSError, KeyError, ValueError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        print(f"Restore stopped. {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
