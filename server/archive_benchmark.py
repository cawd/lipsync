"""Make a private resumable snapshot of the 5k evaluation inputs and audit hashes."""
from pathlib import Path
import argparse
import hashlib
import json
import os
import shutil
from tempfile import TemporaryDirectory

from eval5k import WORK, TARGET, GROUPS, inputs, restore
from progress import save


def audit(folder):
    seen, keys = set(), set()
    clips = []
    groups = {}
    for key in GROUPS:
        start = len(clips)
        for item in inputs(folder, key, seen, keys):
            clips.append(dict(id=item["id"], group=key, sha256=item["hash"],
                              label=hashlib.sha256(item["reference"].encode()).hexdigest(),
                              words=item["words"]))
            if len(clips) == TARGET:
                break
        groups[key] = len(clips) - start
        if len(clips) == TARGET:
            break
    if len(clips) != TARGET:
        raise ValueError(f'Only {len(clips)} eligible clips')
    # The worker may switch collections while another manifest is still
    # arriving. Check each collection's ordered prefix independently.
    pending = {g:iter([c for c in clips if c["group"]==g]) for g in GROUPS}
    for scored in restore():
        expected = next(pending[scored["group"]], None)
        if expected is None or (scored["id"], scored["hash"]) != (expected["id"], expected["sha256"]):
            raise ValueError("Input order differs from the scored prefix within a collection")
    return dict(counts=groups, words=sum(c["words"] for c in clips), inputs=clips)


def archive(source):
    WORK.mkdir(parents=True, exist_ok=True, mode=0o700)
    dest = WORK / "inputs"
    if not dest.exists():
        with TemporaryDirectory(dir=WORK) as tmp:
            for group in GROUPS:
                src = source / group
                if not (src/"SOURCE.txt").exists():
                    raise FileNotFoundError("Wait for the importer to finish")
                shutil.copytree(src, Path(tmp)/group,
                                ignore=shutil.ignore_patterns("*.mp4", "*.flv", "*.log", "*.part"))
            result = audit(Path(tmp))
            Path(tmp).rename(dest)
    else:
        result = audit(dest)
    manifest = WORK / "selection.json"
    if manifest.exists() and json.loads(manifest.read_bytes()) != result:
        raise ValueError("Archived selection changed")
    save(manifest, json.dumps(result))
    print(result["counts"], result["words"], "reference words")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=Path('/tmp/ls5k'))
    os.umask(0o077)
    archive(parser.parse_args().source)
