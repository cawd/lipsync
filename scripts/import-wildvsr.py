"""Prepare small reproducible evaluation cohorts from the official WildVSR ZIP."""
import argparse
import hashlib
import io
import itertools
import json
from pathlib import Path
import zipfile

import av

DIGEST = 'b853e1b9255b9469861304ec4de3ba1f21e49d9e979d0fdc978912a80a6d64d1'


def dim_subset(archive):
    # Score the first 200 ms before opening any references. Select by
    # brightness alone, independent of decoder success or failure.
    def brightness(n):
        data = archive.read(f'WildVSR/videos/{n:04d}.mp4')
        with av.open(io.BytesIO(data)) as movie:
            levels = [frame.to_ndarray(format='gray')[4:92, 4:92].mean()
                      for frame in itertools.islice(movie.decode(video=0), 5)]
        return sum(levels) / len(levels)
    return sorted(range(500, 1600), key=brightness)[:48]


def prepare(path, out, dim_only=False):
    with path.open('rb') as f:
        if hashlib.file_digest(f, 'sha256').hexdigest() != DIGEST:
            raise ValueError('Expected the original WildVSR.zip from the authors')
    out.mkdir(mode=0o700)
    with zipfile.ZipFile(path) as archive:
        # Disjoint ID ranges. Release metadata has no speaker IDs.
        splits = [('dim', dim_subset(archive))] if dim_only else [
            ('dev', range(0, 480, 10)), ('test', range(1600, 2800, 10))]
        labels = json.loads(archive.read('WildVSR/labels.json'))
        for split, numbers in splits:
            dest = out / split
            dest.mkdir()
            rows = []
            for n in numbers:
                key = f'{n:04d}'
                source = archive.read(f'WildVSR/videos/{key}.mp4')
                with av.open(io.BytesIO(source)) as container, (dest / f'{key}.gray').open('wb') as f:
                    if container.streams.video[0].average_rate != 25:
                        raise ValueError(key)
                    for frame in container.decode(video=0):
                        if (frame.width, frame.height) != (96, 96):
                            raise ValueError(key)
                        f.write(frame.to_ndarray(format='gray')[4:92, 4:92].tobytes())
                    count = f.tell() // 7744
                if not 5 <= count <= 375:
                    # No truncation and no cherry-picking. The benchmark scores
                    # the missing prediction as deletions for the whole clip.
                    print('Outside app duration limit', key, count)
                    (dest / f'{key}.gray').unlink()
                rows.append(dict(id=key, reference=labels[key + '.mp4']))
            (dest / 'manifest.json').write_text(json.dumps(rows))
            print(split, len(rows), flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('--dim', action='store_true', help='Independent low-luma cohort only')
    args = parser.parse_args()
    prepare(args.archive, args.out, args.dim)
