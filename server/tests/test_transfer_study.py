"""Synthetic examples only. Offline diagnostic isolation and phrase balancing."""
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from transfer_study import aggregate, transfer_samples


def test_feedback_disjoint_and_deduplicated():
    seen = []
    def features(clip):
        seen.append(clip)
        return torch.ones(1, 2, 8)

    model = SimpleNamespace(features=features, labels=lambda t: torch.tensor([1, 2]))
    samples = [("Calibrated", b"base"), ("Reserved", b"validation")]
    extra = [("on", b"new"), ("déf", b"new"), ("ReSérved!!!", b"other"),
             ("different label", b"validation"), ("again", b"base"), ("calibrated", b"changed")]
    assert [t for t, _ in transfer_samples(model, samples, extra)] == ["déf"]
    assert seen == [b"new"]


def test_aggregate_scores_each_distinct_phrase_equally(capsys):
    model = SimpleNamespace(hypotheses=lambda f, _: [f])
    rows = [("One!", "one"), ("ONE", "one"), ("Second phrase", "wrong phrase")]
    assert aggregate(model, rows, None) == dict(
        clips=3, words=4, errors=1, exact=2, phrase_wer=0.25)
    assert capsys.readouterr() == ("", "")


def test_report_requires_all_readers_and_binds_projection(tmp_path):
    import hashlib
    import json
    from transfer_study import save_report

    (tmp_path / "candidate").mkdir()
    (tmp_path / "candidate/adapter.pt").write_bytes(b"test")
    (tmp_path / "projection.bin").write_bytes(b"projection")
    scores = [dict(stage="validation", model=name, clips=6, words=38, errors=e, exact=3, phrase_wer=0.1)
              for name, e in [("stock", 6), ("active", 4), ("candidate", 2)]]
    with pytest.raises(ValueError):
        save_report(tmp_path, scores[:2], 0.0015, 4)
    save_report(tmp_path, scores, 0.0015, 4)
    report = json.loads((tmp_path / "report.json").read_text())
    assert report["validation"]["candidate"]["errors"] == 2
    assert report["sha256"]["projection.bin"] == hashlib.sha256(b"projection").hexdigest()
