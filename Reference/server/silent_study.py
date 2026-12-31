"""Fit a research-only projection to SoniSpeech training videos, isolated from the app."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re

from samples import FRAME_BYTES, validate_frames
from train import _fits_ctc, _phrase_key


def examples(folder, training):
    rows = json.loads((folder / 'manifest.json').read_text())
    if not rows:
        raise ValueError('Empty cohort')
    seen = set()
    prefix = 'train' if training else 'test'
    for row in rows:
        key, text = row['id'], row['reference']
        if not re.fullmatch(prefix + r'_\d+', key) or key in seen or not _phrase_key(text):
            raise ValueError('Invalid ID, partition or label')
        seen.add(key)
        video = (folder / (key + '.gray')).read_bytes()
        validate_frames(video)
        yield text, video


def training_set(source, test):
    # Keep reference words and holdout frames out of the optimizer, even if the
    # original release or local directory contains a duplicate under a new ID.
    phrases, hashes = set(), set()
    for text, video in examples(test, False):
        phrases.add(_phrase_key(text))
        hashes.add(hashlib.sha256(video).digest())
    result = []
    for text, video in examples(source, True):
        digest = hashlib.sha256(video).digest()
        if digest in hashes or _phrase_key(text) in phrases:
            raise ValueError('Overlap between recordings or held-out transcripts')
        hashes.add(digest)
        result.append((text, video))
    return result


def run(source, test, out):
    import torch
    from avsr import Recognizer
    from mac_adapter import export_projection
    from transfer_study import fit

    rows = training_set(source, test)
    out.mkdir(mode=0o700)
    os.environ['LIPSYNC_DATA'] = str(out)
    os.environ['LIPSYNC_MODEL'] = str(Path(__file__).resolve().parent / 'models/vsr_trlrs2lrs3vox2avsp_base.pth')
    torch.set_num_threads(3)
    torch.set_num_interop_threads(1)
    model = Recognizer(training=True)
    export_projection('stock', out / 'stock.bin')
    features = []
    for text, video in rows:
        labels = model.labels(text)
        if not _fits_ctc(labels, len(video) // FRAME_BYTES):
            raise ValueError('Insufficient frames for training label')
        features.append((labels, model.features(video)))
    print('Prepared', len(features), 'training examples', flush=True)
    for epoch, adapter in fit(model, features, .0015, 4):
        print('Pass', epoch, flush=True)
    # Fixed schedule. The test cohort is never used to choose a checkpoint.
    folder = out / 'silent'
    folder.mkdir()
    torch.save(dict(base_id=model.base_id, weights=adapter.state_dict()), folder / 'adapter.pt')
    export_projection('silent', out / 'silent.bin')
    (out / 'SOURCE.txt').write_bytes((source / 'SOURCE.txt').read_bytes())


if __name__ == '__main__':
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ('source', 'test', 'out'):
        parser.add_argument(key, type=Path)
    args = parser.parse_args()
    run(args.source, args.test, args.out)
