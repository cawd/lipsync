import json
import sqlite3
from contextlib import closing

from seed_phrases import seed


def test_preferences_import_once_without_video(tmp_path):
    source = tmp_path / "corrections.sqlite3"
    output = tmp_path / "personal/phrases.json"
    with closing(sqlite3.connect(source)) as db, db:
        db.execute("CREATE TABLE feedback(source TEXT, phrase TEXT, frames BLOB)")
        db.executemany("INSERT INTO feedback VALUES (?, ?, ?)", [
            ("The_team!", "The theme", b"private"),
            ("the team", "The team.", b"other"),
        ])
    seed(source, output)
    assert json.loads(output.read_text()) == {"the team": "The team."}
    output.write_text("{}")
    seed(source, output)
    assert output.read_text() == "{}"
