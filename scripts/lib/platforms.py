#!/usr/bin/env python3
"""Which app each repository path ships in. The rules live in Config/platforms.json.

    platforms.py check          Every file has one owner and the workflows watch the right paths.
    platforms.py sync           Rewrite the path filters in the workflows.
    platforms.py of PATH...     Print the owner of each path.
"""

import json
from pathlib import Path
import posixpath
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
MANIFEST = "Config/platforms.json"
OWNERS = ("desktop", "ios", "shared", "none")
# Workflows whose `paths:` filters follow the manifest.
WATCHERS = {".github/workflows/release.yml": "desktop",
            ".github/workflows/preview.yml": "desktop",
            ".github/workflows/ota.yml": "ios"}
FILTER = re.compile(r"( *)# paths: begin.*?\n.*? *# paths: end\n", re.S)


def glob(pattern):
    """The subset of GitHub's filter syntax used here: * and **."""
    out, i = "", 0
    while i < len(pattern):
        if pattern.startswith("**/", i):
            out, i = out + "(?:.*/)?", i + 3
        elif pattern.startswith("**", i):
            out, i = out + ".*", i + 2
        elif pattern[i] == "*":
            out, i = out + "[^/]*", i + 1
        else:
            out, i = out + re.escape(pattern[i]), i + 1
    return re.compile(out)


class Platforms:
    def __init__(self, rules=None, root=ROOT):
        if rules is None:
            rules = json.loads((Path(root) / MANIFEST).read_text())["rules"]
        for owner, pattern in rules:
            if owner not in OWNERS:
                raise ValueError(f"{MANIFEST}: unknown owner {owner!r}")
            if re.search(r"[?\[\]!+\\]", pattern) or pattern.startswith("/"):
                raise ValueError(f"{MANIFEST}: {pattern!r} may only use * and **")
        self.rules = [(owner, pattern, glob(pattern)) for owner, pattern in rules]

    def owner(self, path):
        found = None
        for owner, _, regex in self.rules:
            if regex.fullmatch(path):
                found = owner
        return found

    def ships(self, path, app):
        return self.owner(path) in (app, "shared")

    def filters(self, app):
        """GitHub path filters. Like the rules, the last matching filter wins."""
        out, claimed = [], []
        for owner, pattern, _ in self.rules:
            if owner in (app, "shared"):
                out.append(pattern)
                claimed.append(glob(pattern))
            elif any(c.fullmatch(pattern.replace("*", "x")) or c.fullmatch(pattern.replace("**/", "").replace("*", "x"))
                     for c in claimed):
                out.append("!" + pattern)
        return out


def tracked(root=ROOT):
    listing = subprocess.run(["git", "-C", str(root), "ls-files", "-z", "--cached", "--others",
                              "--exclude-standard"], capture_output=True, text=True, check=True).stdout
    return sorted({n for n in listing.split("\0") if n and (Path(root) / n).is_file()})


def render(text, filters):
    def block(match):
        pad = match[1]
        lines = [f"{pad}# paths: begin (generated from {MANIFEST} by scripts/lib/platforms.py sync)",
                 f"{pad}paths:"]
        lines += [f'{pad}  - "{f}"' for f in filters]
        return "\n".join(lines + [f"{pad}# paths: end"]) + "\n"
    return FILTER.sub(block, text)


def inputs(root=ROOT):
    """(app, path) pairs that the build files say each app compiles."""
    root = Path(root)
    found = []
    project = (root / "LipSync.xcodeproj/project.pbxproj").read_text()
    groups = dict(re.findall(r"(\w{24}) /\*[^*]*\*/ = \{\s*isa = PBXFileSystemSynchronizedRootGroup;"
                             r"[^}]*?path = \"?([^\";]+)\"?;", project))
    for body in re.findall(r"isa = PBXNativeTarget;(.*?)\n\t\t\};", project, re.S):
        name = re.search(r'name = "?([^";]+)"?;', body)[1]
        app = "desktop" if name == "LipSync Mac" else "ios"
        synced = re.search(r"fileSystemSynchronizedGroups = \((.*?)\);", body, re.S)
        for ref in re.findall(r"\w{24}", synced[1] if synced else ""):
            if ref in groups:
                found.append((app, groups[ref] + "/"))
    for config in re.findall(r'INFOPLIST_FILE = "?(Config/[^";]+)', project):
        found.append(("desktop" if "Mac" in config else "ios", config))
    script = (root / "Mobile/scripts/prepare-native.sh").read_text()
    script = "\n".join(line for line in script.splitlines() if not line.lstrip().startswith("#"))
    for path in re.findall(r"(?<![\w.-])((?:Shared|Phone|Config|Mac|Engine)/[\w./*-]*)", script):
        found.append(("ios", path))
    for name in tracked(root):
        if name.startswith("Mobile/") and re.search(r"\.[cm]?[jt]sx?$", name) \
                and not name.startswith("Mobile/ota/"):
            text = (root / name).read_text(errors="replace")
            for ref in re.findall(r"""['"]((?:\.\./)+[^'"\s]+)['"]""", text):
                path = posixpath.normpath(posixpath.join(posixpath.dirname(name), ref))
                if not path.startswith(("Mobile/", "..")) and (root / path).exists():
                    found.append(("ios", path + ("/" if (root / path).is_dir() else "")))
    return found


def problems(root=ROOT):
    root = Path(root)
    platforms, files, errors = Platforms(root=root), tracked(root), []
    for name in files:
        if platforms.owner(name) is None:
            errors.append(f"{name}: say whether this ships in the desktop or iOS app in {MANIFEST}")
    for app, path in inputs(root):
        regex = glob(path + "**" if path.endswith("/") else path)
        for name in files:
            if regex.fullmatch(name) and platforms.owner(name) not in (app, "shared", "none"):
                errors.append(f"{name}: the {app} app builds it, but {MANIFEST} gives it to "
                              f"{platforms.owner(name)}. Mark it shared.")
    for workflow, app in WATCHERS.items():
        text = (root / workflow).read_text()
        if not FILTER.search(text):
            errors.append(f"{workflow}: path filter markers are missing")
        elif render(text, platforms.filters(app)) != text:
            errors.append(f"{workflow}: path filters are stale. Run python3 scripts/lib/platforms.py sync")
    return sorted(set(errors))


def main(argv):
    command = argv[0] if argv else "check"
    if command == "sync":
        platforms = Platforms()
        for workflow, app in WATCHERS.items():
            path = ROOT / workflow
            path.write_text(render(path.read_text(), platforms.filters(app)))
        return 0
    if command == "of":
        platforms = Platforms()
        for name in argv[1:]:
            print(f"{platforms.owner(name) or 'unknown'}\t{name}")
        return 0
    if command != "check":
        print(__doc__, file=sys.stderr)
        return 2
    errors = problems()
    for error in errors:
        print(error, file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
