"""Read-only Mac comparison of the original joint search and an English LM.

Use only the isolated signed headless binary. No hints, no phrase memory, no
reference text supplied to the decoder. Print aggregate scores only.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
from statistics import median
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from prime.field_replay import APP, populations, score, validate_frames
from prime.replay_tuned import words

DIGEST='47ee70cb694c07f74f8824dd93d7b5a5d300f722e6ae6e0387f3dae9205c188e'


def run(path, speaker, groups):
    with path.open('rb') as f:
        if hashlib.file_digest(f,'sha256').hexdigest()!=DIGEST:
            raise ValueError('Expected the verified Mac LM')
    rows = [entry for batch in groups.values() for entry in batch]
    names = ['original','englishLight','englishMiddle','english']
    with TemporaryDirectory() as tmp:
        directory = Path(tmp)
        for i, (_,gray) in enumerate(rows):
            validate_frames(gray)
            (directory/f'{i}.gray').write_bytes(gray)
        (directory/'manifest.json').write_text(json.dumps(
            [dict(id=str(i),reference='hidden') for i in range(len(rows))]))
        env = {k:v for k,v in os.environ.items() if not k.startswith('LIPSYNC_')}
        env.update(LIPSYNC_STUDY_ENGLISH=str(path.resolve()), LIPSYNC_BENCHMARK=tmp,
                   LIPSYNC_STUDY_TIMINGS='1', LIPSYNC_PRINT_BEAMS='1',
                   LIPSYNC_STUDY_READER=speaker, LIPSYNC_POLICIES=','.join(names))
        p = subprocess.run([APP/'Contents/MacOS/LipSync','--study-reader'],env=env,
                           capture_output=True,text=True, timeout=240)
        if p.returncode:
            raise RuntimeError('Isolated decoder failed with status '+str(p.returncode))
    scores, results, timings = {}, [], []
    first = None
    for line in p.stdout.splitlines():
        if line.startswith('study-ms '):
            _, key, i, ms, decoded = line.split()
            if int(i)!=len(timings) or key!=names[len(scores)] or not 0<float(decoded)<=float(ms)<60000:
                raise ValueError('Incomplete timing')
            timings.append(float(decoded))
        if line.startswith('["'):
            results.append(json.loads(line))
        if ' median ms ' not in line:
            continue
        name=line.split()[0]
        if (name != names[len(scores)] or ' missing 0 ' not in line or len(timings)!=len(rows)
                or any(len(r)<3 for r in results) or [r[0] for r in results]!=[str(i) for i in range(len(rows))]):
            raise ValueError('Incomplete comparison')
        if first is None:
            first=results
        start=0
        metrics = {}
        for cohort, values in groups.items():
            end=start+len(values)
            metrics[cohort]=score([r for r,_ in values],results[start:end])
            start=end
        refs=[r for r,_ in rows]
        metrics['all']=score(refs,results)
        metrics['vs_original']=score(refs,[[x[0],y[2],x[2]] for x,y in zip(first,results,strict=True)])
        scores[name]=dict(first_decoder_ms=round(timings[0],2),
                          median_decoder_ms=round(median(timings[1:]),2),metrics=metrics)
        results,timings=[],[]
    if list(scores)!=names or timings or results:
        raise ValueError('Missing condition')
    return dict(reader=speaker,scores=scores)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('model',type=Path)
    parser.add_argument('reader',choices=('Quick','Personal'))
    args=parser.parse_args()
    print(json.dumps(run(args.model,args.reader,populations()[1])))
