"""Entirely synthetic learning archive and native queue."""
import hashlib
import json
import sqlite3
from contextlib import closing
from uuid import UUID, uuid4

import pytest

import mac_learn
from corrections import personalize, remember, training_samples
from export_dataset import export
from samples import FRAME_BYTES, save_sample
from seed_phrases import seed

DATE = "2026-10-20T19:17:00Z"
SESSION = "A6DDE711-D540-409F-8C57-D0C7C6FD9C71"


@pytest.fixture
def speaker(tmp_path, monkeypatch):
    monkeypatch.setenv("LIPSYNC_DATA", str(tmp_path))
    path = tmp_path / "parker"
    path.mkdir()
    return path


def video(i):
    return bytes([i]) * (5 * FRAME_BYTES)


def confirm(i, phrase, session=SESSION):
    remember("parker", phrase, phrase, video(i), kind="confirmed", created_at=DATE,
             session_id=session, mode="silent")


def legacy(speaker):
    db = speaker / "corrections.sqlite3"
    with closing(sqlite3.connect(db)) as conn, conn:
        conn.execute("""CREATE TABLE feedback (clip TEXT UNIQUE NOT NULL, source TEXT NOT NULL,
                         phrase TEXT NOT NULL, frames BLOB)""")
        conn.execute("INSERT INTO feedback VALUES (?,?,?,?)",
                     (hashlib.sha256(video(1)).hexdigest(), "new", "Knew", video(1)))
    return db


def test_migration_dedup_and_correction_takes_priority(speaker, tmp_path):
    db = legacy(speaker)
    assert training_samples("parker", kind="confirmed") == []
    assert training_samples("parker") == [("Knew", video(1))]
    confirm(2, "New")
    confirm(2, "New", str(uuid4()))
    # A newer confirmation cannot override a correction for the same source text.
    assert personalize("parker", ["New", "Few"]) == ["Knew", "New", "Few"]
    assert training_samples("parker", kind="confirmed") == [("New", video(2))]
    assert training_samples("parker") == [("Knew", video(1))]
    seed(db, tmp_path / "prefs.json")
    assert json.loads((tmp_path / "prefs.json").read_text()) == {"new": "Knew"}

    remember("parker", "New", "Now", video(2), session_id=str(uuid4()), created_at="2026-11-03T11:30:00Z")
    confirm(2, "New")
    assert training_samples("parker", kind="confirmed") == []
    assert personalize("parker", ["New"])[0] == "Now"
    with closing(sqlite3.connect(db)) as conn:
        assert conn.execute("""SELECT kind,original,phrase,session_id,created_at,mode
                              FROM feedback ORDER BY rowid""").fetchall() == [
            ("corrected", None, "Knew", None, None, None),
            ("corrected", "New", "Now", SESSION.lower(), DATE, "silent")
        ]


@pytest.mark.parametrize("invalid", [
    {"kind": "other"}, {"mode": "other"}, {"created_at": "oops"}, {"session_id": "oops"},
    {"phrase": "Changed"}, {"frames": None},
])
def test_invalid_confirmation_never_enters_database(speaker, invalid):
    args = dict(original="Hello", phrase="Hello", kind="confirmed", frames=video(2))
    with pytest.raises(ValueError):
        remember("parker", **(args | invalid))
    assert not (speaker / "corrections.sqlite3").exists()


def test_native_pending_confirmation(tmp_path, speaker):
    root = tmp_path / "Learning"
    item = root / "pending" / str(uuid4())
    item.mkdir(parents=True)
    (item / "frames.gray").write_bytes(video(2))
    (item / "metadata.json").write_text(json.dumps(dict(
        original="Hello", phrase="Hello", kind="confirmed", createdAt=DATE,
        sessionID=SESSION, mode="silent")))
    assert mac_learn.run(root, speaker)["state"] == "waiting"
    assert not item.exists()
    with mac_learn.workspace(root):
        assert training_samples("parker") == []
        assert training_samples("parker", kind="confirmed") == [("Hello", video(2))]
        path = root / "parker" / "corrections.sqlite3"
        seed(path, root / "prefs.json")
        assert not (root / "prefs.json").exists()
        with closing(sqlite3.connect(path)) as conn:
            assert conn.execute("SELECT created_at,session_id,mode FROM feedback").fetchone() == (
                DATE, SESSION.lower(), "silent")


def manifest(folder):
    return [json.loads(line) for line in (folder / "manifest.jsonl").read_text().splitlines()]


def test_reproducible_export_includes_old_clips_and_preserves_groups(tmp_path, speaker):
    db = legacy(speaker)
    remember("parker", "text", "text only")
    confirm(2, "First")
    confirm(3, "Café!")
    second = str(uuid4())
    confirm(4, "CAFE", second)
    confirm(5, "Last", second)
    for i in range(6, 60):
        confirm(i, f"Test phrase {i}", str(UUID(int=i)))
    assert len(training_samples("parker", kind="confirmed")) == 48
    before = db.read_bytes()
    output = tmp_path / "dataset"
    summary = export(speaker, output)
    assert summary == export(speaker, tmp_path / "again")
    for filename in ("manifest.jsonl", "dataset.json"):
        assert (output / filename).read_bytes() == (tmp_path / "again" / filename).read_bytes()
    assert summary["clips"] == 59 and summary["durationSeconds"] == 59 * 5 / 25
    assert summary["kinds"] == {"corrected": 1, "confirmed": 58}
    assert set(summary["splits"]) == {"train", "validation", "test"}
    records = {row["phrase"]: row for row in manifest(output)}
    assert records["Knew"]["split"] == "train"
    assert len({records[p]["split"] for p in ("First", "Café!", "CAFE", "Last")}) == 1
    assert records["First"]["sessionID"] == SESSION.lower()
    assert records["First"]["original"] == "First" and records["First"]["mode"] == "silent"
    for row in records.values():
        path = output / row["path"]
        assert hashlib.sha256(path.read_bytes()).hexdigest() == row["sha256"]
        assert row["durationSeconds"] == 0.2 and row["frameCount"] == 5
        assert path.stat().st_mode & 0o077 == 0
    with pytest.raises(FileExistsError):
        export(speaker, output)
    with pytest.raises(ValueError):
        export(speaker, speaker / "unsafe")
    assert before == db.read_bytes()


def test_export_holds_out_all_connected_labels_and_calibration_duplicates(tmp_path, speaker):
    save_sample("parker", 3, "Custom reserved", video(3))
    save_sample("parker", 1, "Other prompt", video(1))
    confirm(1, "Did you find the NEW address")
    confirm(2, "Connected by session")
    confirm(4, "Custom reserved!", str(uuid4()))
    confirm(5, "Legacy", None)
    output = tmp_path / "dataset"
    summary = export(speaker, output)
    assert summary["splits"] == {"validation": 4, "train": 1}
    rows = {row["phrase"]: row for row in manifest(output)}
    assert rows["Other prompt"]["otherLabels"][0]["kind"] == "confirmed"
    assert rows["Legacy"]["split"] == "train"
    assert rows["Custom reserved!"]["split"] == "validation"


def test_export_reads_original_schema_and_aborts_on_invalid_data(tmp_path, speaker):
    db = legacy(speaker)
    before = db.read_bytes()
    assert export(speaker, tmp_path / "first")["kinds"] == {"corrected": 1}
    assert db.read_bytes() == before
    (speaker / "00.clip").write_bytes(b"Label\nshort")
    with pytest.raises(ValueError):
        export(speaker, tmp_path / "bad")
    assert not (tmp_path / "bad").exists()
