"""Cross-corpus research check for the fixed English LM at 0.30.

Runs after lm_fusion. The first promotion gate selected the one-word guard.
This separate diagnostic measures generalization of the *unrestricted* method,
and the effect of retaining polarity and quantity markers, even if ineligible
for automatic insertion. It never promotes a model or writes training data.
"""
import argparse
import json
import os
from pathlib import Path
from types import SimpleNamespace

import torch

if __package__:
    from . import lm_fusion as lm, liptype_score
else:
    import lm_fusion as lm
    import liptype_score


def variants(prior, fused):
    if len(prior) != len(fused):
        raise ValueError("Mismatched predictions")
    guarded, marked = [], []
    for a, b in zip(prior,fused,strict=True):
        guarded.append(lm.guarded(a,b))
        marked.append(b if lm.markers(a[0]) == lm.markers(b[0]) else a)
    return dict(prior=prior, guarded=guarded, markers=marked, fusion=fused)


def stats(refs, outputs, groups=None):
    result = {}
    for name, predictions in outputs.items():
        s, errors = lm.paired.metrics(refs, predictions)
        s['marker_mismatch'] = sum(lm.markers(r) != lm.markers(p[0])
                                   for r,p in zip(refs,predictions,strict=True))
        if name == 'prior':
            control = errors
        else:
            s['better'] = sum(a>b for a,b in zip(control,errors,strict=True))
            s['worse'] = sum(a<b for a,b in zip(control,errors,strict=True))
            s['lost'] = sum(a==0 and b>0 for a,b in zip(control,errors,strict=True))
            s['marker_changes'] = sum(lm.markers(p[0]) != lm.markers(f[0])
                                      for p,f in zip(outputs['prior'],predictions,strict=True))
            if groups is not None:
                s['paired'] = lm.paired.compare(groups,[len(lm.beam.ev.words(r)) for r in refs],control,errors)
        result[name] = s
    return result


def phone(model, fused):
    root = lm.public.phone_folder()
    refs, ids = liptype_score.cohort(root)
    specs = {p['id']:p for p in json.loads((root/'inventory.json').read_bytes())}
    order = sorted(ids,key=lambda key:(specs[key]['frames'],key))
    raw, proposed = {}, {}
    for i in range(0,len(order),8):
        keys = order[i:i+8]
        chunk = [(specs[k]['frames'], root/(k+'.gray'), bytes.fromhex(specs[k]['sha256']),None)
                 for k in keys]
        features = lm.ft.frontend(model.video,chunk,"cuda")
        inputs = [([(x[:r[0]],None) for x,r in zip(features,chunk,strict=True)],[])]
        for target, reader in ((raw,model),(proposed,fused)):
            target.update(zip(keys,lm.beam.predict(reader,inputs,6),strict=True))
        if i%80==0:
            print('processed',len(raw),flush=True)
    def report(keys):
        if set(raw)!=ids or set(proposed)!=ids or len(ids)!=866:
            raise ValueError("Incomplete public phone output")
        hypotheses = variants([raw.get(k,['']) for k in keys],[proposed.get(k,['']) for k in keys])
        return stats([refs[k] for k in keys],hypotheses)
    scores = dict(all=report(list(refs)),everyday=report([k for k in refs if '_v10_' in k]),
                  lrs=report([k for k in refs if '_v07_' in k]))
    baseline = scores['all']['prior']
    if (baseline['clips'],baseline['words'],baseline['errors'],baseline['exact'])!=(867,4877,3390,109):
        raise ValueError('Unmatched phone baseline')
    return scores


@torch.inference_mode()
def run(job):
    torch.set_num_threads(1)
    reference = json.loads(Path('fusion-dev.json').read_bytes())
    if (reference['lm_sha256']!=lm.WEIGHTS or reference['prior_sha256']!=lm.paired.PUBLIC_PRIOR
            or reference['dataset_sha256']!=lm.paired.SPLIT or reference['lm_weight']!=.3
            or reference['scores']['fusion']['errors']>=reference['scores']['prior']['errors']):
        raise ValueError("Expected the original dev improvement")
    model = lm.visual_model()
    language = lm.load_lm(Path('lm_en_subword.zip')).cuda()
    fused = SimpleNamespace(tokens=model.tokens,video=lm.with_lm(model.video,language))
    if job=='phone':
        scores = phone(model,fused)
    else:
        data = lm.cohort(model,job)
        scores = dict(all=stats(data.refs, variants(*[lm.beam.predict(reader,data.inputs,6)
                                            for reader in (model,fused)]), data.groups))
        if scores['all']['prior']['errors']!={'dev':435,'test':560}[job]:
            raise ValueError('Unmatched public baseline')
    print(json.dumps({k:(v['errors'],v['exact'],v['insertions']) for k,v in scores['all'].items()}))
    data = dict(source=reference['prior_sha256'],lm_sha256=lm.WEIGHTS, dose=.30, corpus=job,
                scores=scores, mode='fixed diagnostic only')
    with Path('cross-'+job+'.json').open('x') as out:
        json.dump(data,out,allow_nan=False,indent=2)


if __name__ == '__main__':
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('--public-data-only',action='store_true',required=True)
    cli.add_argument('job',choices=['test','phone','dev'])
    os.umask(0o077)
    run(cli.parse_args().job)
