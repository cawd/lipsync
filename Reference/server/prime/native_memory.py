"""Run isolated on-Mac recognition of public repeats with a frozen reader.

No lookup of personal examples or vocabulary. Only aggregate performance is
printed. Raw hypotheses never enter the Mac's correction database.
"""
import argparse
from collections import Counter
import json
import os
from pathlib import Path
from statistics import median
import subprocess
from tempfile import TemporaryDirectory

if __package__:
    from . import open_memory as study, repeat_replay as repeat
else:
    import open_memory as study, repeat_replay as repeat


def run(folder, reader, n, count):
    env = {k:v for k,v in os.environ.items() if not k.startswith('LIPSYNC_')}
    env.update(LIPSYNC_BENCHMARK=str(folder))
    if reader == 'stock':
        repeat.verify(repeat.SOURCE/'base.bin', repeat.BASE)
        env['LIPSYNC_STUDY_PROJECTION'] = str(repeat.SOURCE/'base.bin')
    elif reader == 'Quick':
        env['LIPSYNC_STUDY_READER'] = reader
    else:
        raise ValueError('Expected a frozen public reader')
    proc = subprocess.run([repeat.APP/'MacOS/LipSync','--study-reader','--memory-study'],
                          env=env,capture_output=True,text=True,timeout=240)
    if proc.returncode:
        raise ValueError(f'Native study stopped ({proc.returncode}) after {proc.stdout.count("memory-result ")} items')
    rows = [json.loads(s.split(' ',1)[1]) for s in proc.stdout.splitlines() if s.startswith('memory-result ')]
    if [r['index'] for r in rows]!=list(range(n,n+count)) or any(len(r['removing'])!=n for r in rows):
        raise ValueError('Incomplete leave-one-out study')
    return rows


def score(labels, refs, records):
    counts = Counter()
    for target, rec in zip(refs, records, strict=True):
        top = rec['beams'][0]
        expected = labels.index(target) if target in labels else -1
        repeatable = expected >= 0
        raw = repeat.edits(target,top)
        counts.update(queries=1, words=len(repeat.words(target)), raw=raw, raw_exact=int(raw==0),
                      repeats=int(repeatable), nearest=int(repeatable and rec['nearest']==expected))
        for k in ('legacy','automatic','manual'):
            picked = rec[k]
            if not -1<=picked<len(labels):
                raise ValueError('Invalid memory index')
            error = repeat.edits(target,labels[picked]) if picked!=-1 else raw
            counts.update({k:error,k+'_exact':int(error==0),k+'_hurt':int(error>raw),
                           k+'_wrong':int(picked!=-1 and picked!=expected),
                           k+'_hit':int(repeatable and expected==picked)})
        # When no enrolled phrase is correct, the full index is the control.
        removed = rec['removing'][expected] if repeatable else rec['automatic']
        if not -1<=removed<len(labels) or (repeatable and removed==expected):
            raise ValueError('Invalid omission')
        counts.update(negative=int(removed!=-1))
    return counts


def novel(folder, plan, reader):
    """First 96 different phrases form a full library. Never reveal check text."""
    if __package__:
        from . import conversation_pack as pack
    else:
        import conversation_pack as pack
    repeat.verify(repeat.APP/'Resources/MacReader.safetensors', repeat.MODEL)
    summary = pack.verify(folder, pack.read_plan(plan)["sessions"], 624)
    if summary["dataset_sha256"] != "9612ed74a220dc80b1f6e227eaff298f43aacc4c394c5ce41f1e9ec595e4cdbb":
        raise ValueError("Wrong short utterances")
    rows = json.loads((folder/'manifest.json').read_bytes())
    enrolled, checks = rows[:96], rows[-300:]
    labels = [row["reference"] for row in enrolled]
    targets = [row["reference"] for row in checks]
    if len({tuple(repeat.words(val)) for val in labels + targets}) != len(labels + targets):
        raise ValueError("Not a negative control")
    def sessions(batch):
        return {int(row["id"].split("_")[1]) // 50 for row in batch}
    if sessions(enrolled) & sessions(checks):
        raise ValueError("Expected disjoint sessions")
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        manifest = []
        for i, row in enumerate(enrolled + checks):
            (root / f"{i}.gray").symlink_to((folder / (row["id"]+".gray")).resolve())
            manifest.append(dict(index=i, beams=[], enrollment=i < len(labels),
                                 phrase=labels[i] if i < len(labels) else ""))
        (root/"repeat.json").write_text(json.dumps(manifest))
        results = run(root, reader, len(labels), len(targets))
    counts = score(labels, targets, results)
    return dict(source=summary["dataset_sha256"], reader=reader, library=len(labels),
                sessions=len(sessions(checks)), counts=dict(counts),
                median_match_ms=median(r["matchMS"] for r in results[1:]),
                any_omission_triggers=sum(any(i >= 0 for i in r["removing"]) for r in results))


def check(data,split,reader,corpus):
    repeat.verify(repeat.APP/'Resources/MacReader.safetensors', repeat.MODEL)
    if corpus=='phone':
        refs, inventory, groups = study.phone(data, split)
    else:
        groups = {'tal':(None,None)}
    totals = Counter()
    timings, costs, speakers = [], [], {}
    for person,(examples,held) in sorted(groups.items()):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            if corpus=='phone':
                if not held:
                    continue
                labels = [refs[k] for k in examples]
                queries = [refs[k] for k in held]
                meta = []
                for i,key in enumerate(examples+held):
                    source = data/(key+'.gray')
                    repeat.verify(source,inventory[key]['sha256'])
                    (root/f'{i}.gray').symlink_to(source.resolve())
                    enrolled = i<len(labels)
                    meta.append(dict(index=i,enrollment=enrolled,phrase=labels[i] if enrolled else '',beams=[]))
            else:
                rows = repeat.prepare(data,root,split)
                labels = [r['ref'] for r in rows[:26]]
                queries = [r['ref'] for r in rows[26:]]
                meta = json.loads((root/'repeat.json').read_bytes())
                for row in meta:
                    row['beams'] = []
            (root/'repeat.json').write_text(json.dumps(meta))
            result = run(root,reader,len(labels),len(queries))
            counts = score(labels,queries,result)
            speakers[person] = dict(counts)
            totals.update(counts)
            timings.extend(r['ms'] for r in result[1:])
            costs.extend(r['matchMS'] for r in result[1:])
            print('Completed', person, len(result), flush=True, file=__import__('sys').stderr)
    def timing(items):
        return dict(n=len(items),median=round(median(items),3),p95=round(sorted(items)[int(.95*len(items))],3))
    return dict(reader=reader,split=split,corpus=corpus,totals=dict(totals),by_speaker=speakers,
                inference_and_match_ms=timing(timings),match_ms=timing(costs))


if __name__ == '__main__':
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('source',type=Path)
    ap.add_argument('split',choices=['dev','test','novel'])
    ap.add_argument('--plan',type=Path)
    ap.add_argument('--reader',default='Quick',choices=['stock','Quick'])
    ap.add_argument('--corpus',default='phone',choices=['phone','tal'])
    args = ap.parse_args()
    if args.split == 'novel':
        if args.plan is None or args.corpus != 'phone':
            ap.error('The novel control requires --plan and no --corpus override')
        print(json.dumps(novel(args.source, args.plan, args.reader)))
    else:
        print(json.dumps(check(args.source, args.split, args.reader, args.corpus)))
