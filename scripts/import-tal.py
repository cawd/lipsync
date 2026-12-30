"""Resample already mouth-centered TaL80 silent clips. No audio input or labels at inference."""
import argparse
import json
import re
from pathlib import Path

import av
import numpy as np


def prepare(source, dest):
    dest.mkdir(mode=0o700)
    rows = []
    for path in sorted(source.glob('*.mp4')):
        if not re.fullmatch(r'\d+_x?sil', path.stem):
            continue
        reference = path.with_suffix('.txt').read_text().splitlines()[0].strip()
        with av.open(str(path)) as container:
            frames = []
            times = []
            for frame in container.decode(video=0):
                if (frame.width, frame.height) != (320, 240):
                    raise ValueError('Expected a 320 x 240 lip camera')
                # Match the 88-pixel square input. Extend the narrow vertical
                # field instead of stretching the lips or trimming the corners.
                frame = frame.reformat(width=88, height=66, format='gray')
                frames.append(np.pad(frame.to_ndarray(), ((11, 11), (0, 0)), mode='edge'))
                times.append(frame.time)
            t = np.array(times) - times[0]
            indices = [np.abs(t - x).argmin() for x in np.arange(0, t[-1], .04)]
            rows.append(dict(id=path.stem, reference=reference))
            if 5 <= len(indices) <= 375:
                (dest / (path.stem + '.gray')).write_bytes(b''.join(frames[i].tobytes() for i in indices))
    if not rows:
        raise ValueError('No TaL80 silent clips found')
    (dest / 'manifest.json').write_text(json.dumps(rows))
    print(len(rows), 'prompts')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('out', type=Path)
    args = parser.parse_args()
    prepare(args.source, args.out)
