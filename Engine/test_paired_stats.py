import pytest

from paired_stats import paired_stats


def test_corpus_wer_and_pairing():
    first, second = {"a": 0, "b": 2}, {"b": 2, "a": 1}
    lengths = {"a": 1, "b": 9, "unpaired": 2}
    result = paired_stats(first, second, lengths)
    assert result == dict(phrases=2, words=10, delta_edits=-1, delta_pp=-10,
                          ci95_pp=[-100, 0], wins=1, ties=1, losses=0)
    assert paired_stats(first, first, lengths)["ci95_pp"] == [0, 0]


def test_invalid_pairs():
    with pytest.raises(ValueError):
        paired_stats({"a": 1}, {"b": 1}, {"a": 2, "b": 1})
    with pytest.raises(ValueError):
        paired_stats({"a": 0}, {"a": 0}, {"a": 0})
