"""Local, aggregate-only metrics for the verified public correction stream."""
import argparse
from hashlib import sha256
import json
import math
import os
from pathlib import Path

if __package__:
    from . import stream_adaptation as trial, camera_scores as camera
else:
    import stream_adaptation as trial
    import camera_scores as camera

session, require = trial.session, trial.require
EARLY = ("replay", "fresh", "repeat", "refit")


def parse(packet, base, arm, phase, domain, rows):
    sizes = trial.PHASES[phase] if arm in ("fresh", "replay") else (192,)
    names = tuple(map(str, sizes))
    require(set(packet) == {"device", "domain", "trace", "query_key", "design", "frontend_seconds",
                            "decode_seconds", "predictions"} and packet["device"].startswith("NVIDIA ")
            and arm in EARLY and domain in trial.DOMAINS and domain == packet["domain"]
            and packet["query_key"] == trial.query_key(rows)
            and packet["design"] == [trial.protocol(base, arm, n) for n in sizes]
            and set(packet["trace"]) == set(names)
            and all(0 < packet[k] < math.inf for k in ("frontend_seconds", "decode_seconds")),
            "Unrecognized study")
    previous = 0
    for n in sizes:
        t = packet["trace"][str(n)]
        require(set(t) == {"steps", "loss", "seconds"} and t["steps"] == 4*(n-previous)
                and 0 <= t["loss"] < math.inf and 0 < t["seconds"] < math.inf,
                "Incomplete training trace")
        previous = n
    session.validate(packet["predictions"], rows, keys=names)
    return packet["predictions"]


def read(folder, base, arm, phase, domain, rows):
    path = folder / f"stream-{base}-{arm}-{phase}-{domain}.json"
    require(path.is_file() and not path.is_symlink() and path.stat().st_size < 6_000_000, "Invalid result")
    raw = path.read_bytes()
    packet = json.loads(raw)
    paths = parse(packet, base, arm, phase, domain, rows)
    packet.pop("predictions")
    return paths, dict(**packet, sha256=sha256(raw).hexdigest())


def gather(folder, base, domain, rows, follow):
    tables, info = {}, {}
    for arm, phase in ([(arm, "early") for arm in EARLY] + [(arm, "late") for arm in follow]):
        values, meta = read(folder, base, arm, phase, domain, rows)
        info[arm+"_"+phase] = meta
        for n, paths in values.items():
            tables[arm+"_"+n] = paths
    require(tables["fresh_24"] == tables["replay_24"] and
            len({m["device"] for m in info.values()}) == 1, "24-clip controls failed to reproduce")
    tables["initial"] = tables.pop("fresh_24")
    del tables["replay_24"]
    return tables, info


def pairs(tables):
    for k in tables:
        if k != "initial":
            yield k, "initial"
    for arm in ("fresh", "replay"):
        for n in trial.MILESTONES[1:]:
            key = f"{arm}_{n}"
            if key not in tables:
                continue
            if n >= 192:
                yield key, "repeat_192"
                yield key, "refit_192"
            if n > 192:
                yield key, f"{arm}_192"
            if arm == "replay" and f"fresh_{n}" in tables:
                yield key, f"fresh_{n}"


def improvement(scores, arm):
    chosen = scores[f"{arm}_192"]
    return all(chosen["errors"] < scores[control]["errors"]
               and chosen["exact"] >= scores[control]["exact"] for control in ("initial", "repeat_192"))


def compare(scores, groups, sizes, costs):
    result = {}
    for after, before in pairs(scores):
        a, b = costs[after], costs[before]
        comparison = session.paired.compare(groups, sizes, b, a)
        comparison.update(exact_lost=sum(y == 0 < x for x,y in zip(a,b,strict=True)),
                          exact_gained=sum(x == 0 < y for x,y in zip(a,b,strict=True)))
        for k in ("hurt", "improved"):
            comparison["sessions_"+k] = comparison.pop("speakers_"+k)
        result[after+"_vs_"+before] = comparison
    return result


def metrics(panel, refs, tables):
    sizes = [len(session.fusion.beam.ev.words(label)) for label in refs]
    groups = [r["session"] for r in panel]
    scores, costs, short = {}, {}, {}
    idx = [i for i,n in enumerate(sizes) if n <= 8]
    for arm, paths in tables.items():
        scores[arm], costs[arm] = session.paired.metrics(refs, paths)
        short[arm] = session.paired.metrics([refs[i] for i in idx], [paths[i] for i in idx])[0]
    return dict(scores=scores, short=short, words=sum(sizes), clips=len(panel),
                sessions=len(set(groups)), contrasts=compare(scores, groups, sizes, costs),
                advance={arm:improvement(scores,arm) for arm in ("fresh","replay")})


def score(root, folder, base, follow=()):
    require(len(set(follow)) == len(follow) and set(follow) <= {"fresh","replay"}, "Invalid continuation")
    rows = {d:camera.queries(root,d) for d in trial.DOMAINS}
    staged = {d:gather(folder,base,d,cohort,follow) for d,cohort in rows.items()}
    one, two = (staged[d][1] for d in trial.DOMAINS)
    for arm, meta in one.items():
        require(all(meta[k] == two[arm][k] for k in ("design","trace","device","frontend_seconds")),
                "The two cohorts did not receive identical fits")
    report = {}
    for d, panel in rows.items():
        refs = camera.references(root,d,panel)
        result = metrics(panel,refs,staged[d][0])
        require((result["clips"],result["words"]) == camera.COUNTS[d], "Different reference key")
        report[d] = dict(**result, provenance=staged[d][1])
    passed = [k for k in ("fresh","replay") if all(r["advance"][k] for r in report.values())]
    require(set(follow) <= set(passed),"Late experiment did not pass its early criterion")
    return dict(advance=passed,base=base,follow=list(follow),panels=report)


if __name__ == "__main__":
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    cli.add_argument("--base", choices=trial.BASES, default="stock")
    cli.add_argument("--folder", type=Path, required=True)
    cli.add_argument("--root", type=Path, default=Path("/tmp/ls5k"))
    cli.add_argument("--follow", choices=("replay","fresh"), nargs="+", default=[])
    args = cli.parse_args()
    suffix = "-".join(args.follow) or "early"
    output = args.folder / f"stream-{args.base}-{suffix}-scores.json"
    require(not output.exists() and not output.is_symlink(), "Fresh output required")
    result = score(args.root, args.folder, args.base, args.follow)
    with output.open("xb") as f:
        f.write(session.encode(result))
    print("advance", result["advance"])
    for name, panel in result["panels"].items():
        print(name, " ".join(f'{k} {a["errors"]}/{a["exact"]}' for k,a in panel["scores"].items()))
