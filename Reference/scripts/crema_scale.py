"""Prepare 200 to 600 acted controls with PyAV and the native macOS Vision cropper.

Run with a fresh output path and an optional private --cache path to resume.
Use --count 600 and the same --cache to extend the default 200-clip run.
Speech only. No audio is decoded or retained. ODbL 1.0 / DbCL 1.0.

Selection is fixed before decoding. Each 12-clip block uses each sentence
once and each emotion twice. The 200-clip prefix covers all 91 speakers.
selection.json and metrics.jsonl preserve all attempted clips, including
failed crops. manifest.json lists only successfully cropped inputs.
"""
import argparse
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
import csv
from hashlib import sha256
import io
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import threading

import av

PIN = '1658cd342dff90010aa843eaeebd53610a08b1dc'
REPO = 'CheyneyComputerScience/CREMA-D'
RAW = f'https://raw.githubusercontent.com/{REPO}/{PIN}/'
VIDEO = f'https://media.githubusercontent.com/media/{REPO}/{PIN}/VideoFlash/'
CREDIT = f"""Cao H, Cooper DG, Keutmann MK, Gur RC, Nenkova A, Verma R.
CREMA-D: Crowd-sourced Emotional Multimodal Actors Dataset (2014).
https://doi.org/10.1109/TAFFC.2014.2336244
https://github.com/{REPO}/tree/{PIN}
Open Database License 1.0 https://opendatacommons.org/licenses/odbl/1-0/
Database Contents License 1.0 https://opendatacommons.org/licenses/dbcl/1-0/
Acted speech. The official README maps sentence codes to the prompts below.
The original filename stem identifies the actor, sentence, emotion and level.
Video only, converted to H.264 then aligned and sampled as 88×88 grayscale
mouth crops at 25 fps. Use as a repeated-prompt control, never open vocabulary.
"""
EXCLUDE = {'1076_MTI_NEU_XX', '1076_MTI_SAD_XX', '1064_TIE_SAD_XX', '1064_IEO_DIS_MD'}
LIMIT = 2_000_000
budget = 990_000_000
lock = threading.Lock()


def download(url, digest=None):
    global budget
    for _ in range(3):
        with lock:
            if budget < LIMIT:
                raise ValueError("Download budget exhausted")
            budget -= LIMIT
        proc = subprocess.run(['curl', '-fsSL', '--max-filesize', str(LIMIT), '--max-time', '30', url],
                              stdout=subprocess.PIPE)
        if proc.returncode == 0:
            with lock:
                budget += LIMIT - len(proc.stdout)
            if digest and sha256(proc.stdout).hexdigest() != digest:
                raise ValueError('Metadata checksum mismatch')
            return proc.stdout
    raise OSError('Unable to retrieve ' + url)


def metadata(cache, name, checksum):
    path = cache / name
    if not path.exists():
        path.write_bytes(download(RAW + name, checksum))
    data = path.read_bytes()
    if sha256(data).hexdigest() != checksum:
        raise ValueError('Invalid cached release metadata')
    return data


def select(cache):
    readme = metadata(cache, 'README.md', 'bf3d3a070bf3dfb8eaceb0378fdb007388796bd24924e71fb17d0f65564136da')
    source = metadata(cache, 'SentenceFilenames.csv', 'd88cb50e84bbc30b2e159cdfc25e1cf87777ad97c7c41d6ab8f75d3383b8f740')
    labels = {key: text for text, key in re.findall(r'^- (.+?) \(([A-Z]{3})\)\.?\s*$',
                                                    readme.decode(), re.M) if ' ' in text}
    if len(labels) != 12:
        raise ValueError('Sentence mapping mismatch')
    options = defaultdict(list)
    for row in csv.DictReader(io.StringIO(source.decode())):
        clip = row['Filename']
        if clip not in EXCLUDE:
            actor, sentence, emotion, _ = clip.split('_')
            options[int(actor), sentence, emotion].append(clip)
    sentences = sorted(labels)
    moods = ['ANG', 'DIS', 'FEA', 'HAP', 'NEU', 'SAD']
    rows, pairs = [], set()
    for index in range(600):
        # Walk all 91 actors while rotating the six emotions per prompt.
        word = sentences[index % 12]
        mood = moods[(index // 12 + index % 12) % 6]
        for offset in range(91):
            actor = 1001 + (index * 17 + offset) % 91
            choices = options[actor, word, mood]
            if choices and (actor, word) not in pairs:
                key = choices[index // 12 % len(choices)]
                pairs.add((actor, word))
                rows.append({'id': key, 'reference': labels[word]})
                break
        else:
            raise ValueError('Incomplete actor sample')
    return rows, labels


def convert(target):
    if target.exists():
        return
    data = download(VIDEO + target.stem + '.flv')
    if not data.startswith(b'FLV'):
        raise ValueError('Not a video')
    tmp = target.with_suffix('.part')
    with av.open(io.BytesIO(data), format='flv') as source, av.open(str(tmp), 'w', format='mp4') as out:
        track = source.streams.video[0]
        track.codec_context.thread_count = 1
        stream = out.add_stream('libx264', rate=track.guessed_rate)
        codec = stream.codec_context
        codec.width, codec.height = track.codec_context.width, track.codec_context.height
        codec.pix_fmt = 'yuv420p'
        codec.options = {'crf': '0', 'preset': 'ultrafast', 'threads': '1'}
        for i, frame in enumerate(source.decode(video=0)):
            if i == 0:
                first = frame.pts
            frame.pts -= first
            out.mux(stream.encode(frame))
        out.mux(stream.encode())
    tmp.replace(target)


def batch(cache, i, rows):
    clips = cache / f'clips-{i}'
    if (cache / f'crops-{i}' / 'complete').is_file():
        return clips
    clips.mkdir(exist_ok=True)
    with ThreadPoolExecutor(max_workers=2) as pool:
        list(pool.map(convert, [clips / (row['id'] + '.mp4') for row in rows]))
    return clips


def prepare(dest, cache, count):
    cache.mkdir(parents=True, exist_ok=True)
    rows, labels = select(cache)
    rows = rows[:count]
    dest.mkdir(parents=True, exist_ok=True)
    prior = dest / 'selection.json'
    if prior.exists():
        old = json.loads(prior.read_text())
        if old != rows[:len(old)]:
            raise ValueError('Use a fresh output folder when reducing or changing the sample')
    (dest / 'SOURCE.txt').write_text(CREDIT + json.dumps(labels, indent=2) +
                                     f'\nSelected {count} original clips before tracking.\n')
    (dest / 'selection.json').write_text(json.dumps(rows, indent=2))
    groups = [rows[i:i+50] for i in range(0, len(rows), 50)]
    crop = Path(__file__).with_name('crop-evaluation.sh')
    # Prefetch only one batch ahead. Vision always processes one job at a time.
    with ThreadPoolExecutor(max_workers=1) as prefetch:
        future = prefetch.submit(batch, cache, 0, groups[0])
        valid = []
        seen = set()
        metrics = []
        for i, group in enumerate(groups):
            clips = future.result()
            if i+1 < len(groups):
                future = prefetch.submit(batch, cache, i+1, groups[i+1])
            work = cache / f'crops-{i}'
            if not (work / 'complete').exists():
                with tempfile.TemporaryDirectory(dir=cache) as scratch:
                    out = Path(scratch) / 'output'
                    proc = subprocess.run([crop, clips, out], stdout=subprocess.DEVNULL)
                    if proc.returncode not in (0, 1):
                        proc.check_returncode()
                    (out / 'complete').touch()
                    out.rename(work)
            entries = [json.loads(line) for line in (work / 'metrics.jsonl').read_text().splitlines()]
            if {m['id'] for m in entries} != {r['id'] for r in group}:
                raise ValueError('Unexpected clip IDs in cache')
            metrics.extend(entries)
            by_id = {m['id']: m for m in entries}
            for row in group:
                name = row['id'] + '.gray'
                item = by_id[row['id']]
                if 'error' in item or not 5 <= item['output_frames'] <= 375:
                    continue
                buf = (work / name).read_bytes()
                if len(buf) != item['output_frames'] * 7744 or sha256(buf).digest() in seen:
                    raise ValueError('Invalid or duplicate mouth crop')
                seen.add(sha256(buf).digest())
                (dest / name).write_bytes(buf)
                valid.append(row)
            print('Cropped', len(valid), 'of', len(metrics), 'selected so far', flush=True)
            (dest / 'metrics.jsonl').write_text(''.join(json.dumps(m) + '\n' for m in metrics))
    (dest / 'manifest.tmp').write_text(json.dumps(valid, indent=2))
    (dest / 'manifest.tmp').replace(dest / 'manifest.json')
    print('Data transfer upper bound', 990_000_000 - budget)


if __name__ == '__main__':
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('dest', type=Path)
    parser.add_argument('--cache', type=Path)
    parser.add_argument('--count', type=int, default=200, choices=range(200, 601, 50))
    args = parser.parse_args()
    if args.cache:
        prepare(args.dest, args.cache, args.count)
    else:
        with tempfile.TemporaryDirectory() as scratch:
            prepare(args.dest, Path(scratch), args.count)
