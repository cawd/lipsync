#!/usr/bin/env python3
"""Portable checks for syntax and configuration files."""

import json
from pathlib import Path
import plistlib
import subprocess
import sys
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/lib"))
from lipsync_build import CHANNELS, Config, Failure, parse_version  # noqa: E402

WEIGHTS = (".safetensors", ".pt", ".pth", ".ckpt", ".gguf", ".p12", ".p8", ".dmg")


def main():
    names = subprocess.run(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard",
                            "--", ".", ":!Reference"], cwd=ROOT, capture_output=True, text=True,
                           check=True).stdout.split("\0")
    errors = []
    for name in filter(None, names):
        path = ROOT / name
        if not path.is_file():
            continue
        try:
            if path.suffix in WEIGHTS or path.stat().st_size > 20_000_000:
                raise ValueError("large, secret or model file committed")
            if path.suffix == ".py":
                compile(path.read_bytes(), name, "exec")
            elif path.suffix == ".json" or path.name == "Package.resolved":
                json.loads(path.read_text())
            elif path.suffix in (".plist", ".entitlements"):
                plistlib.loads(path.read_bytes())
            elif path.suffix == ".xcscheme":
                ET.parse(path)
        except Exception as exc:  # noqa: BLE001
            errors.append(f"{name}: {exc}")
    try:
        config = Config(environ={}, local=False)
        parse_version(config["LIPSYNC_VERSION"])
        for channel in CHANNELS:
            config.bundle_id(channel), config.feed_url(channel), config.public_key(channel), config.app_store_url(channel)
    except (Failure, KeyError) as exc:
        errors.append(f"Config/release.env: {exc}")
    for error in errors:
        print(error, file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
