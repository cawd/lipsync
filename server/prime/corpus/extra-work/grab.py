from pathlib import Path
import json,zlib,hashlib,concurrent.futures,subprocess
def grab(kv):
 k,(off,n,m,crc,tc)=kv
 size=n+109+m
 f=Path(k+'.payload')
 if not f.exists() or f.stat().st_size!=size:
  subprocess.run(['curl','-fsSL','--max-time','90','--max-filesize',str(size),'-r',f'{off}-{off+size-1}','https://ecommons.cornell.edu/server/api/core/bitstreams/5d7032fb-be4c-4410-ad65-dd86c5859186/content','-o',f],check=True)
 b=f.read_bytes()
 assert len(b)==size and zlib.crc32(b[:n])==crc and zlib.crc32(b[-m:])==tc
 assert b[n+30:n+81]==f'SoniSpeech_silent_train/session_{int(k):03d}/transcript.json'.encode()
 Path(k+'.mp4').write_bytes(memoryview(b)[:n])
 Path(k+'.labels').write_bytes(b[-m:])
 print(k,hashlib.sha256(b).hexdigest(),flush=True)
with concurrent.futures.ThreadPoolExecutor(3) as pool:list(pool.map(grab,json.load(open('selected.json')).items()))
