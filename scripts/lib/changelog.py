"""Release notes and the latest.json file the website reads."""

from datetime import datetime, timezone
import json
import re

SITE_FILE = "latest.json"
KEEP = 100
FALLBACK = "Small fixes and improvements."
# Notes that only describe the pipeline itself are noise for users.
INTERNAL = re.compile(r"^(chore|ci|build|test|tests|docs|refactor|style)(\(.*?\))?!?:", re.I)


def today(now=None):
    now = now or datetime.now(timezone.utc)
    try:
        from zoneinfo import ZoneInfo
        return now.astimezone(ZoneInfo("America/New_York")).strftime("%Y-%m-%d")
    except Exception:  # noqa: BLE001  No time zone database.
        return now.strftime("%Y-%m-%d")


def sentence(text):
    text = " ".join(text.split())
    if text and text[-1] not in ".!?…":
        text += "."
    return text


def clean_title(title):
    title = re.sub(r"\s*\(#\d+\)\s*$", "", title.strip())
    title = re.sub(r"^(feat|fix|perf)(\(.*?\))?!?:\s*", "", title, flags=re.I)
    title = re.sub(r"\[(skip release|release \w+)\]\s*", "", title, flags=re.I).strip()
    return sentence(title[:1].upper() + title[1:])


def section(body):
    """Bullets under a "Release notes" heading in a pull request description."""
    body = re.sub(r"<!--.*?-->", "", (body or "").replace("\r\n", "\n"), flags=re.S)
    match = re.search(r"^#{1,4}\s*release notes\s*:?\s*$(.*?)(?=^#{1,4}\s|\Z)", body, re.I | re.M | re.S)
    if not match:
        return None
    return [line.strip() for line in match[1].splitlines() if re.match(r"\s*[-*]\s+\S", line)]


def generate(changes):
    """changes: [(title, body)], newest first. Returns Markdown bullets."""
    lines = []
    for title, body in changes:
        written = section(body)
        if written is not None:
            found = ["- " + re.sub(r"^[-*]\s+", "", line) for line in written]
        elif INTERNAL.match(title.strip()) or re.match(r"Merge (branch|remote-tracking)", title):
            found = []
        else:
            found = ["- " + clean_title(title)] if clean_title(title) else []
        lines += [line for line in found if line not in lines]
    if len(lines) > 10:
        lines = lines[:9] + ["- Other small fixes and improvements."]
    return "\n".join(lines) or f"- {FALLBACK}"


def from_input(text):
    """Manual notes. The Actions form has one line, so a literal \\n or " | " separates bullets."""
    parts = re.split(r"\\n|\n|\s+\|\s+", text.strip())
    parts = [re.sub(r"^[-*]\s+", "", p.strip()) for p in parts if p.strip()]
    return "\n".join(f"- {p}" for p in parts)


def plain(text):
    text = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", text)
    return " ".join(text.replace("**", "").replace("`", "").split())


def entries(notes):
    """[lead, detail] pairs, the shape site/release.js uses."""
    items = []
    for line in (notes or "").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        bullet = re.match(r"(?:[-*]|\d+\.)\s+(.*)", line)
        if bullet or not items:
            items.append(bullet[1] if bullet else line)
        else:
            items[-1] += " " + line
    pairs = []
    for item in items:
        match = re.match(r"\*\*(.+?)\*\*\s*[:—–-]?\s*(.*)", item)
        if match and match[2]:
            pairs.append([sentence(plain(match[1]).rstrip(":")), plain(match[2])])
        else:
            pairs.append(["", plain(item)])
    return pairs or [["", FALLBACK]]


def megabytes(size):
    return f"{max(1, round(size / 1_000_000))} MB"


def site_data(meta, dmg_size, dmg_sha256, previous=None, now=None):
    now = now or datetime.now(timezone.utc)
    entry = {"version": meta["version"], "date": today(now), "notes": entries(meta.get("notes", ""))}
    older = []
    if isinstance(previous, dict) and isinstance(previous.get("changelog"), list):
        older = [e for e in previous["changelog"]
                 if isinstance(e, dict) and e.get("version") and e.get("version") != meta["version"]]
    return json.dumps({
        "schema": 1,
        "version": meta["version"],
        "build": str(meta["build"]),
        "date": entry["date"],
        "publishedAt": now.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "commit": meta.get("commit", ""),
        "download": {
            "url": f"https://github.com/{meta['repo']}/releases/latest/download/LipSync.dmg",
            "size": megabytes(dmg_size),
            "bytes": dmg_size,
            "sha256": dmg_sha256,
        },
        "changelog": ([entry] + older)[:KEEP],
    }, indent=2, ensure_ascii=False) + "\n"
