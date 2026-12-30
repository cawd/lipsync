"""Fixed public timing audit. Offline NumPy only, with no fitting of a speech reader.

    python -B server/prime/timing_audit.py --public-data-only --public /tmp/ls5k

Only the final 300 rows of continued/manifest.json are measured. No examples
are discarded. Use the original training-session JSONs and extraction receipts
to reconstruct frame selection, never query transcripts from the reserve.
The primary measure is the more active 200 ms edge relative to the clip mean.
Whole-clip motion, contrast, moving width and residual translation checks
are exploratory. The clips contain no context outside the published
intervals, so a missing segment cannot be proven. Only aggregates are written.
"""
import argparse
from hashlib import sha256
import json
from pathlib import Path

import numpy as np

if __package__:
    from . import conversation_crop as crop, conversation_pack as pack
else:
    import conversation_crop as crop
    import conversation_pack as pack

require = pack.require
COHORT = "9612ed74a220dc80b1f6e227eaff298f43aacc4c394c5ce41f1e9ec595e4cdbb"
MANIFEST = "93214e488c7fc19fc039c0f0d32fd55c25cebe656b8e0c79fcc3494ef301a868"
INVENTORY = "4c8f71d1921c44a09d3e2b1e3ac8026621b3875eb038c5402689ff9f9d3ff571"
ERRORS = {
    "prior": "be1c741793aa578ec39b2e8253a57b6f159de3125bf6104d3fec51761db71ae8",
    "specialist": "0ed732dd8cb048066c49e0e1c7d589fbfa84d007dbfa8c5d5e5c336531c81d10",
    "treatment": "92d93ce231a95ff61dcaab707c144d44b79e96c0694b71bfba6ed0531f43a0bb",
}


def checked(path, expected):
    require(path.is_file() and not path.is_symlink(), "Missing public audit input")
    raw = path.read_bytes()
    require(sha256(raw).hexdigest() == expected, "Public data or order changed")
    return raw


def side_translation(frames):
    """RMS translation in the side strips. A proxy for small residual shifts.

    A two-variable Lucas-Kanade fit with an intensity offset per frame pair.
    Regularize weakly textured areas by one grayscale level per pixel. Skin
    motion and shading also contribute. This cannot isolate tracker error.
    """
    strips = np.stack((frames[:, 27:61, :14], frames[:, 27:61, -14:]), axis=1).astype(np.float32)
    mid = (strips[1:] + strips[:-1]) * .5
    dx = (mid[:, :, 1:-1, 2:] - mid[:, :, 1:-1, :-2]) * .5
    dy = (mid[:, :, 2:, 1:-1] - mid[:, :, :-2, 1:-1]) * .5
    dt = np.diff(strips[:, :, 1:-1, 1:-1], axis=0)

    def centered(x):
        flat = x.reshape(len(x), -1)
        return flat - flat.mean(axis=1, keepdims=True)

    gx, gy, gt = map(centered, (dx, dy, dt))
    a = (gx*gx).mean(axis=1) + 1
    b = (gx*gy).mean(axis=1)
    c = (gy*gy).mean(axis=1) + 1
    u, v = (gx*gt).mean(axis=1), (gy*gt).mean(axis=1)
    det = a*c - b*b
    return float(np.sqrt(np.mean(((c*u - b*v)**2 + (a*v - b*u)**2) / det**2)))


def moving_width(profile):
    """Width in pixels containing the central 80% of horizontal motion mass.

    Varies with articulation and cheek motion as well as apparent mouth size.
    """
    if not profile.any():
        return 0.
    cumulative = np.cumsum(profile, dtype=np.float64)
    targets = cumulative[-1] * np.array([.1, .9])
    i = np.searchsorted(cumulative, targets)
    x = i + 1 - (cumulative[i] - targets) / profile[i]
    return x[1] - x[0]


def motion(frames):
    """Relative lip activity at both ends. Only raw 25 Hz 88x88 frames are needed."""
    require(frames.shape[1:] == (88, 88) and len(frames) > 11, "Incomplete public video")
    band = frames[:, 28:60].astype(np.float32)
    delta = np.abs(np.diff(band, axis=0))
    center = delta[:, :, 16:72].mean(axis=(1, 2))
    sides = (delta[:, :, :12].mean(axis=(1, 2)) + delta[:, :, -12:].mean(axis=(1, 2))) / 2
    activity = np.maximum(center - sides, 0).astype(np.float64)
    mean = activity.mean()
    # Five consecutive changes span 200 ms. Normalize by the whole clip, so
    # the same measurement can be used on a new camera without enrollment.
    start = activity[:5].mean() / mean if mean > 0 else 0.
    end = activity[-5:].mean() / mean if mean > 0 else 0.
    position = (np.arange(len(activity)) + .5) / len(activity)
    centroid = np.average(position, weights=activity) if mean > 0 else .5
    # Sensitivity to gain. This ratio is invariant under a uniform intensity
    # rescaling without saturation, but still depends on lighting and pose.
    contrast = float(band[:, :, 16:72].std(axis=(1, 2)).mean())
    columns = np.maximum(delta.mean(axis=(0, 1)) - sides.mean(), 0)
    return dict(edge=max(start, end), start=start, end=end, centroid=centroid,
                centroid_offset_ms=(centroid-.5) * len(activity) * 40,
                moving_width_px=moving_width(columns), side_shift_px=side_translation(frames),
                contrast=contrast, relative_activity=mean / contrast if contrast > 0 else 0.,
                lip_activity=mean, side_activity=float(sides.mean()))


def clock(key, pick, note):
    """Rebuild the exact source and output clocks from the pinned training metadata."""
    _, _, start, end, _ = pick
    first, stop = ((n * 30 + 999) // 1000 for n in (start, end))
    n = note["source_frames"]
    clipped = stop - first - n
    require(clipped == 0 or (clipped == 1 and int(key[-5:]) % 50 == 49),
            "Annotated source span disagrees with video receipt")
    times = np.arange(first, first+n) / 30
    selected = crop.timeline(times)
    track = note["tracking"]
    require(len(selected) == track["frames"] == note["frames"] and n == track["source_frames"],
            "Resampling mismatch")
    return dict(seconds=(end-start)/1000, clipped=clipped,
                start_ms=1000*times[selected[0]]-start, end_ms=end-1000*times[selected[-1]],
                frames=len(selected), probes=track["probes"], detections=track["detections"])


def observations(public, study):
    folder = study / "continued"
    rows = json.loads(checked(folder / "manifest.json", MANIFEST))
    inventory = json.loads(checked(folder / "inventory.json", INVENTORY))
    plan = pack.read_plan(public / "conversation/plan.json")["sessions"]
    sessions = {s["session"]: s for s in plan}
    picks = {pack.key(s["session"], p[0]): p for s in plan for p in s["picks"]}
    notes = {r["id"]: r for s in inventory for r in s["rows"]}
    require(len(rows) == 624, "Expected the full continued study")
    used = {int(r["id"][-5:]) // 50 + 1 for r in rows[-300:]}
    require(len(used) == 26 and not used.intersection(int(r["id"][-5:]) // 50 + 1 for r in rows[:300]),
            "Wrong session split")
    labels = {}
    for n in sorted(used):
        source, = (r for r in inventory if r["session"] == n)
        require((source["plan_sha256"], source["recipe"], source["task_sha256"])
                == (pack.PLAN, crop.RECIPE, crop.TASK_SHA), "Changed crop pipeline")
        raw = checked(public / f"reserve/silent_train_{n:03}.json", sessions[n]["json_sha256"])
        group = json.loads(raw)
        require(list(group) == [pack.key(n, i) for i in range(50)], "Changed official timestamps")
        labels.update(group)
    data = []
    for r in rows[-300:]:
        key = r["id"]
        pick, note, label = picks[key], notes[key], labels[key]
        require(pick == pack.cue(pick[0], label) and label["transcript"] == r["reference"],
                "Original cue mismatch")
        timing = clock(key, pick, note)
        raw = checked(folder / (key + ".gray"), note["sha256"])
        require(len(raw) == 7744 * timing["frames"], "Unexpected video length")
        frames = np.frombuffer(raw, np.uint8).reshape(-1, 88, 88)
        data.append(dict(session=int(key[-5:]) // 50 + 1, words=pick[1], **timing, **motion(frames)))
    return {k: np.array([r[k] for r in data]) for k in data[0]}


def read_errors(study, data):
    results = {}
    groups, words = data["session"].tolist(), data["words"].tolist()
    require(len(groups) == 300 and sum(words) == 2426, "Unexpected denominator")
    for name, digest in ERRORS.items():
        report = json.loads(checked(study / ("short-" + name + ".json"), digest))
        row = report["all"]
        require(report["cohort"] == COHORT and report["arm"] == name
                and row["sessions"] == groups and row["counts"] == words, "Mismatched score order")
        for mode in ("zero", "unique24"):
            errors, scores = row["errors"][mode], row["scores"][mode]
            require(len(errors) == 300 and sum(errors) == scores["errors"]
                    and errors.count(0) == scores["exact"] and scores["words"] == sum(words),
                    "Incomplete word error record")
            results[f"{name}_{mode}"] = errors
    return list(results), np.array(list(results.values())).T


def rank(x):
    _, inverse, counts = np.unique(x, return_inverse=True, return_counts=True)
    return (counts.cumsum() - counts / 2)[inverse]


def held_session_gain(features, y, session, words, baseline=()):
    """Compare weighted linear fits using leave-one-session-out squared loss.

    With no baseline features, the comparison is to the training-set mean.
    No references, duration, or session indicators are used as predictors.
    """
    base = np.column_stack([np.ones(len(session)), *baseline])
    extended = np.column_stack([base, *features])
    loss = np.zeros((2, y.shape[1]))
    for group in np.unique(session):
        test = session == group
        train = ~test
        w = np.sqrt(words[train, None])
        for i, design in enumerate((base, extended)):
            coef = np.linalg.lstsq(w * design[train], w * y[train], rcond=None)[0]
            delta = y[test] - design[test] @ coef
            loss[i] += (words[test, None] * delta**2).sum(axis=0)
    return 1 - loss[1] / loss[0]


def association(activity, errors, session, words, duration, draws=4000):
    """Word-weighted linear association within session, controlling for length.

    Use categorical word counts and log duration as nuisance covariates.
    Bootstrap entire sessions, retaining the same six paired outcomes.
    """
    groups = np.unique(session)
    y = errors / words[:, None]
    raw = np.array([np.corrcoef(rank(activity), rank(col))[0, 1] for col in y.T])
    controls = np.column_stack([np.log(duration), *(words == k for k in np.unique(words)[1:])])
    x = (activity - activity.mean()) / activity.std()
    all_columns = np.column_stack((controls, x, y))
    gain = held_session_gain([activity], y, session, words)
    moments = []
    for g in groups:
        test = session == g
        part, weights = all_columns[test], words[test]
        centered = part - np.average(part, weights=weights, axis=0)
        moments.append((centered.T * weights) @ centered)

    moments = np.stack(moments)
    rng = np.random.default_rng(42)
    weights = rng.multinomial(len(groups), np.ones(len(groups))/len(groups), size=draws)
    combined = np.vstack((np.ones(len(groups)), weights)) @ moments.reshape(len(groups), -1)
    combined = combined.reshape(-1, *moments.shape[1:])
    n = controls.shape[1]
    # Partial out the remaining controls for each session resample.
    a, b = combined[:, :n, :n], combined[:, :n, n:]
    residual = combined[:, n:, n:] - b.transpose(0, 2, 1) @ np.linalg.pinv(a, hermitian=True) @ b
    slopes = 100 * residual[:, 0, 1:] / residual[:, 0, 0, None]
    partial_r2 = residual[0, 0, 1:]**2 / (residual[0, 0, 0] * residual[0].diagonal()[1:])
    limits = np.percentile(slopes[1:], [2.5, 97.5], axis=0)
    return [dict(spearman=raw[i], adjusted_pp_per_sd=slopes[0, i],
                 interval=limits[:, i].tolist(), partial_r2=partial_r2[i],
                 loso_squared_error_gain=gain[i]) for i in range(y.shape[1])]


def audit(public):
    study = public / "frontier/conversation-mix"
    data = observations(public, study)
    names, errors = read_errors(study, data)
    words, session = data["words"], data["session"]

    def describe(mask):
        return dict(clips=int(mask.sum()), words=int(words[mask].sum()),
                    errors=dict(zip(names, errors[mask].sum(axis=0).tolist())))

    def results(x):
        return dict(zip(names, association(x, errors, session, words, data["seconds"])))

    active = data["edge"] >= 1
    signals = ("edge", "lip_activity", "side_activity", "relative_activity",
               "moving_width_px", "side_shift_px")
    measures = ("seconds", "start_ms", "end_ms", "start", "end", "centroid",
                "centroid_offset_ms", "contrast", *signals)
    additional = held_session_gain([data[k] for k in ("edge", "moving_width_px", "side_shift_px")],
                                   errors / words[:, None], session, words,
                                   baseline=[data["relative_activity"]])
    return dict(sessions=len(np.unique(session)), all=describe(np.ones(len(words), dtype=bool)),
                frames=int(data["frames"].sum()), natural_end_short=int(data["clipped"].sum()),
                probes=int(data["probes"].sum()), detections=int(data["detections"].sum()),
                start_active=int((data["start"] >= 1).sum()), end_active=int((data["end"] >= 1).sum()),
                flat=int((data["lip_activity"] == 0).sum()), active_edge=describe(active),
                quiet_edges=describe(~active),
                p10_median_p90={k: np.percentile(data[k], [10, 50, 90]).tolist() for k in measures},
                sd={k: data[k].std() for k in signals},
                loso_gain_adding_edge_width_shift_to_relative_activity=dict(zip(names, additional)),
                **{k: results(data[k]) for k in signals})


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", required=True, action="store_true")
    cli.add_argument("--public", type=Path, default=Path("/tmp/ls5k"))
    options = cli.parse_args()
    print(json.dumps(audit(options.public), indent=2, allow_nan=False))
