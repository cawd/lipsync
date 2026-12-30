r"""TaL80 only, from stock, with independent training and four-shot panels.

Local (stdlib only, --link makes hard links, never copies or converts video):
  python -B prime/clean_prior.py --public-data-only plan --link

Send only stage/ and silent/ plus this script and scripts/tal_scale.py.
In a fresh worker directory with av==16.0.1, numpy, and rsync, use e.g.:
  mkdir -p cache/TaL80
  rsync -rt --timeout=180 --chmod=Du+rwx,Fu+rw --files-from=stage/all.txt \
    rsync://ultrasuite-rsync.inf.ed.ac.uk/tal-corpus/TaL80/core/ cache/TaL80/
  python -B prime/clean_prior.py --public-data-only prepare --tier all --workers 4
  python -B prime/clean_prior.py --public-data-only verify --tier all

Use first.txt with --tier first for just the refreshed 4,929 voiced clips.
With those exact crops already in auxiliary/, use --voiced auxiliary and
only extra.txt for the remaining 3,391. No master study.tar or dev labels.
Keep sealed/ local. Deliver panel-dev/ and panel-test/ separately after
fitting. Neither panel contains check text. See training_config for the
pooled finetune settings. This script does not train or run a recognizer.
In a separate worker driver beside finetune.py, after recording the approved
corpus digest and before staging any held data, reuse the optimizer with

  with clean_prior.training_sources(Path.cwd(), "all", approved_sha256):
      finetune.main()

Freeze epoch 4 before loading either transfer cohort. Initialize the same
stock model as day_transfer.stock(), apply the new packet's weights only
after verifying its base, dataset and pass, then call speaker_depth.suite
on that person's support only. Never use the original prior.pt here.
"""
import argparse
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from contextlib import contextmanager
from functools import lru_cache
from hashlib import file_digest, sha256
import importlib.util
import json
import multiprocessing
import os
from pathlib import Path
import random
import re
import sys
import tempfile

HERE = Path(__file__).resolve()
PUBLIC = Path("/tmp/ls5k")
OUTPUT = PUBLIC / "clean-prior"
FRESH = "fe35ecabcce799324e14814c7012d9a1a4eb2a18bdca84c5755387a37fe6eb42"
HISTORICAL = "af7dc84c81d2de778640c11d54b94a86f6c1b11b42f79a7219ab484fc28a3cb1"
TRAIN = "56477326ab3d7ebcc8f02e52d70b6cd1ff51d8b652b988b5b8804ebbf83304a3"
BASE = "fbf7cd70ff1c0e694b3030fb779dbb4570f04e4b841d62f9296c229e94878ddb"
PLAN = "0c08c82ef8eeb799d56a82d478b4f9bb45766e090adc487e59bb402ef313d9bc"
PANELS = {"dev": "a7e7337af4003efd2815e050d85fcaa081c686242e8c425ba080eb77da975057",
          "test": "afaacf878e49b6f9f95d95575dd09e3a17a3176c6896ca91fa0e687416b9abe9"}
LABELS = {"dev": "2967db0ee5baacce46e8dea58d0f11de16fe98bdabe30c80af6452247cf6825e",
          "test": "64692f21e2bd5d5150072cb76dd03f4e388e8ff9a2e6a3152790ab1cd78a1212"}
NOTICE = "b4781dc88477fa261270270fc6c60dcb472d34ac30adb6d768080ef42be904ad"
SILENT_NOTICE = "1b4df1d16bd7e0d625a2a3563bd499b6ab48f186991d0b78c42fc5f54660f6a1"
FIRST = 4929
TOTAL = 8320
PINS = {
    "frontier/visual-layers/auxmanifest.json": "72631c53f897355fd4ee75b9be1ebb3bbf01320f9618e83672391da3a8a6e813",
    "frontier/visual-layers/auxinventory.json": "13e0bb0b87e25e0ff9807e5359a38a4af3406fdda7c2945466ccdce175b086a0",
    "frontier/liptype/inventory.json": "5989ad62a6504470b647809efa49fcaa325c09ee457649db61b6081dd65d7158",
    "reserve/index.json": "f1aca49c40d5c6cbd3fba7a6cfabd2661bc41aabea685c12beb99a5dcf50c70a",
    "reserve/sealed/manifest.json": "7da57e20fb2f9bd180fbcf6147b883218637e4150d9025133624ad96cc71f636",
    "frontier/conversation-mix/continued/manifest.json": "93214e488c7fc19fc039c0f0d32fd55c25cebe656b8e0c79fcc3494ef301a868",
    "frontier/conversation-mix/continued/inventory.json": "4c8f71d1921c44a09d3e2b1e3ac8026621b3875eb038c5402689ff9f9d3ff571",
}
PILOT = HERE.parents[2] / "server/data/prime-pilot"
SOURCE = "b216daa760931e5c6c04401db57ee28f9a3dc0400a22a0fcbfaadf589f267b8b"
CONVERTER = "93e57b0980ac3b39eb1341eeee093af1a474969252832e3939bca37dc386b3d0"
# Official rsync --list-only sizes in generated list order, Dec 26, 2026.
# 3,115,721,530 and 2,107,430,802 bytes respectively, including prompt files.
SIZES = {"first": "7e78332392a0dce1b467038dabc17a9ceac378da9ab6919f6983e34a6ca8019e",
         "extra": "08b19774b80d1c8dd0b2425607811694b30b9774da75d05df4c09a3eb7de5870"}


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def encode(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()


def digest(data):
    return sha256(data).hexdigest()


def checked(path, pin):
    require(path.is_file() and not path.is_symlink(), "Missing or linked input")
    data = path.read_bytes()
    require(digest(data) == pin, "Wrong input fingerprint")
    return data


def user(item):
    match = re.fullmatch(r"TaL80_(\d{2}[mf][a-z])_\d{3}_(sil|aud)", item["id"])
    require(match, "Only ordinary TaL80 silent and voiced recordings may enter")
    return match[1]


def phrase(row):
    return re.sub(r"[\W_]+", "", row["reference"].casefold())


def phrases(rows):
    return {phrase(r) for r in rows}


def fingerprint(rows):
    """Same order, byte hashes and label hashes as finetune.dataset."""
    h = sha256()
    for row in rows:
        h.update(bytes.fromhex(row["sha256"]) + sha256(row["reference"].encode()).digest())
    return h.hexdigest()


def combined(primary, auxiliary):
    return digest((fingerprint(primary) + fingerprint(auxiliary)).encode())


def relative(row):
    person = user(row)
    return person + "/" + row["id"].split("_", 2)[2]


def panel_rows(rows, split):
    """Enroll on a person's first four eligible takes, then score every later one."""
    require(split in PANELS and rows and all(r["id"].endswith("_sil") for r in rows)
            and len(rows) == len(phrases(rows)) == len({r["sha256"] for r in rows}),
            "Overlapping panel references or crops")
    records, answers = [], []
    for i, person in enumerate(sorted({user(r) for r in rows})):
        ordered = sorted((r for r in rows if user(r) == person), key=lambda r: r["id"])
        require(len(ordered) >= 5, "Missing later check")
        for j, row in enumerate(ordered):
            key = f"{split}_{i:02}_{j:02}"
            rec = dict(id=key, user=f"{split}_{i:02}", cohort=split, view="tal",
                       frames=row["frames"], sha256=row["sha256"], role="fit" if j < 4 else "check",
                       path=f"panel-{split}/{key}.gray")
            if j < 4:
                rec["reference"] = row["reference"]
            records.append(rec)
            answers.append(dict(id=key, original=row["id"], reference=row["reference"]))
    return records, answers


def verify_selection(primary, voiced, reserved, excluded_users):
    all_rows = primary + voiced
    require(primary and voiced and all(user(r) not in excluded_users and r["id"].endswith("_" + mode)
                for rows, mode in ((primary, "sil"), (voiced, "aud")) for r in rows),
            "Unexpected training person or mode")
    keys = phrases(all_rows)
    require("" not in keys and not keys & phrases(reserved)
            and len(keys) == len({r["id"] for r in all_rows}) == len(all_rows),
            "Repeated or held training text")
    veto = {r["sha256"] for r in reserved if r.get("sha256")}
    known = [r["sha256"] for r in all_rows if r.get("sha256")]
    require(len(known) == len(set(known)) and not veto.intersection(known),
            "Repeated or held crop")
    return sorted(veto)


def build(public):
    if __package__:
        from . import tal_sessions as day
        from .speaker_split import partitions, speaker
    else:
        import tal_sessions as day
        from speaker_split import partitions, speaker

    def read(key, pin=None):
        return json.loads(checked(public / key, pin or PINS[key]))

    silent = read("tal/manifest.json", day.MANIFEST)
    inventory = {r["id"]: r for r in read("tal/inventory.json", day.INVENTORY)}
    for r in silent:
        meta = inventory[r["id"]]
        r.update(frames=meta["frames"], sha256=meta["sha256"])
    groups = partitions(silent)
    original = groups["train"]
    subject = [r for r in silent if speaker(r["id"]) == "TaL1"]
    support, queries = day.select(subject)
    packet = read("tal-sessions/index.json", day.INDEX)
    require([r["sha256"] for r in support + queries] == [r["sha256"] for r in packet],
            "Wrong day-transfer subjects")
    block = phrases(subject)
    clean = {name: [r for r in rows if phrase(r) not in block] for name, rows in groups.items()}
    primary = clean["train"]
    people = {speaker(r["id"]) for r in original} - {"TaL1"}
    excluded = {speaker(r["id"]) for k in ("dev", "test") for r in groups[k]}
    require((len(primary), len({user(r) for r in primary}), len(people), len(excluded)) == (455, 54, 57, 24)
            and not people & excluded,
            "Unexpected people after the TaL1 exclusions")

    # Recreate the two historical auxiliary tranches. Only the first has
    # independent pixel fingerprints, from the later PyAV 16.0.1 refresh.
    all_voiced = read("reserve/tal-all.json", day.VOICED)
    meta = read("frontier/visual-layers/auxinventory.json")
    require(read("frontier/visual-layers/auxmanifest.json") == all_voiced[:5000] and
            len(all_voiced) == len(phrases(all_voiced)) == 8921, "Voiced inventory mismatch")
    for subset, name, pin in (
        (all_voiced[:5000], "pooled/auxiliary", "0aace8c8eeaa0e5149ae6ce1ab0cea08e421c53905075582a7d4390d094e4994"),
        (all_voiced[5000:], "night/newclips", "f1f9036feabf65457f2e469162826a46342c457f2533b3c6ca6bd90816888053"),
    ):
        counts = Counter("TaL1" if r["id"].startswith("TaL1_") else user(r) for r in subset)
        require(counts == json.loads(checked(PILOT / f"{name}-by_speaker.json", pin)), "Voiced cohort changed")
    for item, pixels in zip(all_voiced[:5000], meta, strict=True):
        require(item["id"] == pixels["id"] and pixels["mode"] == "voiced" and
                (item["id"].startswith("TaL1_") or pixels["source"] == f"TaL80/{relative(item)}.mp4"),
                "Wrong voiced order")
        item.update(frames=pixels["frames"], sha256=pixels["sha256"])
    require(fingerprint(original) == TRAIN and combined(original, all_voiced[:5000]) == FRESH,
            "Wrong refreshed mixed cohort")
    voiced = [r for r in all_voiced if not r["id"].startswith("TaL1_")]
    require(len(voiced) == TOTAL and sum("sha256" in r for r in voiced) == FIRST
            and {user(r) for r in voiced} == people, "Wrong retained voiced set")

    reserve = read("reserve/index.json")
    refs = read("reserve/sealed/manifest.json")
    require([r["id"] for r in reserve[24:]] == [r["id"] for r in refs]
            and not any("reference" in r for r in reserve[24:]), "Wrong SoniSpeech reserve")
    later = "frontier/conversation-mix/continued/"
    continued = read(later + "manifest.json")
    accepted = [r for session in read(later + "inventory.json")
                for r in session["rows"] if "excluded" not in r][:624]
    require([r["id"] for r in continued] == [r["id"] for r in accepted], "Wrong continued cohort")
    for r, crops in zip(refs + continued, reserve[24:] + accepted, strict=True):
        r["sha256"] = crops["sha256"]
    soni = [reserve[:24], refs, continued[-300:]]
    merged = [r for group in soni for r in group]
    require([len(group) for group in soni] == [24, 200, 300] and
            len(phrases(merged)) == len({r["id"] for r in merged}) == len({r["sha256"] for r in merged}) == 524,
            "Overlapping SoniSpeech cohorts")
    phone = read("frontier/liptype/manifest.json", day.PHONE)
    tracked = {r["id"]: r for r in read("frontier/liptype/inventory.json")}
    require(all(phrase(tracked[r["id"]]) == phrase(r) for r in phone), "Phone label mismatch")
    phone = [tracked[r["id"]] for r in phone]
    few = read("fewshot/few/index.json", day.FEW)
    external = (phone + few + read("pool/exclude.json", day.SONI)
                + reserve[:24] + refs + continued)
    selected = {r["id"] for r in primary}
    reserved = [r for r in silent if r["id"] not in selected] + external
    veto = verify_selection(primary, voiced, reserved, excluded)
    require(not phrases(silent) & phrases(all_voiced) and not phrases(merged) & phrases(silent + all_voiced),
            "Cross-pool text overlap")
    plan = dict(version=1, silent=primary, voiced=voiced, excluded_crop_hashes=veto)
    panels, answers, stats = {}, {}, {}
    for name in ("dev", "test"):
        rows = clean[name]
        index, labels = panel_rows(rows, name)
        panels[name], answers[name] = index, labels
        query_names = {a["original"] for a, item in zip(labels, index, strict=True) if item["role"] == "check"}
        held = [r for r in rows if r["id"] in query_names]
        stats[name] = dict(people=len({user(r) for r in rows}), support=len(rows) - len(held),
                           check=day.summary(held))
    require(not phrases(clean["dev"]) & phrases(clean["test"]) and
            not phrases(clean["dev"] + clean["test"]) & (block | phrases(merged)), "Panel overlap")
    order = sorted(all_voiced[:5000], key=lambda r: r["frames"])
    random.Random(1043).shuffle(order)
    audit = dict(
        historical_corpus=HISTORICAL, refreshed_corpus=FRESH, same_pixel_digest=False,
        prior_silent=555, removed_silent_subject=sum(speaker(r["id"]) == "TaL1" for r in original),
        removed_silent_other=sum(speaker(r["id"]) != "TaL1" and phrase(r) in block for r in original),
        removed_voiced_first=5000-FIRST, removed_voiced_extra=3921-(TOTAL-FIRST),
        refreshed_subject_first_four=sum(r["id"].startswith("TaL1_") for r in order[:4000]),
        silent=day.summary(primary), silent_people=54, voiced_people=57,
        first_voiced=day.summary(voiced[:FIRST]), extra_voiced=TOTAL-FIRST,
        voiced_total=TOTAL, voiced_words=sum(len(day.words(r["reference"])) for r in voiced),
        first_corpus=combined(primary, voiced[:FIRST]), panels=stats,
        overlaps={k: len(phrases(primary + voiced) & phrases(rows)) for k, rows in (
            ("day_fit", support), ("day_check", queries), ("soni_fit", soni[0]),
            ("soni_200", soni[1]), ("soni_300", soni[2]), ("liptype", phone))},
        fully_pixel_pinned=FIRST+len(primary), requires_worker_source_check=TOTAL-FIRST)
    return plan, panels, answers, audit


def manifest(rows):
    return encode([dict(id=r["id"], reference=r["reference"]) for r in rows])


def clean_dir(path, names):
    require(path.is_dir() and not path.is_symlink() and {p.name for p in path.iterdir()} == set(names),
            "Missing or unexpected files in public directory")


def lists(plan):
    result = {}
    for name, rows in (("all", plan["voiced"]), ("first", plan["voiced"][:FIRST]),
                       ("extra", plan["voiced"][FIRST:])):
        result[name + ".txt"] = "".join(f"{relative(r)}.{ext}\n" for r in rows for ext in ("txt", "mp4")).encode()
    return result


def check_source_sizes(cache, rows, tranche):
    """Fail before decoding if any selected source has a changed or missing byte count."""
    sizes = []
    for row in rows:
        for extension in ("txt", "mp4"):
            path = cache / "TaL80" / f"{relative(row)}.{extension}"
            require(path.is_file() and not path.is_symlink(), "Missing or linked official source")
            sizes.append(str(path.stat().st_size))
    require(digest(",".join(sizes).encode()) == SIZES[tranche], "Source sizes changed")


def read_plan(root):
    path = root / "stage"
    plan = json.loads(checked(path / "plan.json", PLAN))
    checked(path / "SOURCE.txt", NOTICE)
    files = lists(plan)
    clean_dir(path, [*files, "plan.json", "SOURCE.txt"])
    for name, raw in files.items():
        checked(path / name, digest(raw))
    return plan


def link_crop(source, path, row):
    require(len(checked(source, row["sha256"])) == row["frames"] * 7744, "Wrong crop length")
    os.link(source, path)


def stage(public, output, link=False):
    """No source downloads. A fresh output contains an independent local key and three separate cohorts."""
    require(not output.exists() and not output.is_symlink(), "Use a fresh study folder")
    plan, panels, answers, audit = build(public)
    credit = checked(public / "tal/SOURCE.txt", SILENT_NOTICE)
    notice = credit + b"\n" + checked(PILOT / "pooled/auxiliary-SOURCE.txt", SOURCE) + (
        b"\nTaL80 only. Training excludes TaL1 people and prompts. Keep public research credits.\n")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as scratch:
        root = Path(scratch) / "ready"
        for sub in ("stage", "silent", "sealed", "panel-dev", "panel-test"):
            (root / sub).mkdir(parents=True)
        (root / "stage/plan.json").write_bytes(encode(plan))
        (root / "stage/SOURCE.txt").write_bytes(notice)
        for name, data in lists(plan).items():
            (root / "stage" / name).write_bytes(data)
        read_plan(root)
        (root / "silent/manifest.json").write_bytes(manifest(plan["silent"]))
        (root / "silent/SOURCE.txt").write_bytes(credit)
        if link:
            for row in plan["silent"]:
                name = row["id"] + ".gray"
                link_crop(public / "tal" / name, root / "silent" / name, row)
        for name, rows in panels.items():
            folder = root / ("panel-" + name)
            (folder / "index.json").write_bytes(encode(rows))
            (folder / "SOURCE.txt").write_bytes(credit)
            (root / "sealed" / (name + ".json")).write_bytes(encode(answers[name]))
            checked(folder / "index.json", PANELS[name])
            checked(root / "sealed" / (name + ".json"), LABELS[name])
            if link:
                for row, label in zip(rows, answers[name], strict=True):
                    source = public / "tal" / (label["original"] + ".gray")
                    link_crop(source, root / row["path"], row)
                panel(root, name)
        (root / "audit.json").write_bytes(encode(audit))
        root.rename(output)
    return audit


def panel(root, split):
    """Worker API, like tal_sessions.reserve(). Group by user before fitting."""
    require(split in PANELS, "Unknown panel")
    path = root / ("panel-" + split)
    rows = json.loads(checked(path / "index.json", PANELS[split]))
    checked(path / "SOURCE.txt", SILENT_NOTICE)
    clean_dir(path, ["index.json", "SOURCE.txt", *(r["id"] + ".gray" for r in rows)])
    for r in rows:
        require((r["role"] == "fit") == ("reference" in r)
                and len(checked(root / r["path"], r["sha256"])) == 7744 * r["frames"],
                "Mismatched or labeled panel check")
    return tuple([r for r in rows if r["role"] == role] for role in ("fit", "check"))


def panel_references(root, split, held):
    """Local only. The order of anonymous check IDs is part of the scoring contract."""
    require(split in PANELS, "Unknown panel")
    rows = json.loads(checked(root / ("panel-" + split) / "index.json", PANELS[split]))
    key = json.loads(checked(root / "sealed" / (split + ".json"), LABELS[split]))
    queries = [label for r, label in zip(rows, key, strict=True) if r["role"] == "check"]
    require([r["id"] for r in queries] == [r["id"] for r in held], "Wrong panel order")
    return [r["reference"] for r in queries]


def approved(plan, tier):
    require(tier in ("first", "all") and digest(encode(plan)) == PLAN, "Unapproved plan or tier")
    return plan["voiced"][:FIRST if tier == "first" else TOTAL]


def annotate(row, data, seen):
    frames, remainder = divmod(len(data), 7744)
    sha = digest(data)
    require(not remainder and 5 <= frames <= 375 and sha not in seen, "Invalid or repeated crop")
    require(row.get("sha256", sha) == sha and row.get("frames", frames) == frames, "Refreshed crop changed")
    seen.add(sha)
    return dict(row, sha256=sha, frames=frames)


@lru_cache(maxsize=1)
def resampler(script):
    checked(script, CONVERTER)
    spec = importlib.util.spec_from_file_location("tal_scale", script)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.resample


def decode(cache, row):
    """Offline worker only. Every new crop must match its official first-line label."""
    source = cache / "TaL80" / (relative(row) + ".mp4")
    text = source.with_suffix(".txt")
    require(not any(p.is_symlink() for p in (cache, cache / "TaL80", source.parent, source, text))
            and text.is_file() and source.is_file(), "Missing or linked official source")
    lines = text.read_text(encoding="utf-8-sig").splitlines()
    require(lines and lines[0].strip() == row["reference"],
            "Official source does not match approved label")
    return resampler(cache.parent / "scripts/tal_scale.py")(source)


def scan(folder, rows, notice, seen):
    clean_dir(folder, ["SOURCE.txt", "manifest.json", *(r["id"] + ".gray" for r in rows)])
    checked(folder / "manifest.json", digest(manifest(rows)))
    checked(folder / "SOURCE.txt", notice)
    loaded = []
    for row in rows:
        path = folder / (row["id"] + ".gray")
        require(path.is_file() and not path.is_symlink() and path.stat().st_size <= 375*7744,
                "Missing or linked public crop")
        loaded.append(annotate(row, path.read_bytes(), seen))
    return loaded


def quota_for(tier):
    # Use every voiced example exactly once in four passes for the full prior.
    # Four passes of 1,000 preserve the historical quota in the smaller control.
    require(tier in ("first", "all"), "Unknown tier")
    return 1000 if tier == "first" else TOTAL // 4


def recipe(tier, silent, voiced):
    quota = quota_for(tier)
    require(quota <= len(voiced), "Invalid quota")
    return dict(tier=tier, plan=PLAN, base=BASE, dataset_sha256=combined(silent, voiced),
                silent=len(silent), voiced=len(voiced), quota=quota, epochs=4, batch_size=6,
                updates=4*((len(silent)+quota+5)//6), unique_voiced=min(len(voiced), quota*4),
                shift=True, augment=True, seed=42, lr=.000013, initial_sha256=None)


def worker_init():
    os.umask(0o077)
    for key in ("OMP_NUM_THREADS", "OPENBLAS_NUM_THREADS", "MKL_NUM_THREADS"):
        os.environ[key] = "1"


def convert_one(job):
    """Write in the unpublished temporary directory and send only metadata over IPC."""
    cache, aux, row = job
    data = decode(cache, row)
    verified = annotate(row, data, set())
    with (aux / (row["id"] + ".gray")).open("xb") as out:
        out.write(data)
    return verified


def converted(cache, aux, rows, workers):
    require(type(workers) is int and 1 <= workers <= 4, "Expected 1–4 conversion workers")
    if not rows:
        return
    if workers == 1:
        for row in rows:
            yield convert_one((cache, aux, row))
        return
    with ProcessPoolExecutor(max_workers=workers, mp_context=multiprocessing.get_context("spawn"),
                             initializer=worker_init) as pool:
        for begin in range(0, len(rows), workers*2):
            batch = rows[begin:begin + workers*2]
            jobs = [(cache, aux, row) for row in batch]
            # map yields in input order. A failed job never publishes the staging directory.
            yield from pool.map(convert_one, jobs, chunksize=1)


def materialize(plan, root, tier, voiced=None, workers=1):
    """Worker only. Build a new dataset from verified public crops and exact source paths."""
    rows = approved(plan, tier)
    require(type(workers) is int and 1 <= workers <= 4, "Expected 1–4 conversion workers")
    out = root / "prepared"
    require(not out.exists() and not out.is_symlink(), "Use a fresh prepared directory")
    if voiced is None:
        check_source_sizes(root / "cache", rows[:FIRST], "first")
    if tier == "all":
        check_source_sizes(root / "cache", rows[FIRST:], "extra")
    seen = set(plan["excluded_crop_hashes"])
    primary = scan(root / "silent", plan["silent"], SILENT_NOTICE, seen)
    with tempfile.TemporaryDirectory(dir=root) as scratch:
        ready = Path(scratch) / "ready"
        aux = ready / "auxiliary"
        aux.mkdir(parents=True)
        (aux / "manifest.json").write_bytes(manifest(rows))
        (aux / "SOURCE.txt").write_bytes(checked(root / "stage/SOURCE.txt", NOTICE))
        verified = []
        if voiced is not None:
            require(not voiced.is_symlink(), "Linked cache")
            for row in rows[:FIRST]:
                name = row["id"] + ".gray"
                data = checked(voiced / name, row["sha256"])
                os.link(voiced / name, aux / name)
                verified.append(annotate(row, data, seen))
        pending = rows[len(verified):]
        results = converted(root / "cache", aux, pending, workers)
        for expected, row in zip(pending, results, strict=True):
            require(all(row[k] == v for k, v in expected.items()), "Conversion order or hash changed")
            require(row["sha256"] not in seen, "Repeated or held conversion")
            seen.add(row["sha256"])
            verified.append(row)
            if len(verified) % 250 == 0 or len(verified) == len(rows):
                print(f"Verified {len(verified)} of {len(rows)} voiced clips", file=sys.stderr, flush=True)
        report = recipe(tier, primary, verified)
        (ready / "report.json").write_bytes(encode(report))
        ready.rename(out)
    return report


def verify(folder, tier, expected=None):
    plan = read_plan(folder)
    rows = approved(plan, tier)
    seen = set(plan["excluded_crop_hashes"])
    primary = scan(folder / "silent", plan["silent"], SILENT_NOTICE, seen)
    out = folder / "prepared"
    clean_dir(out, ("auxiliary", "report.json"))
    extra = scan(out / "auxiliary", rows, NOTICE, seen)
    report = recipe(tier, primary, extra)
    checked(out / "report.json", digest(encode(report)))
    if expected is not None:
        require(report["dataset_sha256"] == expected, "Dataset differs from reviewed digest")
    return report


def training_config(folder, tier):
    """Arguments for finetune.main. Never pass --init-public or select by held scores."""
    quota = quota_for(tier)
    return ["--public-data-only", "--base", str(folder / "base.pth"), "--device", "cuda",
            "--data", str(folder / "silent"), "--auxiliary", str(folder / "prepared/auxiliary"),
            "--aux-per-epoch", str(quota), "--output", str(folder / "clean-fit"), "--layers", "all",
            "--train-projection", "--augment", "--shift", "--lr", ".000013", "--batch-size", "6",
            "--epochs", "4", "--seed", "42", "--log-every", "10", "--threads", "1"]


@contextmanager
def training_sources(folder, tier, expected):
    """Bind finetune.main's imports in a dedicated process, restoring the original validator on exit.

    The historical validator reads dev and test transcripts and insists on
    555 silent clips. This strict verifier checks the exact prepared split
    and reviewed dataset digest without opening either panel.
    """
    if __package__:
        from . import pool_schedule
    else:
        import pool_schedule
    folder = folder.resolve()
    require(re.fullmatch(r"[0-9a-f]{64}", expected), "Require the reviewed worker dataset SHA-256")
    base = folder / "base.pth"
    require(base.is_file() and not base.is_symlink(), "Missing stock base")
    with base.open("rb") as stream:
        require(file_digest(stream, "sha256").hexdigest() == BASE, "Expected stock base")
    validator = pool_schedule.validate_sources
    original = sys.argv
    imported = sys.modules.get("pool_schedule")

    def validate(primary, auxiliary):
        require(primary == folder / "silent" and auxiliary == folder / "prepared/auxiliary",
                "Unapproved source directories")
        verify(folder, tier, expected)

    try:
        sys.argv = ["finetune.py", *training_config(folder, tier)]
        sys.modules["pool_schedule"] = pool_schedule
        pool_schedule.validate_sources = validate
        yield
    finally:
        sys.argv = original
        pool_schedule.validate_sources = validator
        if imported is None:
            sys.modules.pop("pool_schedule", None)
        else:
            sys.modules["pool_schedule"] = imported


if __name__ == "__main__":
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    jobs = cli.add_subparsers(dest="step", required=True)
    local = jobs.add_parser("plan")
    local.add_argument("--public", type=Path, default=PUBLIC)
    local.add_argument("--output", type=Path, default=OUTPUT)
    local.add_argument("--link", action="store_true")
    for step in ("prepare", "verify"):
        job = jobs.add_parser(step)
        job.add_argument("--tier", choices=("first", "all"), required=True)
        if step == "prepare":
            job.add_argument("--voiced", type=Path)
            job.add_argument("--workers", type=int, choices=range(1, 5), default=1)
        else:
            job.add_argument("--expected")
    args = cli.parse_args()
    if args.step == "plan":
        result = stage(args.public, args.output, args.link)
    elif args.step == "prepare":
        result = materialize(read_plan(Path.cwd()), Path.cwd(), args.tier, args.voiced, args.workers)
    else:
        result = verify(Path.cwd(), args.tier, args.expected)
    print(encode(result).decode())
