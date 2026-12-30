"""Copy only explicit whole-phrase corrections for first native Mac launch."""

import json
import os
import re
import sqlite3
from contextlib import closing
from pathlib import Path

from corrections import corrected_only
from samples import atomic_writer


def seed(source: Path, destination: Path):
    if not source.is_file() or destination.exists():
        return
    with closing(sqlite3.connect(source.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        rows = db.execute(f"SELECT source,phrase FROM feedback WHERE {corrected_only(db)} ORDER BY rowid").fetchall()
    preferences = {" ".join(re.findall(r"[^\W_]+", key.lower())): phrase for key, phrase in rows}
    if preferences:
        with atomic_writer(destination) as out:
            out.write(json.dumps(preferences, ensure_ascii=False).encode())


if __name__ == "__main__":
    os.umask(0o077)
    seed(Path(__file__).parent / "data/parker/corrections.sqlite3",
         Path.home() / "Library/Application Support/LipSync/phrases.json")
