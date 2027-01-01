"""Write the pinned first-run manifest that ships inside the Mac app.

Run after changing the pins in prepare.py:
    uv run --project Engine --frozen Engine/manifest.py
"""

import hashlib
import json
from pathlib import Path

import prepare

ROOT = Path(__file__).resolve().parent
MANIFEST = ROOT / "models.json"

SIZES = {
    prepare.VISUAL: 4847720701,
    "visual.safetensors": 827243946,
    "pieces.json": 13215,
    "config.json": 3331,
    "model.safetensors.index.json": 123592,
    "tokenizer.json": 19989343,
    "model-00001-of-00002.safetensors": 5349771222,
    "model-00002-of-00002.safetensors": 600449850,
}


def _url(repo, revision, filename):
    return f"https://huggingface.co/{repo}/resolve/{revision}/{filename}"


def _id(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()[:12]


def build():
    repo, revision, files = prepare.RERANKER
    models = {
        "flare": {
            "source": {"name": "large-finetuned.pt", "url": _url(prepare.FLARE, prepare.FLARE_REV, prepare.VISUAL),
                       "sha256": prepare.VISUAL_SHA, "size": SIZES[prepare.VISUAL],
                       "repo": prepare.FLARE, "revision": prepare.FLARE_REV, "remote": prepare.VISUAL},
            "exports": [{"name": n, "sha256": prepare.EXPORTS[n], "size": SIZES[n]}
                        for n in ("visual.safetensors", "pieces.json")],
        },
        "files": [{"name": f"qwen35-9b/{n}", "url": _url(repo, revision, n), "sha256": d,
                   "size": SIZES[n], "repo": repo, "revision": revision, "remote": n}
                  for n, d in files.items()],
    }
    models["id"] = _id(models)
    return models


def render():
    return json.dumps(build(), indent=1) + "\n"


if __name__ == "__main__":
    MANIFEST.write_text(render())
