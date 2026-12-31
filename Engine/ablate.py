"""Offline crop and timing comparisons. Only edit counts leave this process."""
import argparse
import json
import os
from pathlib import Path
from time import perf_counter
import numpy as np

from evaluate import load_manifest, read_clip, words, word_errors, latency
from runner import Reader, ROOT, motion_gate


def resample(video, factor):
    """Linear temporal interpolation on one timeline, preserving both endpoints."""
    count = len(video)
    positions = np.linspace(0, count - 1, round(count * factor), dtype=np.float32)
    left = positions.astype(np.int32)
    w = (positions - left).astype(np.float32)[:, None, None]
    adjusted = (1 - w) * video[left] + w * video[np.minimum(left + 1, count - 1)]
    return np.rint(adjusted).astype(np.uint8)


def transform(mode, lips, face):
    pair = (lips, face)
    if mode in ('fast', 'slow'):
        return tuple(resample(x, 0.9 if mode == 'fast' else 1.1) for x in pair)
    if mode in ('tail', 'pad'):
        first = 3 if mode == 'pad' else 0
        return tuple(np.pad(x, ((first, 3), (0, 0), (0, 0)), mode='edge') for x in pair)
    if mode == 'trim':
        return tuple(x[3:] for x in pair) if len(lips) >= 25 else pair
    if mode == 'contrast':
        def normalize(x):
            return np.rint(np.clip((x.astype(np.float32) - x.mean()) *
                                   np.clip(42 / max(x.std(), 1), .8, 1.25) + 107, 0, 255)).astype(np.uint8)
        return tuple(normalize(x) for x in pair)
    if mode == 'base':
        return pair
    raise ValueError(mode)


def features(visual, mode, clip):
    lips, face, rgb_lips, rgb_face, flags = clip
    if mode.startswith('geometry:') or mode.startswith('registration:'):
        from geometry import variants as framing
        from registration import variants as stabilized
        kind, variant = mode.split(':')
        if kind == 'registration' and not (flags & 3).all():
            raise ValueError('Incomplete camera alignment')
        generate = framing if kind == 'geometry' else stabilized
        for key, x, y in generate(*clip[:4]):
            if key == variant:
                return visual.encode(x, y)
        raise ValueError(mode)
    if mode in ('cross', 'reverse', 'fuse', 'post', 'avg', 'rgb'):
        if not (flags & 3).all():
            raise ValueError('Incomplete camera alignment')
        if mode == 'cross':
            return visual.encode(lips, rgb_face)
        if mode == 'reverse':
            return visual.encode(rgb_lips, face)
        if mode == 'rgb':
            return visual.encode(rgb_lips, rgb_face)
        if mode == 'post':
            return (visual.encode(lips, face) + visual.encode(rgb_lips, rgb_face)) * 0.5
        if mode == 'avg':
            return visual.encode(*[((x.astype(np.uint16) + y + 1) // 2).astype(np.uint8)
                                   for x, y in ((lips, rgb_lips), (face, rgb_face))])
        from fusion import fuse
        return fuse(visual, *clip[:4])
    if mode in ('flip', 'mirror'):
        mirrored = [x[:, :, ::-1].copy() for x in (lips, face)]
        if mode == 'flip':
            return visual.encode(*mirrored)
        from fusion import fuse
        return fuse(visual, lips, face, *mirrored)
    if mode == 'lips':
        return visual.encode(lips)
    return visual.encode(*transform(mode, lips, face))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('manifest', type=Path)
    parser.add_argument('modes', nargs='+')
    parser.add_argument('--start', type=int, default=0)
    parser.add_argument('--stop', type=int, required=True)
    parser.add_argument('--bits', type=int, choices=(4, 8), default=4)
    args = parser.parse_args()
    os.environ.update(HF_HUB_OFFLINE='1', TRANSFORMERS_OFFLINE='1', TOKENIZERS_PARALLELISM='false')
    rows = load_manifest(args.manifest)[args.start:args.stop]
    if not rows or any(row['mode'] != 'silent' for row in rows):
        parser.error('Select a nonempty range of mouthed prompts')
    clips = [read_clip(args.manifest.parent / row['clip'], paired=True) for row in rows]
    reader = Reader(ROOT/'models', args.bits, 3)
    total = sum(len(words(r['reference'])) for r in rows)
    for spec in args.modes:
        mode, _, width = spec.partition('/')
        beam = int(width or 3)
        decoder = reader.decoder
        if mode == 'plain':
            from plain import Plain
            decoder = Plain(ROOT/'models'/'visual.safetensors')
            mode = 'base'
        edits, times = {}, []
        for row, clip in zip(rows, clips):
            t = perf_counter()
            text = ''
            if motion_gate(clip[0]):
                if mode == 'refine':
                    text = reader.transcribe(*clip[:2], refine=True)
                elif mode.startswith('joint:'):
                    _, alt, share = mode.split(':')
                    text = decoder.decode(features(reader.visual, 'base', clip), beam=beam,
                                          second=features(reader.visual, alt, clip), weight=float(share))
                elif mode == 'padcontrast':
                    text = decoder.decode(reader.visual.encode(*transform('pad', *transform('contrast', *clip[:2]))), beam=beam)
                else:
                    text = decoder.decode(features(reader.visual, mode, clip), beam=beam)
            times.append(1000 * (perf_counter()-t))
            edits[row['id']] = word_errors(words(row['reference']), words(text))
        print(json.dumps(dict(method=spec, bits=args.bits, edits=sum(edits.values()), words=total,
                              wer=round(100*sum(edits.values())/total, 2),
                              exact=list(edits.values()).count(0), latency_ms=latency(times),
                              word_edits=edits)), flush=True)


if __name__ == '__main__':
    main()
