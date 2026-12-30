"""Synthetic examples only. No personal reader, data or checkpoints required."""
import sqlite3

import pytest

torch = pytest.importorskip("torch")
from adapter_study import folds
from compare_readers import groups, measure
from samples import FRAME_BYTES
from vocabulary_study import contains, credit


def test_folds_do_not_use_the_six_promotion_clips():
    training = {i for i in range(24) if i % 4 != 3}
    seen = []
    for fit, check in folds():
        assert len(fit) == 12 and len(check) == 6
        assert not set(fit).intersection(check)
        assert set(fit + check) == training
        seen.extend(check)
    assert sorted(seen) == sorted(training)


def test_readonly_snapshot_omits_text_only(tmp_path):
    clip = bytes(5 * FRAME_BYTES)
    for i in range(24):
        (tmp_path / f"{i:02d}.clip").write_bytes(f"sample {i}\n".encode() + clip)
    db = sqlite3.connect(tmp_path / "corrections.sqlite3")
    db.execute("CREATE TABLE feedback(phrase TEXT, frames BLOB)")
    db.executemany("INSERT INTO feedback VALUES (?, ?)", [("text only", None), ("synthetic", clip)])
    db.commit()
    db.close()
    data = groups(tmp_path)
    assert len(data["calibration_train"]) == 18
    assert [p for p, _ in data["calibration_validation"]] == [f"sample {i}" for i in range(3, 24, 4)]
    assert data["corrections"] == [("synthetic", clip)]


def test_top_three_ceiling_counts_misses_and_excludes_fourth_place():
    clip = bytes(5 * FRAME_BYTES)
    guesses = iter([["go", "go home!", "go home now"], [], ["wait here", "late", "weight", "wait"]])
    metrics = measure([("Go home", clip), ("come back", clip), ("wait", clip)], lambda _: next(guesses))
    assert (metrics["words"], metrics["errors"], metrics["oracle3"]) == (5, 4, 3)
    assert (metrics["exact"], metrics["exact3"], metrics["empty"]) == (0, 1, 1)
    assert metrics["duration_s"] == 0.6


@pytest.mark.parametrize("early", [True, False])
def test_hint_is_refunded_on_mismatch_and_capped_on_repeat(early):
    def bonus(sequence):
        total = 0
        for i, token in enumerate(sequence):
            scores = torch.zeros(8)
            credit(scores, sequence[:i], [2, 3, 4], 6, early)
            total += scores[token].item()
        return total

    assert bonus([2]) == pytest.approx(3.9 if early else 2)
    assert bonus([2, 3, 5]) == pytest.approx(0, abs=1e-6)
    assert bonus([2, 3, 2, 3, 4]) == pytest.approx(6)
    assert bonus([2, 3, 4, 2, 3, 4]) == pytest.approx(6)
    assert contains("Meet JO Hill!", ["jo", "hill"])
    assert not contains("Meet Jo Hills", ["jo", "hill"])
