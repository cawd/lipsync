"""Package public silent crops only. Manifests are verified against frozen public sources."""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import tarfile

if __package__:
    from .speaker_split import normalized, partitions, speaker, write
else:
    from speaker_split import normalized, partitions, speaker, write


def split_tal(rows):
    canonical = partitions(rows)
    out = {}
    for group in ("dev", "test"):
        users = sorted({speaker(r["id"]) for r in canonical[group]})
        for user in users:
            all_rows = [r for r in rows if speaker(r["id"]) == user]
            pilot = min(all_rows, key=lambda r: r["sha256"])
            xs = sorted((r for r in all_rows if r["id"].endswith("_xsil")),
                        key=lambda r: (len(normalized(r["reference"])), r["id"]))
            if len(xs) < 6:
                raise ValueError("Missing calibration prompts")
            for role, videos in [("fit", xs[:4]), ("reserved", [r for r in xs[4:] if r != pilot]),
                                 (group, [r for r in canonical[group] if speaker(r["id"]) == user])]:
                for item in videos:
                    if item["id"] in out:
                        raise ValueError("Overlapping recordings")
                    out[item["id"]] = dict(item, role=role, user=user, cohort=group)
    fit_sets = [{normalized(r["reference"]) for r in out.values() if r["user"] == user and r["role"] == "fit"}
                for user in sorted({r["user"] for r in out.values()})]
    held = {normalized(r["reference"]) for r in out.values() if r["role"] != "fit"}
    if (len(fit_sets) != 24 or any(s != fit_sets[0] or len(s) != 4 for s in fit_sets)
            or fit_sets[0] & held or {normalized(r["reference"]) for r in canonical["train"]} & (fit_sets[0] | held)):
        raise ValueError("Invalid support set or overlapping prompts")
    return list(out.values())


def pack(tal, selection, crops, soni, output):
    inputs = json.loads(selection.read_bytes())["inputs"]
    source = {r["id"]:r for r in inputs if r["group"] == "tal"}
    rows = json.loads((tal/"manifest.json").read_bytes())
    if len(rows) != 1503 or len(source) != 1503:
        raise ValueError("Expected all public TaL clips")
    for row in rows:
        if set(row) != {"id","reference"} or hashlib.sha256(row["reference"].encode()).hexdigest() != source[row["id"]]["label"]:
            raise ValueError("Unexpected TaL label")
        row["sha256"] = source[row["id"]]["sha256"]
    records = split_tal(rows)
    labels = {r["id"]:r["reference"] for r in json.loads((soni/"manifest.json").read_bytes())}
    seen, manifest = set(), []
    with tarfile.open(output, "x") as archive:
        def add(row, path, view):
            data = path.read_bytes()
            sha = hashlib.sha256(data).hexdigest()
            if (sha in seen or sha != row.get("sha256", sha) or len(data)%7744
                    or not 5 <= len(data)//7744 <= 375 or path.is_symlink()):
                raise ValueError("Repeated or invalid video")
            seen.add(sha)
            filename = f"few/{len(manifest)}.gray"
            write(archive, filename, data)
            manifest.append(dict(row, path=filename, view=view, sha256=sha))
        for row in records:
            add(row, tal/(row["id"]+".gray"), "tal")
        prompts = set()
        for session in (2, 3, 4, 7, 9, 10):
            clips = json.loads((crops/f"silent-{session:02}.json").read_bytes())
            for i, r in zip(range(20), clips, strict=True):
                name = f"test_{(session-1)*50+i*50//20:05}"
                key = "silent_"+name
                phrase = normalized(labels[name])
                if (phrase in prompts or not phrase or key != r["id"] or phrase != normalized(r["reference"])
                        or r["mode"] != "silent" or r["session"] != session):
                    raise ValueError("Wrong paired public clip")
                prompts.add(phrase)
                if session == 2 and i >= 12:
                    continue
                row = dict(id=key, user=str(session), cohort="soni", role="fit" if session==2 else "check",
                           reference=r["reference"])
                for view in ("native", "smoothed"):
                    add(row, crops/view/(key+".gray"), view)
                if (crops/"native"/(key+".gray")).stat().st_size != (crops/"smoothed"/(key+".gray")).stat().st_size:
                    raise ValueError("Mismatched video duration")
        for data, name in ((tal,"tal"),(soni,"soni")):
            write(archive, f"few/{name}-SOURCE.txt", (data/"SOURCE.txt").read_bytes())
        payload = json.dumps(manifest,sort_keys=True).encode()
        write(archive, "few/index.json", payload)
    print(hashlib.sha256(payload).hexdigest(),Counter((r["view"],r["role"]) for r in manifest))


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    for key in ("tal", "selection", "crops", "soni", "output"):
        cli.add_argument(key,type=Path)
    os.umask(0o077)
    pack(**vars(cli.parse_args()))
