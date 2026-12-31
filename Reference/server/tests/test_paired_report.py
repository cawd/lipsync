from itertools import product
import json

import pytest

pytest.importorskip("torch")
from prime import paired_report as report


def test_operation_counts_match_standard_distance_and_oracle():
    sequences = [" ".join(p) for n in range(4) for p in product(["a", "b"], repeat=n)]
    for a, b in product(sequences, repeat=2):
        assert sum(report.edits(a, b)) == report.beam.ev.word_errors(a, b)
    assert report.edits("go a bit", "go a lot") == (1, 0, 0)
    assert report.edits("go a bit", "go bit") == (0, 1, 0)
    assert report.edits("go now", "go right now") == (0, 0, 1)
    scores, costs = report.metrics(["Go now!", "Almost there"], [["Go right now", "go now"], [""]])
    assert scores == dict(clips=2, words=4, errors=3, substitutions=0, insertions=1,
                          deletions=2, best3=2, exact=0, exact_best3=1, wer=.75)
    assert costs == [1, 2]
    with pytest.raises(ValueError):
        report.metrics(["hello"], [])
    with pytest.raises(ValueError):
        report.metrics(["hello"], [[]])


def test_bootstrap_samples_whole_people_and_weights_by_words():
    # The first person's two offsetting edits must always move together.
    result = report.compare(["X", "X", "Y"], [1, 1, 8], [1, 0, 4], [0, 1, 0], draws=1000)
    assert result["delta_pp"] == -40 and result["delta_errors"] == -4
    assert result["ci95_pp"] == [-50, 0]
    assert result["speakers_improved"] == 1 and result["speakers_hurt"] == 0
    assert result["improved"] == 2 and result["hurt"] == 1
    with pytest.raises(ValueError):
        report.compare(["X", "Y"], [1], [1, 0], [1, 1])


def test_strict_gate_and_no_identifiers(monkeypatch):
    monkeypatch.setattr(report, "DRAWS", 100)
    groups = ["anonymous-one", "anonymous-two"]
    refs = ["private first", "private second"]
    arms = {"prior": [1, 1], "continue": [0, 1], "paired": [1, 0]}
    assert not report.summarize(groups, refs, arms)["paired_beats_both"]
    arms.update(paired=[0, 0], selfview=[1, 1])
    result = report.summarize(groups, refs, arms)
    assert result["paired_beats_both"]
    assert result["comparisons"]["paired_vs_selfview"]["delta_pp"] == -50
    assert "anonymous" not in json.dumps(result) and "private" not in json.dumps(result)


def test_fixed_pass_arms_and_teacher_identity():
    packet = dict(base_sha256=report.BASE, complete=True, layers=list(range(12)), train_projection=True,
                  epoch=5, initial_sha256=report.PUBLIC_PRIOR, batch_size=6, processed=555,
                  clips=555, lr=.000004, seed=42, shift=True, augment=True, dataset_sha256=report.TRAIN)
    report.verify_packet(packet, "continue")
    paired = dict(packet, teacher="paired", teacher_sha256="a"*64, pairs=554,
                  kl_weight=.1, kept_tokens=120, train_tokens=130)
    report.verify_packet(paired, "paired")
    for bad in (dict(epoch=4), dict(complete=False), dict(initial_sha256="b"*64), dict(kl_weight=1),
                dict(teacher_sha256=report.TRAIN), dict(teacher_sha256=report.SPLIT), dict(kept_tokens=0)):
        with pytest.raises(ValueError):
            report.verify_packet({**paired, **bad}, "paired")
    with pytest.raises(ValueError):
        report.verify_packet(paired, "continue")
    report.verify_packet(dict(paired, teacher="selfview", teacher_sha256=report.TRAIN, pairs=555), "selfview")


def test_alignment_uses_stable_length_order_even_with_ties(tmp_path):
    rows = []
    for i in range(97):
        name = f"TaL80_{i%12:02}fi_{i:03}_sil"
        (tmp_path / (name+".gray")).write_bytes(bytes(1 + i%3))
        rows.append(dict(id=name, reference=str(i) + " one" * (7 if i < 82 else 6)))
    (tmp_path / "manifest.json").write_text(json.dumps(rows))
    order = sorted(range(97), key=lambda i: i%3)
    labels = [rows[i]["reference"] for i in order]
    groups, actual = report.aligned_rows(tmp_path, [(None, labels)], report.SPLIT)
    assert actual == labels
    assert groups == [f"{i%12:02}fi" for i in order]
    with pytest.raises(ValueError):
        report.aligned_rows(tmp_path, [(None, labels[::-1])], report.SPLIT)
    with pytest.raises(ValueError):
        report.aligned_rows(tmp_path, [(None, labels)], "bad")
