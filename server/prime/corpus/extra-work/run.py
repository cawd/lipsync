from pathlib import Path
import hashlib,json,threading,concurrent.futures,re,subprocess,sys,datetime
work=Path.cwd()
out=work.parent/'prime-extra'
def norm(txt):return re.sub('[^a-z0-9]','',txt.lower())
def digest(p):return hashlib.sha256(p.read_bytes()).hexdigest()
def now():return datetime.datetime.now().isoformat(timespec='seconds')

sessions=[int(k) for k in json.load(open('selected.json'))]
seen=set();text=set();hashes=set()
for folder in ['ls5k/soni','ls-soni-test','ls-soni-fit','ls-fullface','ls5k/prime-train']:
 base=Path('/tmp')/folder
 for row in json.loads((base/'manifest.json').read_text()):
  seen.add(row['id']);text.add(norm(row['reference']))
  path=base/(row['id']+'.gray')
  if path.is_file():hashes.add(digest(path))
print(now(),'preexisting prompts',len(text),'hashes',len(hashes),flush=True)
allrows=[]
for k in sessions:
 labels=json.load(open(f'{k}.labels'))
 for key,row in labels.items():
  assert re.fullmatch(r'train_\d{5}',key) and int(key[-5:])//50==k-1
  start,end=row['start'],row['end'];prompt=norm(row['transcript'])
  if not .2<=end-start<=15 or key in seen or not prompt or prompt in text:
   print('Excluded',key,'duration' if not .2<=end-start<=15 else 'duplicate',flush=True);continue
  seen.add(key);text.add(prompt)
  allrows.append((end-start,key,k,start,end,row['transcript']))
allrows.sort()
print(now(),'eligible',len(allrows),'initial duration',sum(row[0] for row in allrows[:400]),'total',sum(row[0] for row in allrows),flush=True)
rows={}
assert len(allrows)==400
out.mkdir(mode=0o700)
batch=allrows
refs={r[1]:r[5] for r in batch}
jobs=[]
for k in sessions:
 cues=sorted([dict(id=key,start=start,end=end) for _,key,i,start,end,_ in batch if k==i],key=lambda c:c['start'])
 if not cues:continue
 duration=sum(c['end']-c['start'] for c in cues)
 jobs.append((duration,k,cues))
# Balance three workers over eight sessions. Split two into thirds.
jobs.sort(reverse=True)
for _ in range(2):
 duration,k,cues=jobs.pop(0)
 for i in range(3):
  part=cues[len(cues)*i//3:len(cues)*(i+1)//3]
  jobs.append((sum(c['end']-c['start'] for c in part),k,part))
jobs.sort(reverse=True)
def worker(job):
 duration,k,cues=job
 file=work/f"{cues[0]['id']}.cues"
 file.write_text(json.dumps(cues))
 with subprocess.Popen(['nice','-n','5',work/'extract',work/f'{k}.mp4',file,out],stdout=subprocess.PIPE,text=True) as child:
  for line in child.stdout:
   report=json.loads(line);key=report['id']
   with lock:
    with (work/'metrics.jsonl').open('a') as log:log.write(line)
    if 'error' in report:
     print('Failed',key,report['error'],flush=True);continue
    f=out/(key+'.gray')
    assert f.stat().st_size==report['output_frames']*7744 and 5<=report['output_frames']<=375
    d=digest(f)
    if d in hashes:
     print('Duplicate hash',key,flush=True);f.unlink();continue
    hashes.add(d)
    rows[key]=dict(id=key,reference=refs[key])
    tmp=work/'manifest.next'
    tmp.write_text(json.dumps([rows[k] for k in sorted(rows)],indent=2))
    tmp.replace(out/'manifest.json')
    if len(rows)%10==0:print(now(),len(rows),'ready',flush=True)
  if child.wait():raise RuntimeError(k)
lock=threading.Lock()
credit=Path('credit').read_text()+'''Cornell archive SoniSpeech_02_of_09.zip, silent_train partition ONLY.
One speaker. Noncommercial research pilot only. No audio.
Aligned at transcript timestamps with the production macOS Vision
MouthCropper, resampled by FrameTimeline to 25 fps at 88 × 88 grayscale.
Prior 848 train clips and 676 evaluation clips excluded by ID, normalized
transcript and SHA-256 of each generated crop sequence. For each train_NNNNN, session = NNNNN // 50 + 1.
Source silent_train sessions: ''' + ', '.join(f'{k:03d}' for k in sessions)+'\n'
(out/'SOURCE.txt').write_text(credit)
with concurrent.futures.ThreadPoolExecutor(3) as pool:list(pool.map(worker,jobs))
print(now(),'completed',len(rows),flush=True)
