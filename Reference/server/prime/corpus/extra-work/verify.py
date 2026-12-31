import json,re,hashlib,math,sys,pathlib,collections
from pathlib import Path
def norm(s):
 return re.sub('[^a-z0-9]','',s.lower())
def digest(p):return hashlib.sha256(p.read_bytes()).hexdigest()
work=Path(__file__).resolve().parent
out=work.parent/'prime-extra'
catalog={}
for k in json.loads((work/'selected.json').read_text()):
 cat=json.loads((work/f'{k}.labels').read_text())
 assert len(cat)==50
 for key,row in cat.items():
  assert key.startswith('train_') and int(key[6:])//50+1==int(k)
  catalog[key]=row
assert len(catalog)==400
seen=set();prompts=set();pixels=set()
for folder in ['ls5k/soni','ls-soni-test','ls-soni-fit','ls-fullface','ls5k/prime-train']:
 base=Path('/tmp')/folder
 for r in json.loads((base/'manifest.json').read_text()):
  seen.add(r['id']);prompts.add(norm(r['reference']))
  pixels.add(digest(base/(r['id']+'.gray')))
assert len(seen)==len(prompts)==len(pixels)==1524
rows=json.loads((out/'manifest.json').read_text())
metrics={r['id']:r for r in map(json.loads,(work/'metrics.jsonl').read_text().splitlines())}
sessions=collections.Counter()
for r in rows:
 assert set(r)=={'id','reference'}
 k=r['id']; row=catalog[k]; metricsrow=metrics[k]
 assert r['reference']==row['transcript']
 assert k not in seen and norm(r['reference']) not in prompts
 f=out/(k+'.gray')
 assert f.stat().st_size==7744*metricsrow['output_frames']
 assert abs((row['end']-row['start'])*25-metricsrow['output_frames'])<2
 sha=digest(f);assert sha not in pixels
 seen.add(k);prompts.add(norm(r['reference']));pixels.add(sha)
 sessions[int(k[6:])//50+1]+=1
if len(sys.argv)>1:
 assert len(rows)>=int(sys.argv[1])
 assert {p.name for p in out.glob('*.gray')}=={r['id']+'.gray' for r in rows}
 (work/f'verified-{len(rows)}.json').write_text(json.dumps(rows,indent=2))
print(len(rows),'verified unique new',len(sessions),'sessions',sum(r['tracked_frames'] for r in metrics.values()),sum(r['sampled_frames'] for r in metrics.values()),sum(r['output_frames'] for r in metrics.values()))
