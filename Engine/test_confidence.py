import pytest

import confidence
from confidence import NAMES, auroc, estimate, is_low, report, signals, similarity

SURE = [("see you soon", -.15), ("see you soon now", -.9)]
UNSURE = [("sea ewe soon", -1.6), ("see you moon", -1.61), ("say who knew", -1.62)]


def rows(beam, language=-2.5):
    return [(t, s, language, 0.0) for t, s in beam]


def test_similarity():
    assert similarity(["a", "b"], ["a", "b"]) == 1
    assert similarity(["a", "b"], ["a", "c"]) == .5
    assert similarity(["a"], ["x", "y"]) == 0
    assert similarity([], []) == 1


def test_clear_winner_outranks_muddled_beam():
    sure = signals("see you soon", SURE, SURE, rows(SURE, -2.0))
    unsure = signals("sea ewe soon", UNSURE, [("other words", -1.7)], rows(UNSURE, -5.0))
    assert sure["agreement"] > .9 > unsure["agreement"]
    assert sure["margin"] > unsure["margin"]
    assert 0 <= estimate(unsure) < estimate(sure) <= 1
    assert is_low(estimate(unsure)) and not is_low(estimate(sure))


def test_each_signal_raises_confidence():
    middle = {n: sum(confidence.RANGES[n]) / 2 for n in NAMES}
    for name in NAMES:
        low, high = confidence.RANGES[name]
        assert estimate({**middle, name: high}) > estimate({**middle, name: low})


def test_edge_cases_stay_in_range():
    alone = signals("hello", [("hello", -9.0), ("<unk>", -.1)], [], [("hello", -9.0, None, 0.0)])
    assert alone["agreement"] == 1 and alone["margin"] == confidence.RANGES["margin"][1]
    assert alone["flare"] == confidence.RANGES["flare"][0]
    assert alone["language"] == confidence.NEUTRAL_LANGUAGE
    assert signals("hello", [], [], [("hello", -1.0, -50.0, 0.0)])["language"] == confidence.RANGES["language"][0]


def test_learned_support_counts_toward_confidence():
    plain = signals("see you soon", SURE, SURE, [("see you soon", -.15, -3.0, 0.0), ("see you sam", -1.0, -3.0, 0.0)])
    helped = signals("see you sam", SURE, SURE, [("see you sam", -1.0, -3.0, 1.5), ("see you soon", -.15, -3.0, 0.0)])
    bare = signals("see you sam", SURE, SURE, [("see you sam", -1.0, -3.0, 0.0), ("see you soon", -.15, -3.0, 0.0)])
    assert helped["flare"] == 0.0 and bare["flare"] == pytest.approx(-1.0)
    assert estimate(helped) > estimate(bare) and estimate(plain) > estimate(bare)


def test_threshold_is_exclusive():
    assert is_low(confidence.LOW - .001) and not is_low(confidence.LOW)


def test_report():
    assert auroc([.9, .1], [True, False]) == 1 and auroc([.5, .5], [True, False]) == .5
    assert auroc([.5], [True]) is None
    assert report([]) == dict(readings=0, threshold=confidence.LOW)
    result = report([(.9, "Hello there", "hello there"), (.1, "good night", "good bite")], .5)
    assert result["low_pct"] == 50 and result["auroc_exact"] == 1
    assert result["low"] == dict(readings=1, exact=0, wer_pct=50)
    assert result["other"] == dict(readings=1, exact=1, wer_pct=0)
    assert report([(.9, "a", "a")], .5)["low"]["wer_pct"] is None
