"""Prepare the official TaL80 and TaL1 silent lip videos for isolated evaluation.

With PyAV (tested with 19.1.0) and numpy available, run
    python scripts/tal_scale.py CACHE_DIR NEW_OUTPUT_DIR
The cache requires about 1.35 GB. Only *_sil and *_xsil MP4s and prompts
are fetched via anonymous read-only rsync. Use --offline for a populated cache.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import subprocess

import av
import numpy as np

URL = 'rsync://ultrasuite-rsync.inf.ed.ac.uk/tal-corpus/'
RELEASE = {'TaL1': 132, 'TaL80': 1376}
CREDIT = """TaL1 and TaL80, The Tongue and Lips Corpus, UltraSuite.
Manuel Sam Ribeiro, Jennifer Sanger, Jing-Xuan Zhang, Aciel Eshky,
Alan Wrench, Korin Richmond and Steve Renals (2021).
https://ultrasuite.github.io/data/tal_corpus/
https://doi.org/10.1109/SLT48900.2021.9383619
CC BY-NC 4.0 https://creativecommons.org/licenses/by-nc/4.0/
Derived only from core silent and shared silent lip video and the first
line of each prompt. Grayscale, 25 fps nearest timestamp, 88 x 66 plus
11 rows of edge extension above and below. No audio or ultrasound.
TaL80 has 81 speakers. TaL1 contains six sessions of one speaker.
TaL1 day1_no_vid_sync is retained for visual recognition only.
Shared prompts repeat across speakers. Clips are distinct recordings.
"""


def download(cache):
    for dataset in RELEASE:
        folder = cache / dataset
        folder.mkdir(parents=True, exist_ok=True)
        subprocess.run([
            'rsync', '-rt', '--include=*/', '--include=*_sil.mp4',
            '--include=*_sil.txt', '--include=*_xsil.mp4', '--include=*_xsil.txt',
            '--exclude=*', f'{URL}{dataset}/core/', str(folder) + '/',
        ], check=True)


def resample(path):
    frames, times = [], []
    with av.open(str(path)) as container:
        stream = container.streams.video[0]
        stream.codec_context.thread_count = 1
        for frame in container.decode(video=0):
            if (frame.width, frame.height) != (320, 240):
                raise ValueError('Unexpected lip image size')
            if frame.time is None:
                raise ValueError('Missing presentation timestamp')
            times.append(frame.time)
            frames.append(frame)
    if len(times) < 2 or not np.isfinite(times).all() or np.any(np.diff(times) <= 0):
        raise ValueError('Invalid timestamps')
    times = np.asarray(times) - times[0]
    target = np.arange(0, times[-1], .04)
    if not 5 <= len(target) <= 375:
        raise ValueError(f'Outside duration limit ({len(target)} frames)')
    # Compare neighboring timestamps, keeping the earlier frame on ties.
    right = np.clip(np.searchsorted(times, target), 1, len(times) - 1)
    idx = np.where(target - times[right - 1] <= times[right] - target, right - 1, right)
    reformatter = av.video.reformatter.VideoReformatter()
    gray = np.stack([reformatter.reformat(frames[i], width=88, height=66, format='gray').to_ndarray()
                     for i in idx])
    return np.pad(gray, ((0, 0), (11, 11), (0, 0)), mode='edge').tobytes()


def encode(path):
    try:
        text = path.with_suffix('.txt').read_text(encoding='utf-8-sig').splitlines()
        if not text or not any(c.isalpha() for c in text[0]):
            raise ValueError('Invalid prompt')
        return text[0].strip(), resample(path), None
    except (ValueError, OSError, av.error.FFmpegError) as error:
        return None, None, str(error)


def prepare(cache, out):
    out.mkdir(mode=0o700)
    rows, audit, seen = [], [], {}
    with ThreadPoolExecutor(max_workers=2) as pool:
        for dataset, count in RELEASE.items():
            paths = sorted(p for p in (cache / dataset).glob('*/*.mp4')
                           if re.fullmatch(r'\d+_x?sil', p.stem))
            if len(paths) != count:
                raise ValueError(f'{dataset} expected {count} videos, got {len(paths)}')
            for n, (path, (text, raw, reason)) in enumerate(zip(paths, pool.map(encode, paths)), 1):
                key = f'{dataset}_{path.parent.name}_{path.stem}'
                record = dict(id=key, source=str(path.relative_to(cache)))
                audit.append(record)
                if raw is not None:
                    digest = sha256(raw).hexdigest()
                    record.update(sha256=digest, frames=len(raw) // 7744)
                    if digest in seen:
                        reason = 'Identical frames to ' + seen[digest]
                if reason:
                    record['excluded'] = reason
                else:
                    seen[digest] = key
                    (out / (key + '.gray')).write_bytes(raw)
                    rows.append(dict(id=key, reference=text))
                if n % 100 == 0 or n == count:
                    print(dataset, n, '/', count, 'usable overall', len(rows), flush=True)
    if not rows:
        raise ValueError('No eligible silent clips')
    (out / 'SOURCE.txt').write_text(CREDIT + URL + '\n')
    (out / 'inventory.json').write_text(json.dumps(audit, indent=2))
    temp = out / 'manifest.tmp'
    temp.write_text(json.dumps(rows))
    temp.replace(out / 'manifest.json')
    print(f'Eligible {len(rows)}, excluded {len(audit)-len(rows)}')


if __name__ == '__main__':
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('cache', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('--offline', action='store_true')
    args = parser.parse_args()
    if not args.offline:
        download(args.cache)
    prepare(args.cache, args.out)
