from pathlib import Path
from types import SimpleNamespace

import numpy as np
import pytest

from rerank import Reranker, shortlist, total
from runner import LiveReader
from test_runner import clip, unpack


def test_shortlist_keeps_best_duplicate_and_skips_invalid_paths():
    candidates = [("  same  phrase ", -3), ("two", -2), ("same phrase", -1),
                  ("", 0), ("<unk> word", 0), ("bad", float("nan")), ("third", -4)]
    assert shortlist(candidates, 2) == [("same phrase", -1), ("two", -2)]


def test_select_is_bounded_and_preserves_visual_score():
    ranker = Reranker.__new__(Reranker)
    assert ranker.select([]) == ""
    assert ranker.select([("only", -1)]) == "only"
    choices = [("first", -.4), ("second", -.5)]
    ranker._scores = lambda texts: [-2., -1.]
    assert ranker.select(choices) == "second"
    assert ranker.select([("first", -.1), ("second", -3.)]) == "first"
    ranker._scores = lambda texts: [float("nan"), -1.]
    assert ranker.select(choices) == "first"


def test_live_reader_rejects_still_and_only_reranks_final():
    reader = LiveReader.__new__(LiveReader)
    lips, face = unpack(clip().tobytes())
    assert reader.transcribe(np.zeros_like(lips), face) == ""
    reader.visual = SimpleNamespace(encode=lambda lips, face: len(lips))
    reader.decoder = SimpleNamespace(decode=lambda x, beam: "a draft")
    assert reader.transcribe(lips, face, refine=False) == "a draft"
    reader.decoder.candidates = lambda x, beam: []
    assert reader.transcribe(lips, face) == ""
    reader.decoder.candidates = lambda x, beam: [(str(x), -1.)]
    reader.reranker = SimpleNamespace(select=lambda pairs: " ".join(t for t, _ in pairs))
    assert reader.transcribe(lips, face) == "25 31"


def test_local_qwen_scores_ignore_right_padding():
    folder = Path(__file__).parent / "models" / "qwen35-9b"
    if len(list(folder.glob("*.safetensors"))) != 2:
        pytest.skip("Requires local Qwen3.5 weights")
    ranker = Reranker(folder)
    texts = ["how are you", "the for and if the or then"]
    scores = ranker._scores(texts)
    assert np.isfinite(scores).all() and scores[0] > scores[1]
    assert scores[0] == pytest.approx(ranker._scores(texts[:1])[0], abs=.1)


def test_rank_matches_select_without_bias():
    ranker = Reranker.__new__(Reranker)
    assert ranker.rank([]) == ("", [])
    assert ranker.rank([("only", -1)]) == ("only", [("only", -1, None, 0.0)])
    choices = [("first", -.4), ("second", -.5)]
    ranker._scores = lambda texts: [-2., -1.]
    winner, rows = ranker.rank(choices)
    assert winner == ranker.select(choices) == "second"
    assert rows == [("first", -.4, -2., 0.0), ("second", -.5, -1., 0.0)]
    ranker._scores = lambda texts: [float("nan"), -1.]
    assert ranker.rank(choices) == ("first", [("first", -.4, None, 0.0), ("second", -.5, None, 0.0)])


def test_rank_applies_bias_and_keeps_extra_candidates():
    ranker = Reranker.__new__(Reranker)
    ranker._scores = lambda texts: [-2.] * len(texts)
    choices = [(f"c{i}", -1 - i / 10) for i in range(14)]
    winner, rows = ranker.rank(choices, {"c13": 5.0}, {"c12"})
    assert winner == "c13" and rows[0] == ("c13", choices[13][1], -2., 5.0)
    assert len(rows) == 11 and rows[-1][0] == "c12"
    assert total(("x", -1., -2., .25)) == pytest.approx(-1.25)
    assert total(("x", -1., None, .25)) == pytest.approx(-.75)


def test_rank_reuses_known_scores():
    ranker = Reranker.__new__(Reranker)
    asked = []
    ranker._scores = lambda texts: asked.append(texts) or [-2.] * len(texts)
    known = {}
    ranker.rank([("a", -1.), ("b", -2.)], known=known)
    ranker.rank([("a", -1.), ("b", -2.), ("c", -3.)], known=known)
    assert asked == [["a", "b"], ["c"]]
