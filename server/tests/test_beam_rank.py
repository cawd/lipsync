import pytest

pytest.importorskip("torch")
from prime.beam_rank import choose
from prime.cleanup_trial import assess


def test_ranking_respects_visual_order_and_stable_ties():
    options = ["pack", "back"]
    assert choose(options, [-1, -2], [-5, -1], 0) == 0
    assert choose(options, [-1, -2], [-5, -1], .25) == 0
    assert choose(options, [-1, -2], [-5, -1], .3) == 1
    with pytest.raises(ValueError):
        choose(options, [0], [0, 0], .3)
    with pytest.raises(ValueError):
        choose(options, [0, 0], [0, float("nan")], .3)


def test_blind_metrics_count_regressions_and_bound_reranker():
    refs = ["a b", "c", "d"]
    beams = [["a", "a b"], ["c", "e"], ["one", "two", "three", "d"]]
    assert assess(refs, beams, ["a b", "e", "d"]) == dict(
        words=4, raw=2, errors=1, exact=2, improved=2, hurt=1, oracle3=1, oracle=0)
    with pytest.raises(ValueError):
        assess(["a"], [[]], ["a"])
    with pytest.raises(ValueError):
        assess(refs, beams, ["a b"])
