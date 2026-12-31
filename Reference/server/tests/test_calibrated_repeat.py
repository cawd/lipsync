"""Synthetic public-style measurements. No model, native executable or real user archive."""
from collections import Counter
from dataclasses import replace
from hashlib import sha256
import json

import numpy as np
import pytest

from prime import calibrated_repeat as study
from prime import calibrated_repeat_native as bench


def examples():
    winner = study.gate.Evidence(text="wind blows from the east", sim=.54, ratio=.85,
                                 support=False, agrees=True, anchors=False, length=5, gap=4.,
                                 cost=5.2, avg=6., fragile=False, duration=60)
    return [winner] + [replace(winner, text=f"test message from {i}", sim=.43 - .02*i) for i in range(7)]


def test_motion_and_flow_keep_temporal_order_and_reject_flat_sequences():
    rng = np.random.default_rng(5)
    frames = rng.integers(0, 256, (44, 88, 88), dtype=np.uint8)
    for method in (study.trajectory, study.flow):
        assert method(np.zeros_like(frames)) is None
        sig = method(frames)
        assert sig.shape == (24, 160) and np.isfinite(sig).all()
        reverse = method(frames[::-1])
        scores = study.similarities([sig, reverse, None], [sig, reverse, None])
        np.testing.assert_allclose(scores[:2,:2].diagonal(), 1, atol=1e-6)
        assert scores[0,1] < .95 and scores[0,1] == pytest.approx(scores[1,0])
        assert np.isneginf(scores[:,2]).all() and np.isneginf(scores[2]).all()
        with pytest.raises(ValueError):
            method(frames[:4])


def test_held_out_speaker_cannot_open_pixels_or_replace_a_log(tmp_path):
    key = "liptype_p02_v07_ph05_1234567890"
    with pytest.raises(ValueError, match="development users"):
        study.load(tmp_path, key, {})
    key = key.replace("p02", "p01")
    pixels = bytes(7744*5)
    (tmp_path / (key+".gray")).write_bytes(pixels)
    assert study.load(tmp_path, key, {key:dict(frames=5, sha256=sha256(pixels).hexdigest())}).shape == (5,88,88)
    with pytest.raises(ValueError, match="Changed"):
        study.load(tmp_path, key, {key:dict(frames=6, sha256=sha256(pixels).hexdigest())})
    (tmp_path / "memory-mixed-dev.json").write_text("{}")
    with pytest.raises(ValueError, match="Unrecognized"):
        study.development_logs(tmp_path)


def test_removed_target_never_influences_motion_calibration_or_choice():
    rows = examples()
    selected = tuple(range(7))
    paths = ["let us get more books"]
    scores = np.array([.65, .5, .4, .3, .2, .1, .0, .9])
    background = np.eye(8)

    def replay():
        return study.evaluate_query(rows, paths, selected, scores, background, scores, background)

    original = replay()
    assert original["current"] is None and original["broader"] == original["verified"] == 0
    rows[7] = replace(rows[7], sim=.99, cost=1., gap=1.)
    scores[7] = 1.
    background[7] = background[:,7] = 1.
    assert replay() == original
    scores[2] = .9
    assert replay()["verified"] is None
    scores[2] = .4
    background[:, :] = .7
    assert replay()["verified"] is None and replay()["flow_extend"] is None
    assert study.motion_pick(selected[:5], scores, background) is None


@pytest.mark.parametrize("danger", [
    "Do not leave the package outside", "Don't leave the package outside",
    "I can’t leave the package outside", "Take twelve packages to the station",
    "The package costs 85 dollars", "My name is Robin Taylor",
    "This is Jamie with the report", "Call Julia at the station",
])
def test_new_automatic_choices_decline_sensitive_content_in_any_beam(danger):
    entries = examples()
    top = "let us get more books"
    eligible = list(range(8))
    assert study.decisions(entries, [top], eligible) == (None, 0)
    assert study.decisions(entries, [top, danger], eligible) == (None, None)
    entries[0] = replace(entries[0], text=danger)
    assert study.decisions(entries, [top], eligible) == (None, None)


def test_conflicts_and_short_messages_stay_out_of_expansion():
    rows = examples()
    top = "let us get more books"
    assert study.decisions(rows, [top, "wind blows from the west"], list(range(8))) == (None, None)
    assert study.decisions(rows, [top], list(range(5))) == (None, None)
    rows[0] = replace(rows[0], length=4)
    assert study.decisions(rows, [top], list(range(8))) == (None, None)
    assert study.shortened("send the file after review", "send the file")
    assert study.shortened("tomorrow morning", "please come tomorrow morning")
    assert not study.shortened("send the file now", "send the file later")


def test_veto_trades_recall_for_precision_and_cannot_reselect_a_different_label():
    candidate = 2
    data = np.array([.1,.6,.2,.3,.2,.4])
    references = np.full((6,6), .35)
    assert study.flow_check(range(6), candidate, data, references, extend=False) is None
    assert study.flow_check(range(5), candidate, data, references, extend=False) == candidate
    assert study.flow_check(range(5), candidate, data, references, extend=True) is None
    data[2] = .55
    assert study.flow_check(range(6), candidate, data, references, extend=False) == candidate
    assert study.flow_check(range(6), candidate, data, references, extend=True) is None


def test_precision_uses_absent_queries_and_wrong_repeats_at_a_fixed_rate():
    present = Counter(queries=100, current_hits=50, current_wrong=1)
    absent = Counter(queries=100, current_wrong=1)
    result = study.precision_scenario(present, absent, "current", .01)
    assert result == dict(true_per_10000=50., false_per_10000=100., precision=.3333)
    assert study.precision_scenario(present, absent, "verified", .05)["precision"] is None


def test_native_plan_rejects_wrong_class_counts_even_if_total_is_right(monkeypatch):
    samples = [f"enroll{i}" for i in range(8)]
    labels = {k:f"saved {i}" for i,k in enumerate(samples)}
    queries = ["q1", "q2", "q3"]
    first, _ = study.sparse(samples)
    labels.update(q1=labels[samples[first]], q2="other message", q3="additional words")
    groups = {1:(samples,queries), 12:(["unused"],[])}
    monkeypatch.setattr(bench, "SIZES", {1:(8,3,2,1), 12:(1,0,0,0)})
    monkeypatch.setattr(bench, "EXPECTED", dict(sparse=(1,2)))
    batch, = bench.plan(labels, groups, "sparse")
    assert batch[3] == 1 and len(batch[1]) == 2 and batch[2] == queries
    labels["q1"] = "changed to absent"
    with pytest.raises(ValueError, match="prompt classes"):
        bench.plan(labels, groups, "sparse")
    with pytest.raises(ValueError):
        bench.plan(labels, {1:(samples,queries)}, "sparse")


def test_native_manifest_has_no_query_labels_ids_or_source_links(monkeypatch, tmp_path):
    monkeypatch.setattr(study, "load", lambda *args: np.zeros((5,88,88), np.uint8))

    def fake(folder, reader, n, count):
        assert (reader, n, count) == ("Quick", 1, 2)
        raw = (folder / "repeat.json").read_text()
        assert "private" not in raw and "test-query" not in raw
        samples = json.loads(raw)
        assert samples[0]["phrase"] == "enrolled words"
        assert all(r["phrase"] == "" and r["beams"] == [] for r in samples[1:])
        assert all(not f.is_symlink() for f in folder.iterdir())
        return "fake-only"

    monkeypatch.setattr(bench.native, "run", fake)
    assert bench.benchmark(tmp_path, {}, ["private"], ["enrolled words"], ["test-query","next"]) == "fake-only"


def test_native_unsaved_and_removed_controls_are_distinct_and_never_count_manual_as_automatic():
    labels = ["save the letter", "leave it outside"]
    targets = [labels[0], "a different message"]
    one = dict(index=2, beams=["wrong draft"], nearest=0, automatic=-1, legacy=-1, manual=0, removing=[1,-1])
    two = dict(index=3, beams=["wrong draft"], nearest=0, automatic=-1, legacy=-1, manual=1, removing=[-1,-1])
    result = bench.score(labels, targets, [one,two], 1)
    assert result["removed"] == dict(queries=1, false_matches=1)
    assert result["repeats"]["manual_hit"] == 1 and result["repeats"]["automatic_hit"] == 0
    assert result["unsaved"]["automatic_wrong"] == 0 and result["unsaved"]["manual_wrong"] == 1
    assert "wrong draft" not in json.dumps(result)
    with pytest.raises(ValueError, match="misclassified"):
        bench.score(labels, targets, [one,two], 2)
    for invalid in [dict(one, removing=[0,-1]), dict(one, nearest=2), dict(one, automatic=1), dict(one, beams=[])]:
        with pytest.raises(ValueError):
            bench.score(labels, targets, [invalid,two], 1)


def test_native_marker_agreement_with_a_wrong_beam_is_not_agreement_with_the_prompt():
    labels = ["please send the parcel now"]
    targets = ["please do not send the parcel now"]
    row = dict(index=1, beams=["send the parcel"], nearest=0, automatic=0,
               legacy=-1, manual=-1, removing=[-1])
    result = bench.score(labels, targets, [row], 0)
    assert set(result) == {"unsaved"}
    counts = result["unsaved"]
    assert counts["raw_marker_mismatch"] == counts["automatic_marker_wrong"] == 1
    assert counts["automatic_marker_changed"] == 0 and counts["automatic_context_flags"] == 1
    assert counts["manual_marker_wrong"] == 0


def test_hard_decoys_leave_out_the_target_before_selecting_nearest_wrong():
    samples = [f"sample_person_v10_{i}" for i in range(8)]
    entries = examples()
    query = "sample_person_v10_query"
    groups = dict(study.panels(samples, query, entries, 0, (1,3)))
    assert 0 not in groups["removed"] and groups["hard_six"] == (1,3,4,5,6,7)
    assert groups["unsaved"] == (1,3) and "sparse_repeats" not in groups
