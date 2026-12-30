"""Mac-only, stock, public TaL1 cross-session retrieval with frozen evaluation IDs."""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT/"data/eval5k"
APP = ROOT.parent/"DerivedData/Build/Products/Release/LipSync.app/Contents"
SELECTION = "1a110c27be1d28ab412d603b34106a5fc8976a6b12d1fccd4c03132797c0b24b"
BASE = "8dd66d2c68f01c0f512a669c6b65429b24de411867892b65f079d68913c6cced"
MODEL = "0b92f8ffc044fbc16a9350fbdf6d3f317c7b5e5da3277ec1c732b1b5141a607b"


def verify(path, digest):
    if path.is_symlink() or hashlib.sha256(path.read_bytes()).hexdigest()!=digest:
        raise ValueError("Unverified public data or model")


def role(key):
    m = re.fullmatch(r'TaL1_day([1-6])(?:_no_vid_sync)?_(\d+)_x?sil',key)
    if not m:
        raise ValueError("Not a TaL1 silent clip")
    day, number = map(int,m.groups())
    if day == 1:
        return 'library'
    if day == 6:
        return 'test' if number%2 else 'dev'
    return 'dev' if day < 4 else 'test'


def prepare(source, dest, split):
    verify(SOURCE/'selection.json', SELECTION)
    verify(SOURCE/'base.bin', BASE)
    verify(APP/'Resources/MacReader.safetensors', MODEL)
    inventory = {r['id']:r for r in json.loads((SOURCE/'selection.json').read_bytes())['inputs']
                 if r['group']=='tal' and r['id'].startswith('TaL1_')}
    records = {r['id']:r for path in (SOURCE/'scores').glob('*.json')
               for r in json.loads(path.read_bytes()) if r['id'] in inventory}
    label = {r['id']:r['reference'] for r in json.loads((source/'manifest.json').read_bytes())}
    if len(inventory)!=132 or inventory.keys()!=records.keys():
        raise ValueError('Incomplete study')
    keys = sorted(k for k in inventory if role(k) in ('library',split))
    enrolled = [label[k] for k in keys if role(k)=='library']
    if len(keys)!=79 or len(set(enrolled))!=26 or len(enrolled)!=26:
        raise ValueError("Wrong partition")
    metadata, examples = [], []
    for i,key in enumerate(keys):
        rec = records[key]
        ref = label[key]
        path = source/(key+'.gray')
        verify(path,inventory[key]['sha256'])
        if (hashlib.sha256(ref.encode()).hexdigest()!=inventory[key]['label']
                or rec['hash']!=inventory[key]['sha256'] or len(rec['base']['beams'])!=3):
            raise ValueError('Public identity mismatch')
        pixels = path.read_bytes()
        (dest/f'{i}.gray').write_bytes(pixels)
        library = role(key)=='library'
        metadata.append(dict(index=i,enrollment=library,phrase=ref if library else '',
                             beams=[] if library else rec['base']['beams']))
        examples.append(dict(target=enrolled.index(ref) if ref in enrolled else -1,
                             frames=len(pixels)//7744,ref=ref,beams=rec['base']['beams']))
    if sum(r['target']>=0 for r in examples[26:])!=13:
        raise ValueError("Wrong number of repeats")
    (dest/'repeat.json').write_text(json.dumps(metadata))
    return examples


def replay(source,split):
    with TemporaryDirectory() as temp:
        examples = prepare(source,Path(temp),split)
        env = {k:v for k,v in os.environ.items() if not k.startswith("LIPSYNC_")}
        env.update(LIPSYNC_BENCHMARK=temp,LIPSYNC_STUDY_PROJECTION=str(SOURCE/'base.bin'))
        p = subprocess.run([APP/'MacOS/LipSync','--study-reader','--repeat-study'],env=env,
                           capture_output=True,text=True,check=True,timeout=160)
        results = [json.loads(s.split(' ',1)[1]) for s in p.stdout.splitlines() if s.startswith('repeat-result ')]
        if [r[0] for r in results]!=list(range(26,79)):
            raise ValueError("Missing comparisons")
        for index,choice,alternate,offer,next_offer,lure,*scores in results:
            if len(scores)!=26:
                raise ValueError('Missing score')
            examples[index].update(choice=choice,alternate=alternate,scores=scores,
                                   offer=offer,next_offer=next_offer,lure=lure)
        return examples


def diagnose(examples):
    for row in examples[26:]:
        top,second = sorted(row['scores'],reverse=True)[:2]
        best = row['scores'].index(top)
        if row['target']>=0:
            print(row['target'],row['choice'],best,round(top,3),round(second,3),
                  round(row['frames']/examples[best]['frames'],2),len(row['ref'].split()))
    print('Negative maximum',max(max(r['scores']) for r in examples[26:] if r['target']<0))


def words(text):
    return re.findall(r"\w+",text.casefold())


def edits(ref,hypothesis):
    row = list(range(len(words(hypothesis))+1))
    for i,expected in enumerate(words(ref),1):
        old,row = row,[i]
        for j,observed in enumerate(words(hypothesis),1):
            row.append(min(row[-1]+1,old[j]+1,old[j-1]+int(expected!=observed)))
    return row[-1]


def summarize(examples):
    stats = {"repeat":Counter(),"unrelated":Counter()}
    for r in examples[26:]:
        match = r["choice"]
        offer = r["offer"] if match < 0 else -1
        target = r["target"]
        bucket = stats["repeat" if target>=0 else "unrelated"]
        ref = r["ref"]
        raw = r["beams"]
        current = [examples[match]["ref"],*raw[:2]] if match >= 0 else raw
        phrase = examples[offer]["ref"] if offer>=0 else None
        offered = [current[0],phrase,current[1]] if phrase else current
        trial = [phrase,*current[:2]] if phrase else current
        bucket.update(dict(clips=1,words=len(words(ref)),nearest=int(target==r["scores"].index(max(r["scores"]))),
                           matches=int(match>=0),wrong=int(match>=0 and match!=target),
                           offers=int(offer>=0),wrong_offer=int(offer>=0 and offer!=target),
                           lure=int(r["lure"]>=0),fallback=int(r["alternate"]>=0 or r["next_offer"]>=0)))
        for name,choices in [("raw",raw),("current",current),("suggest",offered),("trial",trial)]:
            costs = [edits(ref,text) for text in choices]
            bucket.update({name:costs[0], name+"_exact":int(costs[0]==0),
                           name+"_best3":min(costs),name+"_found":int(min(costs)==0)})
    return stats


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source',type=Path)
    parser.add_argument('split',choices=['dev','test'])
    args=parser.parse_args()
    os.umask(0o077)
    data = replay(args.source,args.split)
    if args.split=='dev':
        diagnose(data)
    print(json.dumps(summarize(data)))
