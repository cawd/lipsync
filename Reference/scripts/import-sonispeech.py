"""Prepare silent full-face clips on macOS with PyAV and the native cropper.

Run python scripts/import-sonispeech.py NEW_OUTPUT_DIRECTORY. Downloads 4.8 MB
of Cornell's public eval session 008, without fetching the session's audio.
Add --test for a disjoint 24-phrase cohort (75 MB, ~1 GB temporary space).
Use --train for 48 silent_train prompts (124 MB, allow 2.5 GB temporary space)
for local noncommercial experiments under CC BY-NC 4.0. Requires macOS 15+,
Apple silicon, Swift 6 tools, curl and PyAV with libx264. All sessions are
from one speaker. The default two phrases are a smoke test.
"""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import tempfile

import av

CREDIT = """Ruidong Zhang, Jiacheng Liu, François Guimbretière, Cheng Zhang (2026).
Data from SoniSpeech: A Large-Scale Open-Vocabulary Tri-Modal Dataset for
Wearable Silent Speech Interfaces. Cornell University Library eCommons.
https://doi.org/10.7298/xjjr-9m85
CC BY-NC 4.0 https://creativecommons.org/licenses/by-nc/4.0/
Archive SoniSpeech_01_of_09.zip. Cut to transcript times,
resampled to 25 fps, aligned and cropped to 88 × 88 grayscale mouth frames.
"""
ARCHIVE = 'https://ecommons.cornell.edu/server/api/core/bitstreams/9b5499c0-a6a3-45a4-b430-336651db7f84/content'


def fetch(start, size, digest):
    # Never accept the full 8 GB ZIP if the server stops honoring Range.
    result = subprocess.run([
        'curl', '--fail', '--silent', '--show-error', '--location', '--max-time', '60',
        '--max-filesize', str(size), '--range', f'{start}-{start + size - 1}', ARCHIVE,
    ], stdout=subprocess.PIPE, check=True)
    if hashlib.sha256(result.stdout).hexdigest() != digest:
        raise ValueError('Unexpected SoniSpeech archive bytes. Check the Cornell release.')
    return result.stdout


# SoniSpeech_01_of_09.zip stores the MP4s without compression. Each record
# pins its payload offset, byte count, SHA-256 of its video prefix, and the
# size and SHA-256 of its final MB plus the adjacent transcript ZIP entry.
SESSIONS = {
    5: (3533904161, 83057943, 'f74c416279db5354ed7051a20caeb878269604003958d91b866ca765daeeeb69',
        1008587, '8846684201b273017d649be936daa7ee8d2ce536d809b74890b42c128ead7c48'),
    8: (8391015789, 69133544, '5a272089da8029e837287ba01f773aee548b44e508f0dddf4369f2f8f50840fa',
        1008216, '306e3992805a6992d05d7e1ac7e12a4a6c5ebac1e604264d2558a3e7ff9e8af5'),
    11: (1515265345, 78238038, '5a6f189b957cc0126d33b2ac1d9d084247161e44c22ca3cb228007aab391082b',
         1008561, '613f261c9fe662e044197e422636f5a32358f17c6255ad4c5dd581ead9baab4c'),
    32: (7641187633, 72507880, 'c73238b2c4d25f7864618a1f62899146392a274521b03eb0ddc7f195699361db',
         1008759, '509bad77474ff0e548b873d9a361ac2fce19749f2216f520e901b286bdaebb02'),
    44: (8021910336, 69474556, 'e0e6f39952111e0d36faebeb95f2d75d341ba94d2ab8579f2ca7d91a3635f331',
         1008779, 'e1d9a892bd4ee4f35d91c0aaceef0fd0e83154166e9935b5a8ed62b4119dddcb'),
    94: (8207617259, 71835073, '9b768f6cade2c100486e4a55ffed1c5fbe2ce30a569eca8c0f13496874c5062e',
         1008659, 'ea9d03d43f4dc46d34948a2a4bdf0dc40a03f853c6d48d72ff4de90e3cd403e4'),
    125: (7446451776, 72381307, 'fcd14797d8df31da2cbc3ebab96454dab2eb32adbf590ecb05dd4208acbc5b33',
         1008810, 'db07398f6ae02dea6dc045844155a5c4839ca1536fd8c8054612ad6f623ec2ce'),
}
SMOKE = {8: range(350, 352)}
TEST = {5: range(200, 208), 8: range(352, 360), 11: range(500, 508)}

# First twelve utterances of four silent_train sessions. Before pinning
# these transcript hashes we verified all 48 references are unique and
# disjoint from TEST and SMOKE after lowercasing and stripping non-alphanumerics.
# A training run never needs to read or download the evaluation labels.
TRAIN = {32: range(1550, 1562), 44: range(2150, 2162),
         94: range(4650, 4662), 125: range(6200, 6212)}


def session(path, number, cohort):
    start, length, digest, size, tail_digest = SESSIONS[number]
    if cohort is SMOKE:
        prefix = fetch(start, 3800000, '77d9ec1f7707e52dc20416368234b8a6aa8f6f90c9df8881f886a584e54dd95d')
    else:
        prefix = fetch(start, 30000000 if cohort is TRAIN else 24000000, digest)
    tail = fetch(start + length - 1000000, size, tail_digest)
    # Sparse file preserving the MP4 sample index and original packet offsets.
    with path.open('wb') as movie:
        movie.write(prefix)
        movie.seek(length - 1000000)
        movie.write(tail[:1000000])
    # The adjacent ZIP local header identifies the split independently of
    # utterance IDs. Train and evaluation session numbers can be identical.
    entry = tail[1000000:]
    name_size, extra_size = struct.unpack_from('<HH', entry, 26)
    split = 'train' if cohort is TRAIN else 'eval'
    expected = f'SoniSpeech_silent_{split}/session_{number:03d}/transcript.json'
    if entry[:4] != b'PK\x03\x04' or entry[30:30 + name_size].decode() != expected:
        raise ValueError(f'Expected {expected}')
    return json.loads(entry[30 + name_size + extra_size:])


def split(source, clips, labels, keys):
    rows = []
    with av.open(str(source)) as container:
        rate = container.streams.video[0].average_rate
        frames = iter(container.decode(video=0))
        frame = next(frames)
        for key in keys:
            label = labels[key]
            with av.open(str(clips / f'{key}.mp4'), 'w') as clip:
                stream = clip.add_stream('libx264', rate=rate)
                codec = stream.codec_context
                codec.width, codec.height = frame.width, frame.height
                codec.pix_fmt = 'yuv420p'
                codec.options = {'crf': '0', 'preset': 'ultrafast', 'threads': '3'}
                count = 0
                while frame.time < label['end']:
                    if frame.time >= label['start']:
                        frame.pts = count
                        frame.time_base = 1 / rate
                        clip.mux(stream.encode(frame))
                        count += 1
                    frame = next(frames)
                clip.mux(stream.encode())
            rows.append(dict(id=key, reference=label['transcript']))
    return rows


def prepare(out, cohort):
    if out.exists():
        raise FileExistsError(out)
    rows = []
    credit = CREDIT
    with tempfile.TemporaryDirectory() as scratch:
        source = Path(scratch) / 'session.mp4'
        clips = Path(scratch) / 'clips'
        clips.mkdir()
        partition = 'train' if cohort is TRAIN else 'eval'
        prefix = 'train' if cohort is TRAIN else 'test'
        credit += f'SoniSpeech_silent_{partition}\n'
        for number, indices in cohort.items():
            labels = session(source, number, cohort)
            keys = [f'{prefix}_{index:05d}' for index in indices]
            rows.extend(split(source, clips, labels, keys))
            credit += f'Session {number:03d}: {keys[0]} to {keys[-1]}\n'
        cropper = Path(__file__).resolve().with_name('crop-evaluation.sh')
        result = subprocess.run([cropper, clips, out])
        if result.returncode not in (0, 1):
            result.check_returncode()
        # Keep failed tracking attempts in the denominator.
        (out / 'SOURCE.txt').write_text(credit, encoding='utf-8')
        (out / 'manifest.json').write_text(json.dumps(rows, indent=2))
        return result.returncode


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path)
    group = parser.add_mutually_exclusive_group()
    group.add_argument('--test', dest='cohort', action='store_const', const=TEST,
                       help='Use 24 disjoint evaluation prompts')
    group.add_argument('--train', dest='cohort', action='store_const', const=TRAIN,
                       help='Use only 48 training prompts for local noncommercial fitting')
    args = parser.parse_args()
    raise SystemExit(prepare(args.out, args.cohort or SMOKE))
