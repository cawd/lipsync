"""Score the fixed camera controls after validating both public reader outputs."""
import argparse
from hashlib import sha256
import json
import math
import os
from pathlib import Path

if __package__:
    from . import camera_study as cam
else:
    import camera_study as cam

phone, depth, session, require = cam.phone, cam.depth, cam.session, cam.require
COUNTS = {"dev":(110,624),"test":(157,895),"reserve":(200,2866),"later":(300,2426)}


def queries(root,domain):
    if domain in phone.SIZES:
        return phone.load_stage(root/"frontier",domain)[1]
    if domain=="reserve":
        return session.split(session.read(root/"reserve/index.json",depth.cohort.INDEX))[1]
    require(domain=="later","Unknown session cohort")
    return depth.cohort.extra_rows(root/"frontier/conversation-mix/continued")


def references(root,domain,rows):
    if domain in phone.SIZES:
        packet,_,answers=phone.layout(root/"frontier/liptype",domain)
        require(sha256(phone.encode(packet)).hexdigest()==phone.INDEX[domain],"Changed local pairing")
        return [answers[r["id"]] for r in rows]
    if domain=="reserve":
        return session.reference_sets(root/"reserve",rows)[0]
    require(domain=="later","Invalid cohort")
    labels=session.read(root/"frontier/conversation-mix/continued/manifest.json",depth.cohort.MANIFEST)[-300:]
    require([r["id"] for r in labels]==[r["id"] for r in rows],"Wrong additional prompts")
    return [r["reference"] for r in labels]


def comparison(domain,rows,refs,tables):
    clusters=[r["user" if domain in phone.SIZES else "session"] for r in rows]
    nwords=[len(session.fusion.beam.ev.words(t)) for t in refs]
    def paired(before,after):
        effect=session.paired.compare(clusters,nwords,before,after)
        effect.update(exact_gained=sum(a==0<b for a,b in zip(after,before,strict=True)),
                      exact_lost=sum(b==0<a for a,b in zip(after,before,strict=True)))
        if domain not in phone.SIZES:
            for k in ("hurt","improved"):
                effect["sessions_"+k]=effect.pop("speakers_"+k)
        return effect
    scores,costs,contrasts={},{},{}
    for name in cam.BASES:
        scores[name],costs[name],contrasts[name]={},{},{}
        for arm,paths in tables[name].items():
            require(len(paths)==len(refs),"Partial query panel")
            scores[name][arm],costs[name][arm]=session.paired.metrics(refs,paths)
        for arm in cam.ARMS:
            first="zero_original" if arm.startswith("zero_") else "original_original"
            if arm!=first:
                contrasts[name][arm+"_vs_"+first]=paired(costs[name][first],costs[name][arm])
        contrasts[name]["edge_edge_vs_reflect_reflect"]=paired(costs[name]["reflect_reflect"],
                                                                costs[name]["edge_edge"])
    vs_stock=paired(costs["stock"]["original_original"],costs["clean"]["edge_edge"])
    interactions={}
    for term in ("zero_edge_vs_zero_original","edge_edge_vs_original_original","reflect_reflect_vs_original_original"):
        interactions[term]=contrasts["clean"][term]["delta_errors"]-contrasts["stock"][term]["delta_errors"]
    return dict(words=sum(nwords),clips=len(rows),groups=len(set(clusters)),scores=scores,
                contrasts=contrasts,clean_edge_vs_stock_original=vs_stock,
                clean_minus_stock_effect=interactions,advance=advances(scores))


def advances(scores):
    after=scores["clean"]["edge_edge"]
    return all(after["errors"]<s["original_original"]["errors"] and
               after["exact"]>=s["original_original"]["exact"] for s in scores.values())


def parse(path,base,domain,rows):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size<=9_000_000,
            "Missing public results")
    raw=path.read_bytes()
    d=json.loads(raw)
    require(set(d)=={"design","device","fit_seconds","total_seconds","predictions"} and
            d["design"]==cam.design(base,domain) and d["device"].startswith("NVIDIA ") and
            0<d["fit_seconds"]<d["total_seconds"]<math.inf,"Wrong method, device or times")
    predictions=cam.clean.unpack(d.pop("predictions"),rows,keys=cam.ARMS)
    return predictions,dict(**d,sha256=sha256(raw).hexdigest())


def score(root,folder,domain):
    rows=queries(root,domain)
    tables,meta={},{}
    for name in cam.BASES:
        tables[name],meta[name]=parse(folder/f"camera-{name}-{domain}.json",name,domain,rows)
    require(meta["stock"]["device"]==meta["clean"]["device"],"Mismatched devices")
    refs=references(root,domain,rows)
    result=comparison(domain,rows,refs,tables)
    require((result["clips"],result["words"])==COUNTS[domain],"Changed queries")
    return dict(domain=domain,metadata=meta,**result)


if __name__=="__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",action="store_true",required=True)
    cli.add_argument("--root",type=Path,default=Path("/tmp/ls5k"))
    cli.add_argument("--folder",type=Path,required=True)
    cli.add_argument("--split",choices=cam.DOMAINS,required=True)
    args=cli.parse_args()
    p=args.folder/f"camera-{args.split}-scores.json"
    require(not p.exists() and not p.is_symlink(),"Use a fresh score output")
    result=score(args.root,args.folder,args.split)
    with p.open("xb") as f:
        f.write(session.encode(result))
    print(args.split,"advance",result["advance"],"interactions",result["clean_minus_stock_effect"])
    for name,table in result["scores"].items():
        print(name," ".join(f'{a} {v["errors"]}/{v["exact"]}' for a,v in table.items()))
