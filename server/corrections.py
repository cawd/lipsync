"""Private, explicit feedback. Ordinary inference does not write to disk."""

import hashlib
import sqlite3
from contextlib import closing
from datetime import datetime
from uuid import UUID

from cleanup import words
from samples import speaker_dir, validate_frames


def _key(text):
    return " ".join(words(text))


def feedback_columns(db):
    return {row[1] for row in db.execute("PRAGMA table_info(feedback)")}


def corrected_only(db):
    # Existing read-only archives retain their original four-column schema.
    return "kind = 'corrected'" if "kind" in feedback_columns(db) else "1"


def _migrate(db):
    db.execute("""CREATE TABLE IF NOT EXISTS feedback (
        clip TEXT UNIQUE NOT NULL, source TEXT NOT NULL,
        phrase TEXT NOT NULL, frames BLOB)""")
    columns = feedback_columns(db)
    for name, definition in (
        ("kind", "TEXT NOT NULL DEFAULT 'corrected'"),
        ("created_at", "TEXT"), ("session_id", "TEXT"), ("mode", "TEXT"), ("original", "TEXT"),
    ):
        if name not in columns:
            db.execute(f"ALTER TABLE feedback ADD COLUMN {name} {definition}")


def remember(speaker, original, phrase, frames=None, *, kind="corrected",
             created_at=None, session_id=None, mode=None):
    """Store one label per clip, or an explicit text-only preference without video."""
    original, phrase = (" ".join(text.split()) for text in (original, phrase))
    if any(not _key(text) or not text.isprintable() or len(text) > 240 for text in (original, phrase)):
        raise ValueError("Use a phrase of 1–240 characters containing at least one word.")
    if kind not in ("corrected", "confirmed") or mode not in (None, "silent"):
        raise ValueError("Unknown feedback kind or capture mode.")
    if kind == "confirmed" and (frames is None or phrase != original):
        raise ValueError("Confirmations require a clip and an unchanged transcript.")
    if created_at is not None:
        if not isinstance(created_at, str) or len(created_at) > 48 or "T" not in created_at:
            raise ValueError("Invalid capture time.")
        datetime.fromisoformat(created_at)
    if session_id is not None:
        if not isinstance(session_id, str):
            raise ValueError("Invalid capture session.")
        session_id = str(UUID(session_id))
    if frames is not None:
        validate_frames(frames)
    source = _key(original)
    identity = hashlib.sha256(frames).hexdigest() if frames else "text:" + source
    folder = speaker_dir(speaker)
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    path = folder / "corrections.sqlite3"
    path.touch(mode=0o600, exist_ok=True)
    with closing(sqlite3.connect(path)) as connection, connection:
        connection.execute("BEGIN IMMEDIATE")
        _migrate(connection)
        prior = connection.execute(
            "SELECT kind, created_at, session_id, mode FROM feedback WHERE clip=?", (identity,)
        ).fetchone()
        if prior:
            # A stale confirmation must never overwrite a correction. Retain the
            # original capture event when a clip is relabeled in another session.
            if kind == "confirmed":
                return
            created_at = prior[1] or created_at
            session_id = prior[2] or session_id
            mode = prior[3] or mode
        connection.execute("""INSERT OR REPLACE INTO feedback
            (clip, source, phrase, frames, kind, created_at, session_id, mode, original)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            (identity, source, phrase, frames, kind, created_at, session_id, mode, original))


def _rows(speaker, query, kind="corrected"):
    path = speaker_dir(speaker) / "corrections.sqlite3"
    if not path.exists():
        return []
    with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True)) as connection:
        columns = feedback_columns(connection)
        if not columns:
            return []
        if "kind" not in columns:
            if kind != "corrected":
                return []
            return connection.execute(query.format(kind="1")).fetchall()
        return connection.execute(query.format(kind="kind = ?"), (kind,)).fetchall()


def training_samples(speaker, *, kind="corrected"):
    # Bound the working set, never the archive.
    return _rows(speaker, """SELECT phrase, frames FROM feedback
        WHERE frames IS NOT NULL AND {kind} ORDER BY rowid DESC LIMIT 48""", kind)[::-1]


def personalize(speaker, beams):
    """Prefer an explicit whole-phrase correction. Keep the raw prediction available."""
    rows = _rows(speaker, "SELECT source, phrase FROM feedback WHERE {kind} ORDER BY rowid DESC LIMIT 512")
    preferences = dict(reversed(rows))
    top = _key(beams[0])
    match = preferences.get(top)
    if match is not None:
        return [match, *(text for text in beams if _key(text) != _key(match))][:3]

    # A corrected alternate is useful as a suggestion, never as an automatic
    # replacement for an unfamiliar top result. Avoid global name substitutions.
    for alternate in beams[1:]:
        suggestion = preferences.get(_key(alternate))
        if suggestion and _key(suggestion) != top:
            return [beams[0], suggestion,
                    *(text for text in beams[1:] if _key(text) != _key(suggestion))][:3]
    return beams
