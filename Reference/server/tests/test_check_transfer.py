import pytest

from prime.check_transfer import assess


def test_pairing_distinguishes_ranking_from_missing_words():
    report = assess(["a b", "c d", "e f"], ["a z", "c d", "e f"],
                    [["0", "a b", "a b"], ["1", "c d", "c z", "c d"], ["2", ""]])
    assert report == dict(clips=3, words=6, personal=1, trial=3, clean=2, oracle=2,
                          personal_exact=2, trial_exact=1, improved=1, hurt=2, rescued=1)


def test_missing_read_or_label_cannot_improve_the_score():
    with pytest.raises(ValueError):
        assess(["hello"], ["hello"], [])
    with pytest.raises(ValueError):
        assess(["."], ["hello"], [["0", "hello", "hello"]])
