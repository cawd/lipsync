"""Write a small, offline progress page in the private Mac learning folder."""
import argparse
from contextlib import closing
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import tempfile

from samples import atomic_writer

ROOT = Path.home() / "Library/Application Support/LipSync/Learning"
TEMPLATE = Path(__file__).with_name("progress.html")
PAGE = "LipSync Progress.html"
CLEANUP_RESULTS = Path(__file__).resolve().parent / "data/eval5k/cleanup-results.json"


def stamp(p):
    return datetime.fromtimestamp(p.stat().st_mtime).astimezone().isoformat(timespec="seconds")


def save(file, content):
    with atomic_writer(file) as out:
        out.write(content.encode("utf-8"))


def benchmark(root):
    """Run only on explicit request. Never pass labels as decoder inputs."""
    import light_study
    from mac_adapter import export_projection
    from mac_learn import MODEL
    from samples import load_samples
    from train import split

    app = Path.home() / "Applications/LipSync.app/Contents/MacOS/LipSync"
    os.environ["LIPSYNC_DATA"] = str(root)
    os.environ["LIPSYNC_MODEL"] = str(MODEL)
    rows = split(load_samples("parker"))[1]
    if len(rows) != 6:
        raise ValueError("Expected six reserved calibration phrases")
    current = root / "projection.bin"
    record = dict(conditions=[])
    with tempfile.TemporaryDirectory(prefix="lipsync-benchmark-") as tmp:
        work = Path(tmp)
        os.environ["LIPSYNC_DATA"] = str(work)
        export_projection("stock", work / "base.bin")
        (work / "personal.bin").write_bytes(current.read_bytes())
        record["projection"] = hashlib.sha256((work / "personal.bin").read_bytes()).hexdigest()
        (work / "manifest.json").write_text(json.dumps([
            dict(id=str(i), reference=t) for i, (t, _) in enumerate(rows)]))
        for light in light_study.TEST_LIGHTS:
            for i, (_, video) in enumerate(rows):
                (work / f"{i}.gray").write_bytes(light_study.relight(video, light))
            item = {"light": light}
            for model in ("base", "personal"):
                env = {k: v for k, v in os.environ.items() if not k.startswith("LIPSYNC_")}
                env.update(LIPSYNC_BENCHMARK=tmp, LIPSYNC_STUDY_PROJECTION=str(work / (model + ".bin")))
                run = subprocess.run([app, "--study-reader"], env=env, check=True, timeout=120,
                                     text=True, capture_output=True)
                found = re.search(r"^original raw (\d+)/(\d+) exact (\d+)/(\d+) .*missing 0 ", run.stdout, re.M)
                if not found:
                    raise ValueError("Missing or incomplete Mac benchmark")
                errors, words, exact, clips = map(int, found.groups())
                if clips != len(rows) or not words or (model == "personal" and item["words"] != words):
                    raise ValueError("Mismatched evaluation groups")
                item.update(words=words, clips=clips)
                item[model] = dict(errors=errors, exact=exact)
            record["conditions"].append(item)
            print(item, flush=True)
    record["date"] = datetime.now().astimezone().isoformat(timespec="seconds")
    save(root / "lighting-scores.json", json.dumps(record))


def counts(folder):
    result = {"calibration": len(list(folder.glob("[0-9][0-9].clip"))),
              "corrected": 0, "confirmed": 0}
    db = folder / "corrections.sqlite3"
    if db.is_file():
        with closing(sqlite3.connect(db.resolve().as_uri() + "?mode=ro", uri=True, timeout=.2)) as con:
            columns = {c[1] for c in con.execute("pragma table_info(feedback)")}
            if "kind" in columns:
                for kind, n in con.execute("SELECT kind, count(*) FROM feedback WHERE frames IS NOT NULL GROUP BY kind"):
                    if kind in ("corrected", "confirmed"):
                        result[kind] = n
            elif "frames" in columns:
                result["corrected"] = con.execute("SELECT count(*) FROM feedback WHERE frames IS NOT NULL").fetchone()[0]
    return result


def cleanup_trials(groups):
    """Rescoring can lag behind the main run. Compare just the paired subset."""
    names = {"WildVSR": "wild", "TaL": "tal", "SoniSpeech": "soni", "CREMA-D": "acted"}
    cohorts = {names[g["name"]]: g for g in groups}
    try:
        data = json.loads(CLEANUP_RESULTS.read_text())
        count = data["scored"]
        if type(count) is not int or count <= 0:
            return None
        rows = []
        for key, label in (("smol", "SmolLM2"), ("masked", "BERT Mini")):
            total = wins = losses = delta = 0
            for cohort, scores in data["results"].items():
                group = cohorts[cohort]
                values = scores[key]
                clips, better, worse, before, after = fields = [
                    values[k] for k in ("clips", "wins", "losses", "before", "after")]
                if any(type(v) is not int or v < 0 for v in fields):
                    return None
                if not 0 < clips <= group["clips"] or better + worse > clips:
                    return None
                if clips == group["clips"] and before != group["personal"]["cleanErrors"]:
                    return None
                if (clips, before) != (scores["smol"]["clips"], scores["smol"]["before"]):
                    return None
                total += clips
                wins += better
                losses += worse
                delta += after - before
            if total != count:
                return None
            rows.append(dict(name=label, wins=wins, losses=losses, delta=delta))
        return dict(scored=count, rows=rows)
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return None


def same_speaker(groups):
    group = next((x for x in groups if x["name"]=="SoniSpeech"),None)
    if not group or group["clips"] != 650:
        return None
    try:
        data = json.loads(CLEANUP_RESULTS.with_name("soni-followup-results.json").read_bytes())
        metrics = {k:data[k] for k in ("pairs","words","stock","adapted","stockExact","adaptedExact")}
        if any(type(v) is not int or v < 0 for v in metrics.values()):
            return None
        if (metrics["pairs"] == group["clips"] and metrics["words"] == group["words"]
                and metrics["stock"] == group["base"]["errors"]
                and metrics["stockExact"] == group["base"]["exact"]
                and metrics["adaptedExact"] <= group["clips"]):
            return metrics
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None


def public_evaluation(root):
    """Copy only paired aggregate counters. Never publish clip names or raw output."""
    path = root / "eval5k.json"
    if not path.is_file():
        return None
    try:
        data = json.loads(path.read_text())
        state = data["state"]
        target = data["target"]
        eta = data.get("etaSeconds")
        updated = datetime.fromisoformat(data["updated"].replace("Z", "+00:00"))
        if state not in ("preparing", "running", "paused", "complete", "failed"):
            raise ValueError
        if type(target) is not int or target <= 0:
            raise ValueError
        if eta is not None and (type(eta) is not int or eta < 0):
            raise ValueError
        groups = []
        seen = set()
        for item in data["groups"]:
            name = item["name"]
            if name in seen or name not in ("WildVSR", "TaL", "SoniSpeech", "CREMA-D"):
                raise ValueError
            seen.add(name)
            row = {k: item[k] for k in ("clips", "words")}
            metrics = ("errors", "exact", "cleanErrors", "cleanExact")
            for key in ("base", "personal"):
                row[key] = {k: item[key][k] for k in metrics}
                if "best3" in item[key]:
                    row[key]["best3"] = item[key]["best3"]
                    if row[key]["best3"] > row[key]["errors"]:
                        raise ValueError
                if "helped" in item[key] and "hurt" in item[key]:
                    row[key].update({k: item[key][k] for k in ("helped", "hurt")})
                values = [row["clips"], row["words"], *row[key].values()]
                if any(type(n) is not int or n < 0 for n in values):
                    raise ValueError
                if max(row[key]["exact"], row[key]["cleanExact"]) > row["clips"]:
                    raise ValueError
                if row[key].get("helped", 0) + row[key].get("hurt", 0) > row["clips"]:
                    raise ValueError
                if (not row["clips"] and any(values)) or (row["clips"] and not row["words"]):
                    raise ValueError
            groups.append(dict(name=name, **row))
        done = sum(r["clips"] for r in groups)
        if done > target or (state == "complete" and done != target):
            raise ValueError
        return dict(state=state, target=target, groups=groups, trials=cleanup_trials(groups),
                    sameSpeaker=same_speaker(groups), updated=updated.isoformat(),
                    etaSeconds=eta if state == "running" else None)
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        # A bad run report must not interfere with personal training updates.
        return {"state": "unavailable"}


def snapshot(root):
    status_file = root / "status.json"
    report = json.loads(status_file.read_text()) if status_file.exists() else {}
    state = report.get("state", "waiting")
    result = report.get("result")
    # Never embed free text from status, training samples or the feedback database.
    run = None
    if result and state == "ready":
        run = {key: int(result[key]) for key in ("stock", "candidate", "active", "words")}
        run["selected"] = result["selected"]
    phase = re.search(r'Pass (\d+) of (\d+)', report.get("message", ""))
    bench = root / "lighting-scores.json"
    study = None
    if bench.is_file():
        study = json.loads(bench.read_text())
        projection = root / "projection.bin"
        study["current"] = projection.is_file() and (
            study.pop("projection") == hashlib.sha256(projection.read_bytes()).hexdigest())
    return dict(state=state, run=run, phase=phase.groups() if phase else None,
                updated=stamp(status_file) if status_file.exists() else None,
                counts=counts(root / "parker"), study=study, evaluation=public_evaluation(root))


def publish(root):
    data = json.dumps(snapshot(root), separators=(",", ":")).replace("<", r"\u003c")
    html = TEMPLATE.read_text().replace("/*SNAPSHOT*/null", data)
    save(root / PAGE, html)
    # A classic same-directory script also works from file:// without a server.
    save(root / "progress-update.js", f"window.updateProgress({data});\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--benchmark", action="store_true", help="Refresh the five-condition native test")
    args = parser.parse_args()
    os.umask(0o077)
    if args.benchmark:
        benchmark(ROOT)
    from mac_learn import workspace
    with workspace(ROOT):
        publish(ROOT)
    print(ROOT / PAGE)
