"""Inventory ZIP 02 using the public central directory only."""
from pathlib import Path
import subprocess,tempfile,zipfile,json,re
url='https://ecommons.cornell.edu/server/api/core/bitstreams/5d7032fb-be4c-4410-ad65-dd86c5859186/content'
with tempfile.TemporaryDirectory() as scratch:
    base=Path(scratch)
    subprocess.run(['curl','-fsSL','--range','-50000','--max-time','20','--max-filesize','50000',url,'-D',base/'header','-o','tail'],check=True)
    start=int(re.search(r'(?i)content-range: bytes (\d+)-',(base/'header').read_text()).group(1))
    with (base/'sparse').open('wb') as f:
        f.seek(start);f.write(Path('tail').read_bytes())
    catalog={}
    prior=set(map(int,json.loads(Path('../prime-work/selected.json').read_text())))|{32,44,94,125}
    with zipfile.ZipFile(base/'sparse') as z:
        for a in z.infolist():
            match=re.fullmatch(r'SoniSpeech_silent_train/session_(\d{3})/video.mp4',a.filename)
            if not match:continue
            i=int(match[1]);assert i not in prior
            b=z.getinfo(a.filename[:-9]+'transcript.json')
            assert a.compress_type==b.compress_type==0 and b.header_offset-a.file_size==a.header_offset+103
            catalog[i]=[b.header_offset-a.file_size,a.file_size,b.file_size,a.CRC,b.CRC]
    assert len(catalog)>=8
    selected={i:catalog[i] for i in sorted(catalog)[:8]}
    Path('selected.json').write_text(json.dumps(selected))
    Path('catalog.json').write_text(json.dumps(catalog))
    print('Selected training sessions',list(selected),flush=True)
