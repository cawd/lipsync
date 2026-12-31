"""Public-only, matched enrollment and decoding. No adapters leave this process."""
import argparse
import contextlib
import json
import os
from pathlib import Path

import torch
if __package__:
    from . import frontend_study as front
else:
    import frontend_study as front

paired = front.paired
beam = paired.beam
INDEX = "fc49a479914b8c27e10aed57f08bd5d595ec786cc0cf97e32246073e26518810"
CAMERA = "f685bcae0dc508767f7eba6000fa4077a0e02676aff1318d85f5bcd500fbd058"
RECIPE = ("quick", .00125, False, (), 16)


def group(rows):
    return "soni" if rows[0]["cohort"] == "soni" else "tal"


def donor_map(rows):
    # Rotate within each fixed evaluation cohort. Every donor mouthed the
    # same four phrases. The control changes only who produced the evidence.
    mapping = {}
    for cohort in ("dev", "test"):
        users = sorted({r["user"] for r in rows if r["cohort"] == cohort})
        if len(users) < 2 or set(users) & mapping.keys():
            raise ValueError("Incomplete or overlapping groups")
        mapping.update(zip(users, users[1:]+users[:1]))
    return mapping


def support(rows):
    out = {}
    for r in rows:
        if r["role"] == "fit":
            user = "soni" if r["cohort"] == "soni" else r["user"]
            out.setdefault(user, []).append(r)
    expected = 12 if group(rows) == "soni" else 4
    labels = [tuple(r["reference"] for r in rr) for rr in out.values()]
    held = {r["reference"] for r in rows if r["role"] != "fit"}
    if not labels or len(set(labels)) != 1 or len(set(labels[0])) != expected or held.intersection(labels[0]):
        raise ValueError("Calibration labels disagree or overlap")
    return out


def features(model, rows):
    records = []
    for r in rows:
        path = Path(r["path"])
        if paired.digest(path) != r["sha256"]:
            raise ValueError("Clip changed")
        n, remainder = divmod(path.stat().st_size, 7744)
        if remainder or not 5 <= n <= 375:
            raise ValueError("Invalid frame count")
        records.append((n, path, bytes.fromhex(r["sha256"]), None))
    result = {}
    records.sort(key=lambda r:r[0])
    for i in range(0,len(records),6):
        chunk = records[i:i+6]
        tensor = beam.ev.ft.frontend(model.video, chunk, "cuda")
        for x,(n,path,_,_) in zip(tensor, chunk, strict=True):
            result[str(path)] = x[:n].clone()
    return result


def learn(model, clips, samples):
    from personal_study import fit
    train = []
    for row in samples:
        x = clips[row["path"]]
        y = model.labels(row["reference"]).cuda()
        if len(y) + int((y[1:] == y[:-1]).sum()) > len(x):
            raise ValueError("Invalid alignment")
        train.append((x,y,x))
    with open(os.devnull,"w") as sink, contextlib.redirect_stdout(sink):
        return fit(model, train, range(len(train)), RECIPE)["proj_encoder.weight"]


@torch.inference_mode()
def predict(model, clips, rows, weights, width):
    outputs = []
    # Each batch can contain different users. The hook substitutes the
    # corresponding projection per row and leaves the base weights untouched.
    for i in range(0,len(rows),6):
        batch = rows[i:i+6]
        inputs = [(clips[r["path"]], None) for r in batch]
        if weights:
            projections = torch.stack([weights[r["user"]] for r in batch])
            def project(layer, args, _result):
                value = args[0].bmm(projections.transpose(1,2))
                return value if layer.bias is None else value + layer.bias
            hook = model.video.proj_encoder.register_forward_hook(project)
        try:
            outputs.extend(beam.predict(model, [(inputs,[])], width))
        finally:
            if weights:
                hook.remove()
    return outputs


def evaluate(model, rows, name, view):
    clips = features(model,rows)
    groups = support(rows)
    adapters = {u:learn(model, clips, rr) for u, rr in groups.items()}
    strategies = [("base", {}, 6)]
    if view == "tal":
        mapping = donor_map(rows)
        strategies.append(("other", {u:adapters[v] for u,v in mapping.items()}, 6))
    else:
        adapters = {r["user"]:adapters["soni"] for r in rows}
    strategies += [("adapt", adapters, 6), ("fast", adapters, 3)]
    results = {}
    for role in (("dev","test","reserved") if view == "tal" else ("check",)):
        held = sorted([r for r in rows if r["role"] == role],key=lambda r:len(clips[r["path"]]))
        refs = [r["reference"] for r in held]
        users = [r["user"] for r in held]
        counts = [len(beam.ev.words(r)) for r in refs]
        stats, costs = {}, {}
        for key, weights, width in strategies:
            answers = predict(model, clips, held, weights, width)
            stats[key], costs[key] = paired.metrics(refs, answers)
            print(json.dumps(dict(model=name,view=view,role=role,key=key,**stats[key])),flush=True)
        comparisons = {}
        for after, before in (("adapt","base"),("adapt","other"),("fast","adapt")):
            if before in costs:
                comparisons[after+"_vs_"+before] = paired.compare(users,counts,costs[before],costs[after])
        results[role] = dict(scores=stats, paired=comparisons, costs=costs)
    return results


def run(name, task):
    from avsr import Recognizer
    torch.set_num_threads(1)
    base, prior, camera = map(Path, ("base.pth","prior.pt","camera.pt"))
    index = Path("few/index.json")
    if paired.digest(index) != INDEX or paired.digest(base) != paired.BASE:
        raise ValueError("Wrong public cohort or starting model")
    os.environ["LIPSYNC_MODEL"] = str(base)
    model = Recognizer(training=True)
    if name != "stock":
        if paired.digest(prior) != paired.PUBLIC_PRIOR:
            raise ValueError("Wrong prior")
        front.apply_updates(model.video,front.load_updates(prior,base))
    if name == "camera":
        if paired.digest(camera) != CAMERA:
            raise ValueError("Wrong frontend")
        front.restore(model.video,camera,name)
    model.video.requires_grad_(False).eval().cuda()
    rows = json.loads(index.read_bytes())
    result = {}
    for view in (("tal",) if task=="tal" else ("native","smoothed")):
        subset = [r for r in rows if r["view"] == view]
        result[view] = evaluate(model, subset, name, view)
    if task == "soni":
        held = [r for r in rows if r["view"]=="native" and r["role"]=="check"]
        held.sort(key=lambda r:Path(r["path"]).stat().st_size)
        result["crop_change"] = {key:paired.compare(
            [r["user"] for r in held], [len(beam.ev.words(r["reference"])) for r in held],
            result["native"]["check"]["costs"][key],result["smoothed"]["check"]["costs"][key])
            for key in ("base","adapt","fast")}
    target = Path(name+"-"+task+".json")
    with target.with_suffix(".partial").open("x") as out:
        json.dump(result,out)
    target.with_suffix(".partial").rename(target)
    print("Complete",name,task,flush=True)


if __name__=="__main__":
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",action="store_true",required=True)
    cli.add_argument("model",choices=["prior","stock","camera"])
    cli.add_argument("task",choices=["tal","soni"])
    args=cli.parse_args()
    os.umask(0o077)
    run(args.model,args.task)
