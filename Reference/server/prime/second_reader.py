"""Research comparison of the 2023 Auto-AVSR visual release against our reader.

Pinned mirror at Amanvir/LRS3_V_WER19.1 revision c0b413f56b164565865a63f00774ee55a9738cc5.
Use the model only for noncommercial benchmarking. This is an independent
forward pass with LipSync's public evaluator, not the authors' LM/beam-40 setup.
State layouts match. Recompute the visual stem for each base independently.
Never transplant a projection from a different model. Never install this model.

From /work with alt.pth, base.pth, prior.pt, study.tar extracted:
    python -Bu prime/second_reader.py --public-data-only dev
    python -Bu prime/second_reader.py --public-data-only fit
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
from types import SimpleNamespace
import time

import torch

if __package__:
    from . import intermediate_ctc as trial
else:
    import intermediate_ctc as trial

public, paired, beam, ft = trial.public, trial.paired, trial.beam, trial.ft
ALT = 'e740cef369abeabd0ba2c18e37a0661342e1d94d432d6caa77755a11821d8fe3'
MIXED_TRAIN = 'af7dc84c81d2de778640c11d54b94a86f6c1b11b42f79a7219ab484fc28a3cb1'
REFRESHED = 'fe35ecabcce799324e14814c7012d9a1a4eb2a18bdca84c5755387a37fe6eb42'
CONVERTED = Path('reader19.pth')
ROOT = Path(__file__).resolve().parent


def translated(state, expected, expected_prefix_counts=(120, 2)):
    prefixes = (('encoder.frontend.', 'frontend.'), ('encoder.embed.0.', 'proj_encoder.'))
    counts = [0, 0]
    result = {}
    if not isinstance(state, dict) or len(state) != len(expected):
        raise ValueError('Incompatible state count')
    for name, value in state.items():
        key = name
        for index, (source, dest) in enumerate(prefixes):
            if name.startswith(source):
                key = dest + name[len(source):]
                counts[index] += 1
                break
        if (key in result or key not in expected or not isinstance(value, torch.Tensor)
                or value.layout != torch.strided or value.shape != expected[key].shape
                or value.dtype != expected[key].dtype or not torch.isfinite(value).all()):
            raise ValueError('Incompatible or duplicate state at ' + name)
        result[key] = value
    if result.keys() != expected.keys() or tuple(counts) != expected_prefix_counts:
        raise ValueError('Missing or extra parameters')
    return result


def checked(path, pin):
    if path.is_symlink() or paired.digest(ft.public_path(path)) != pin:
        raise ValueError('Unverified public file ' + str(path))


def prepare():
    stock, path = Path('base.pth'), Path('alt.pth')
    checked(stock, paired.BASE)
    checked(path, ALT)
    checked(Path('prior.pt'), paired.PUBLIC_PRIOR)
    from avsr import ROOT as avsr
    checked(avsr/'spm/unigram/unigram5000.model',public.TOKENIZER)
    checked(avsr/'spm/unigram/unigram5000_units.txt',public.UNITS)
    if CONVERTED.exists() or CONVERTED.is_symlink():
        raise ValueError('Expected an empty output')
    expected = torch.load(stock, map_location='meta', weights_only=True)
    packet = torch.load(path, map_location='cpu', weights_only=True)
    converted = translated(packet, expected)
    if len(converted) != 767:
        raise ValueError('Unexpected visual architecture')
    torch.save(converted, CONVERTED)
    print('Strict mapping complete', len(converted), flush=True)


def recognizer(path, packet=None):
    from avsr import Recognizer
    os.environ['LIPSYNC_MODEL'] = str(path.resolve())
    model = Recognizer(training=True)
    if packet is not None:
        weights = torch.load(packet, map_location='cpu', weights_only=True)
        if not weights['complete'] or weights['base_sha256'] != paired.digest(path):
            raise ValueError('Wrong update origin')
        expected = MIXED_TRAIN if packet == Path('prior.pt') else paired.TRAIN
        if packet.parent.name == 'mix19':
            expected = REFRESHED
            if weights['epoch'] != 4 or weights['processed'] != 1555:
                raise ValueError('Wrong mixed training pass')
        if weights['dataset_sha256'] != expected:
            raise ValueError('Unexpected training cohort')
        public.apply_updates(model.video, weights['weights'])
    model.video.eval().requires_grad_(False).cuda()
    return model


@torch.no_grad()
def evaluate(definitions, split, dest):
    observations = {}
    stats = {}
    for name, (path, packet) in definitions.items():
        model = recognizer(path,packet)
        data = trial.evaluation_set(model,split)
        torch.cuda.synchronize()
        start = time.monotonic()
        answers = beam.predict(model, data.inputs, paired.WIDTH)
        torch.cuda.synchronize()
        results, errors = paired.metrics(data.refs, answers)
        observations[name] = errors
        stats[name] = dict(**results, seconds=time.monotonic()-start)
        print(json.dumps({name:stats[name]}),flush=True)
        del model, answers
    if 'mixed' in stats and (stats['mixed']['errors'],stats['mixed']['exact'])!=(
            (435,5) if split=='dev' else (560,0)):
        raise ValueError('Wrong mixed scores')
    comparisons = {a+'_vs_'+b:trial.compare(data,observations[b],observations[a])
                   for i,a in enumerate(definitions) for b in list(definitions)[:i]}
    report = dict(scores=stats, comparisons=comparisons, source=ALT, converted=paired.digest(CONVERTED),
                  split=split, batch=trial.BATCH, width=paired.WIDTH)
    Path(dest).write_text(json.dumps(report, allow_nan=False, indent=2))
    return report


def fit(source, key, *, extra=False):
    check = json.loads(Path('second-raw.json').read_text())
    if check['source'] != ALT or check['converted'] != paired.digest(CONVERTED):
        raise ValueError('Must first benchmark unadapted weights')
    public.checked_folder('train')
    options = ['--public-data-only','--base',str(source),'--batch-size','6','--data','train',
               '--output',key,'--layers','all','--train-projection','--augment','--shift',
               '--device','cuda','--lr','0.000013','--threads','1','--epochs','4','--log-every','30',
               '--max-seconds','800']
    if extra:
        options += ['--auxiliary','auxiliary','--aux-per-epoch','1000']
    with Path(key+'.jsonl').open('x') as f:
        subprocess.run([sys.executable,'-Bu',str(ROOT/'finetune.py'),*options],stdout=f,check=True)
    last = json.loads(Path(key+'.jsonl').read_text().splitlines()[-1])
    if last.get('event') != 'done':
        raise ValueError('Training incomplete')
    return Path(key)/'epoch-004.pt'


def main(job):
    torch.set_num_threads(1)
    mixed = (Path('base.pth'),Path('prior.pt'))
    if job == 'dev':
        prepare()
        evaluate({'stock':(mixed[0],None),'mixed':mixed,'original19':(CONVERTED,None)},'dev','second-raw.json')
    elif job in ('fit','mix','rescore-mix'):
        reuse = job == 'rescore-mix'
        if reuse:
            job = 'mix'
            check = json.loads(Path('second-raw.json').read_text())
            checked(Path('alt.pth'), ALT)
            checked(mixed[0], paired.BASE)
            checked(mixed[1], paired.PUBLIC_PRIOR)
            if check['source'] != ALT or check['converted'] != paired.digest(CONVERTED):
                raise ValueError('Must first benchmark unadapted weights')
        extra = job == 'mix'
        arms = {'mixed':mixed}
        if not extra:
            arms['stock4'] = (mixed[0],fit(mixed[0],'stock4'))
        update = Path('mix19/epoch-004.pt') if reuse else fit(CONVERTED,job+'19',extra=extra)
        arms['adapted19'] = (CONVERTED, update)
        result = evaluate(arms,'dev','second-'+job+'.json')
        stats = result['scores']
        challenger = stats['adapted19']
        if (challenger['errors'] < min(s['errors'] for k,s in stats.items() if k!='adapted19')
                and challenger['exact'] >= 5):
            evaluate({'mixed':mixed,'adapted19':arms['adapted19']},'test','second-'+job+'-test.json')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--public-data-only', action='store_true',required=True)
    parser.add_argument('job',choices=['dev','fit','mix','rescore-mix'])
    os.umask(0o077)
    main(parser.parse_args().job)
