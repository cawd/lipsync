"""Synthetic checks for both frozen SSR assignments. No inference or downloads."""
from hashlib import sha256

import numpy as np
import pytest

from prime import ssr_direct as direct, ssr_proxy as proxy, ssr_validation as audit


def pin(data):
    return sha256(data).hexdigest()


def test_direct_id_changes_numbers_only_and_restores_protocol(monkeypatch):
    rows = [{"id": "x", "number": 123}, {"id": "z", "number": 578}]
    before = proxy.encode(rows)
    after = proxy.encode([{"id": "x", "number": 121}, {"id": "z", "number": 576}])
    monkeypatch.setattr(direct, "FIRST", pin(before))
    monkeypatch.setattr(direct, "PLAN", pin(after))
    monkeypatch.setattr(proxy, "PLAN", pin(before))
    assert direct.direct_plan(before) == after
    with pytest.raises(ValueError):
        direct.direct_plan(after)
    old = (proxy.PROXY, proxy.SOURCE, proxy.CLIPS, proxy.PLAN)
    with pytest.raises(RuntimeError):
        with direct.protocol():
            assert proxy.PLAN == pin(after) and proxy.CLIPS == direct.CLIPS
            assert b"Direct filename" in proxy.SOURCE
            raise RuntimeError("test restoration")
    assert old == (proxy.PROXY, proxy.SOURCE, proxy.CLIPS, proxy.PLAN)


def test_motion_measures_edge_repetition_and_empty_span():
    rng = np.random.default_rng(7)
    core = rng.integers(0, 220, (30, 60, 79), dtype=np.uint8)
    x = np.pad(core, ((0, 0), (16, 12), (6, 3)), mode="edge")
    out = audit.motion(x)
    assert (out["top"], out["bottom"], out["left"], out["right"]) == (16, 12, 6, 3)
    assert out["middle"] > 0 and out["frames"] == 30
    static = audit.motion(np.zeros_like(x))
    assert static["span"] == 0 and static["stationary"] == 1


def test_report_timing_uses_source_cutoff_and_apostrophes_only_for_denominator():
    texts = [{"reference": "Not included."}, {"reference": "It’s our test."}]
    numbers = np.array([147, 148])
    clips = [{"frames": 20}, {"frames": 60}]
    result = audit.timing_check(texts, numbers, clips)
    assert result == dict(sample_words=5, report_clips=1, report_words=3,
                          report_frames=60, report_words_per_second=1.25)
    assert len(audit.mac.words(texts[1]["reference"])) == 4


def test_permutations_are_seeded_bijections_within_strata():
    kinds = np.array(["sx", "si", "sx", "si", "sx"])
    p = audit.permutations(kinds, 80, 91)
    assert np.array_equal(p, audit.permutations(kinds, 80, 91))
    assert (kinds[p] == kinds).all()
    assert (np.sort(p, 1) == np.arange(5)).all() and np.any(p[0] != p[-1])
    assert audit.correlation(np.ones(5), np.arange(5), p) is None
    result = audit.correlation(np.arange(5), np.arange(5), p)
    assert result["value"] == 1 and result["null_mean"] < 1 and result["p"] > 0


def test_rare_token_definition_and_distractors():
    a = [dict(reference="The red piano"), dict(reference="The blue piano"), dict(reference="Silver chain")]
    h = [dict(hypothesis="the red piano"), dict(hypothesis="blue blue blue"), dict(hypothesis="")]
    mat, refs, _, rare = audit.scores(a, h)
    assert rare == {"silver", "chain", "blue"}
    assert mat["words_shared"].diagonal().tolist() == [3, 1, 0]
    assert mat["rare_shared"].diagonal().tolist() == [0, 1, 0]
    assert mat["errors"].diagonal().tolist() == [0, 2, 2]
    assert mat["trigram_dice"][0, 0] == 1
    assert audit.ranks(mat["word_f1"], np.array(list(map(len, refs))))["eligible"] == 2
    ties = audit.ranks(np.ones((3, 3)))
    assert ties["strict_best"] == 0 and ties["tie_adjusted_best"] == 1 and ties["pairwise"] == .5


def test_sparse_offsets_never_use_sample_rank_or_wraparound():
    mat = {k: np.arange(9).reshape(3, 3) for k in ("words_shared", "rare_shared", "trigram_dice")}
    shifts = audit.offsets(np.array([7, 50, 5]), mat, np.array([1, 2, 3]), np.array([10, 20, 30]))
    assert shifts["0"]["pairs"] == 3 and shifts["0"]["shared"] == 12
    assert shifts["1"]["pairs"] == 0
    assert shifts["-2"]["pairs"] == 1 and shifts["-2"]["shared"] == 2
    assert shifts["2"]["shared"] == 6
    assert shifts["2"]["r_chars_frames"] is None


def test_wer_bootstrap_stratifies_and_uses_word_totals():
    errors = np.array([0, 0, 5])
    words = np.array([2, 2, 6])
    kinds = np.array(["sx", "sx", "si"])
    assert audit.wer_interval(errors, words, kinds, draws=100) == [.5, .5]


def test_overlap_compares_only_shared_source_numbers():
    rows = [dict(id="a", sha256="1"), dict(id="b", sha256="2")]
    output = [dict(id="a", hypothesis="hello"), dict(id="b", hypothesis="bye")]
    p = [dict(id="a", number=3), dict(id="b", number=5)]
    q = [dict(id="a", number=1), dict(id="b", number=3)]
    match = [dict(id="a", sha256="2"), dict(id="b", sha256="1")]
    comparison = audit.compare_origins(p, rows, output, q, match, output)
    assert comparison == dict(overlap=1, same_pixels=1, same_hypothesis=0)
    with pytest.raises(ValueError):
        audit.compare_origins(p, rows, output, q, match[::-1], output)
