#!/usr/bin/env python3
"""Report which release settings are missing, without printing their values.

    preflight.py release|lab [--soft]

Exits 1 when something is missing. With --soft it only warns. In GitHub
Actions it writes ready=true|false to $GITHUB_OUTPUT.
"""

import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lipsync_build import Config, Failure  # noqa: E402


def missing(channel, env):
    config = Config(environ=env, local=False)
    has = lambda *names: all(env.get(n) for n in names)  # noqa: E731
    need = [n for n in ("MACOS_CERTIFICATE_P12", "MACOS_CERTIFICATE_PASSWORD", "APPLE_TEAM_ID",
                        "RELEASES_TOKEN") if not has(n)]
    api = has("APPLE_API_KEY_P8", "APPLE_API_KEY_ID")
    apple_id = has("APPLE_ID", "APPLE_APP_PASSWORD")
    if not (api or apple_id):
        need.append("APPLE_API_KEY_P8 + APPLE_API_KEY_ID + APPLE_API_ISSUER_ID "
                    "(or APPLE_ID + APPLE_APP_PASSWORD)")
    try:
        config.repo, config.bundle_id(channel), config.feed_url(channel), config.app_store_url(channel)
        if not config.public_key(channel):
            need.append("SPARKLE_PUBLIC_KEY")
    except Failure as exc:
        need.append(str(exc))
    if channel == "lab" and env.get("SPARKLE_LAB_PUBLIC_KEY"):
        if not has("SPARKLE_LAB_PRIVATE_KEY"):
            need.append("SPARKLE_LAB_PRIVATE_KEY")
    elif not (has("SPARKLE_PRIVATE_KEY") or (channel == "lab" and has("SPARKLE_LAB_PRIVATE_KEY"))):
        need.append("SPARKLE_PRIVATE_KEY")
    return need


def main(argv):
    channel, soft = argv[0], "--soft" in argv
    absent = missing(channel, dict(os.environ))
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a") as out:
            out.write(f"ready={'false' if absent else 'true'}\n")
    if not absent:
        print(f"All {channel} settings are present.")
        return 0
    title = (f"Skipping {channel} publishing" if soft else f"Cannot publish the {channel} build")
    lines = "\n".join(f"- {n}" for n in absent)
    print(f"::{'warning' if soft else 'error'}::{title}: missing {', '.join(absent)}. See docs/releasing.md.")
    print(f"{title}. Missing settings:\n{lines}\nSee docs/releasing.md.")
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as out:
            out.write(f"### {title}\n\nMissing settings:\n\n{lines}\n\nSee `docs/releasing.md`.\n")
    return 0 if soft else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
