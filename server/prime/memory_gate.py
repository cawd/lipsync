"""Offline evaluation of open-set retrieval. The simulated library is not a decoder lexicon."""
import argparse
from collections import Counter
from dataclasses import dataclass
import json
import math
from pathlib import Path
import re

if __package__:
    from . import open_memory as study
    from .repeat_replay import edits, words
else:
    import open_memory as study
    from repeat_replay import edits, words

SOURCE = Path(__file__).resolve().parents[1]/"data/prime-pilot/pooled"
MARKERS = set("""no not never none without cannot cant dont wont zero one two three four five six seven
eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty
thirty forty fifty sixty seventy eighty ninety hundred thousand million billion trillion half quarter
minus negative percent""".split())


def markers(text):
    return [x for x in re.findall(r"[a-z0-9']+", text.lower().replace("’","'"))
            if x in MARKERS or x.endswith("n't") or any(c.isdigit() for c in x)]


def anchored(a,b):
    left = set(b[:(len(b)+1)//2])
    right = set(b[(len(b)+1)//2:])
    return any(w in left and len(w)>=4 and any(t!=w and t in right and len(t)>=4 for t in a[i+1:])
               for i,w in enumerate(a))


@dataclass(frozen=True)
class Evidence:
    text: str
    sim: float
    ratio: float
    support: bool
    agrees: bool
    anchors: bool
    length: int
    gap: float
    cost: float
    avg: float
    fragile: bool
    duration: int


def evidence(library,q):
    paths=q["paths"]
    target_cost,*losses=q["ctc"]
    rows=[]
    for text,n,frames,sim,cost in zip(library["phrases"],library["pieces"],library["lengths"],
                                      q["similarity"],losses,strict=True):
        terms=words(text)
        if not all(map(math.isfinite,(sim,cost,target_cost,q['peaks']))) or min(n,frames,q["frames"])<1:
            raise ValueError("Invalid evidence")
        ratio=min(q['frames'],frames)/max(q['frames'],frames)
        # No new whole-phrase override on minimal pairs, single-word changes or introductions.
        fragile = (edits(text, paths[0]) == 1 or
                   any('my name is ' in p.casefold() for p in (text, paths[0])))
        rows.append(Evidence(text,sim,ratio,any(words(p)==terms for p in paths),
                             markers(text)==markers(paths[0]),any(anchored(words(p),terms) for p in paths),
                             len(terms),(cost-target_cost)/n,(cost-q["peaks"])/n,cost/n,fragile,q["frames"]))
    return rows


def read(file,split):
    if study.digest(SOURCE/"liptype-manifest.json") != study.MANIFEST or study.digest(SOURCE/"liptype-valid.json") != study.VALID:
        raise ValueError("Unexpected public source")
    refs={r['id']:r['reference'] for r in json.loads((SOURCE/"liptype-valid.json").read_bytes())}
    partitions=study.groups(refs,refs,split)
    observed=json.loads(file.read_bytes())
    if set(map(int,observed))!=partitions.keys():
        raise ValueError("Unpaired study users")
    queries=[]
    for u,(library,held) in sorted(partitions.items()):
        result=observed[str(u)]
        if (result["samples"]!=library or result["phrases"]!=[refs[i] for i in library]
                or [q['id'] for q in result["queries"]]!=held):
            raise ValueError("Unexpected library or queries")
        for q in result["queries"]:
            entries=evidence(result,q)
            t=refs[q["id"]]
            if sum(r.text==t for r in entries)!=1:
                raise ValueError("Query is not a cross-take repeat")
            queries.append((u,t,q['paths'],entries))
    return queries


def ranked(entries):
    return sorted((r for r in entries if r.ratio>=.60),key=lambda r:-r.sim)


def old(rows):
    if not rows:return None
    r=rows[0]
    if r.agrees and r.sim>=(.72 if r.support else .76) and (len(rows)==1 or r.sim-rows[1].sim>=.055):
        return r


def recover(rows, *, offer=False):
    current=old(rows)
    if current or not rows:
        return current
    r=rows[0]
    if (not r.agrees or r.fragile or r.ratio<.68 or r.duration<24 or
            not 3<=r.length<=24 or r.sim<.48):
        return None
    lead=r.sim-rows[1].sim if len(rows)>1 else 0
    # Use absolute thresholds when the personal library is too small
    # for a meaningful nearest-rival comparison.
    if (r.sim>=.58 and r.cost<=3.5 and r.gap<=2.5 and
            (len(rows)==1 or lead>=.08)):
        return r
    if len(rows)>=6 and r.sim>=.53 and lead>=.125 and r.cost<=4.7 and r.gap<=3.5:
        return r
    if offer and ((lead>=.10 and r.cost<=6) or (r.sim>=.60 and r.cost<=5 and
                  (len(rows)==1 or lead>=.055))):
        return r


def controls(file,choose):
    data=json.loads(file.read_bytes())
    if len(data)!=26:
        raise ValueError("Missing control groups")
    totals=Counter()
    for name,batch in data.items():
        for q in batch["queries"]:
            pick=choose(ranked(evidence(batch,q)))
            key=name if name in ("native","smoothed") else "tal"
            totals[key]+=1
            totals[key+"_activated"]+=int(pick is not None)
    if [totals[k] for k in ("native","smoothed","tal")]!=[100,100,288]:
        raise ValueError("Unexpected control corpus")
    return dict(totals)


def metrics(data,choose):
    counts=Counter()
    for user,t,paths,examples in data:
        rows=ranked(examples)
        top=paths[0]
        pick=choose(rows)
        missing=choose([r for r in rows if r.text!=t])
        raw=edits(t,top)
        first=edits(t,pick.text) if pick else raw
        negative=edits(t,missing.text) if missing else raw
        counts.update(queries=1,words=len(words(t)),raw=raw,baseline_exact=int(raw==0),errors=first,exact=int(first==0),
                      retrieved=int(pick is not None and pick.text==t),wrong=int(pick is not None and pick.text!=t),
                      hurt=int(first>raw),negative=int(missing is not None),negative_errors=negative,
                      negative_hurt=int(negative>raw),negative_exact=int(negative==0),
                      top1=int(bool(rows) and rows[0].text==t),
                      top3=int(t in [r.text for r in rows[:3]]))
    return dict(counts)


def quantiles(data):
    points={}
    for _user,t,paths,examples in data:
        rows=ranked(examples)
        for key,source in [("positive",rows),("negative",[r for r in rows if r.text!=t])]:
            if not source:continue
            r=source[0]
            if key=="positive" and r.text!=t:continue
            records=dict(sim=r.sim,gap=r.gap,cost=r.cost,avg=r.avg,margin=r.sim-source[1].sim if len(source)>1 else 1,
                         ratio=r.ratio)
            for name,value in records.items():points.setdefault(key+' '+name,[]).append(value)
    return {k:[round(sorted(v)[round((len(v)-1)*q)],3) for q in (0,.05,.25,.5,.75,.95,1)] for k,v in points.items()}


if __name__=="__main__":
    args=argparse.ArgumentParser(description=__doc__)
    args.add_argument("folder",type=Path)
    args.add_argument("--holdout", action="store_true")
    opt=args.parse_args()
    split = "test" if opt.holdout else "dev"
    results={}
    for name in ("stock","mixed"):
        data=read(opt.folder/f"memory-{name}-{split}.json",split)
        results[name]={}
        for arm,choose in [("previous",old),("candidate",recover),("offer",lambda rr:recover(rr,offer=True))]:
            score=metrics(data,choose)
            if opt.holdout:
                score["controls"]=controls(opt.folder/f"negatives-{name}.json",choose)
            results[name][arm]=score
    print(json.dumps(results))
