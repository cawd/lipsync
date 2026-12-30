"""Prepare all distinct, in-range WildVSR videos for local visual evaluation."""
import argparse
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import zipfile

import av

ORIGINAL = runpy.run_path(str(Path(__file__).with_name('import-wildvsr.py')))
URL = 'https://github.com/YasserdahouML/VSR_test_set'


def start(path, destination):
    global archive, out
    archive = zipfile.ZipFile(path)
    out = destination


def convert(key):
    raw = archive.read(f'WildVSR/videos/{key}.mp4')
    with av.open(io.BytesIO(raw)) as video:
        stream = video.streams.video[0]
        stream.codec_context.thread_count = 1
        if stream.average_rate != 25:
            return {'id': key, 'reason': 'wrong_rate'}
        clip = bytearray()
        for frame in video.decode(video=0):
            if (frame.width, frame.height) != (96, 96):
                return {'id': key, 'reason': 'wrong_dimensions'}
            clip.extend(frame.to_ndarray(format='gray')[4:92, 4:92].tobytes())
    count = len(clip) // 7744
    if not 5 <= count <= 375:
        return {'id': key, 'frames': count, 'reason': 'too_long' if count > 375 else 'too_short'}
    (out / (key + '.gray')).write_bytes(clip)
    return dict(id=key, frames=count, sha256=hashlib.sha256(clip).hexdigest())


def save_json(path, data):
    tmp = path.with_suffix('.part')
    tmp.write_text(json.dumps(data, separators=(',', ':')))
    tmp.replace(path)


def prepare(path, dest, dim_manifest=None):
    with path.open('rb') as f:
        if hashlib.file_digest(f, 'sha256').hexdigest() != ORIGINAL['DIGEST']:
            raise ValueError('Expected the original WildVSR.zip')
    with zipfile.ZipFile(path) as source:
        labels = json.loads(source.read('WildVSR/labels.json'))
        if dim_manifest is None:
            dim = {f'{i:04d}' for i in ORIGINAL['dim_subset'](source)}
        else:
            dim = {item['id'] for item in json.loads(dim_manifest.read_text())}
        if len(dim) != 48 or any(not 500 <= int(x) < 1600 for x in dim):
            raise ValueError('Expected the original 48 dim IDs')
    keys = [f'{i:04d}' for i in range(2854)]
    if set(labels) != {k + '.mp4' for k in keys}:
        raise ValueError('Unexpected archive contents')
    dev = {f'{n:04d}' for n in range(0, 480, 10)}
    test = {f'{n:04d}' for n in range(1600, 2800, 10)}
    previous = {k: label for label, subset in [('dev', dev), ('test', test), ('dim', dim)] for k in subset}
    # Keep previous development clips last. Hash order avoids grouping adjacent source videos.
    keys.sort(key=lambda k: (k in previous, hashlib.sha256(k.encode()).digest()))
    dest.mkdir(mode=0o700, parents=True)
    (dest / 'SOURCE.txt').write_text(
        f'WildVSR, Djilali et al., WACV 2024. Evaluation only. {URL}\n'
        '25 fps. Decoded video only. Center 88 x 88 grayscale. No training.\n'
        'Clips above 375 or below 5 frames and byte-identical crops are excluded.\n')
    usable, rejected, inventory, seen = [], [], [], {}
    with ProcessPoolExecutor(max_workers=2, initializer=start, initargs=(path, dest)) as workers:
        for item in workers.map(convert, keys):
            key = item['id']
            item['previous'] = previous.get(key)
            if 'reason' not in item and item['sha256'] in seen:
                item.update(reason='duplicate', duplicate_of=seen[item['sha256']])
                (dest / (key + '.gray')).unlink()
            if 'reason' in item:
                rejected.append(item)
                continue
            seen[item['sha256']] = key
            inventory.append(item)
            usable.append(dict(id=key, reference=labels[key + '.mp4']))
            if len(usable) % 50 == 0:
                save_json(dest / 'ready.json', usable)
                print('Ready', len(usable), flush=True)
    save_json(dest / 'provenance.json', dict(source=URL, archive_sha256=ORIGINAL['DIGEST'],
                                            included=inventory, excluded=rejected))
    save_json(dest / 'ready.json', usable)
    save_json(dest / 'manifest.json', usable)
    print('Complete', len(usable), Counter(x['reason'] for x in rejected),
          Counter(x['previous'] for x in inventory), flush=True)


if __name__ == '__main__':
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('--dim-manifest', type=Path, help='Already imported low-light manifest')
    args = parser.parse_args()
    prepare(args.archive, args.out, args.dim_manifest)
