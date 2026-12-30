from itertools import product

import pytest

from prime import consensus_study as c


def test_alignment_handles_repeats_empty_and_edge_insertions():
    assert c.align(("a", "a"), ("a",)) == [(), (), (), ("a",), ()]
    assert c.align((), ("a", "b")) == [("a", "b")]
    assert c.align(("a",), ("b", "a", "c")) == [("b",), ("a",), ("c",)]
    paths = [s for n in range(4) for s in product("ab", repeat=n)]
    for anchor, path in product(paths, repeat=2):
        slots = c.align(anchor, path)
        assert len(slots) == 2*len(anchor)+1
        assert sum(slots, ()) == path
        gaps = sum(map(len, slots[::2]))
        changes = sum(slot != (word,) for slot, word in zip(slots[1::2], anchor))
        assert gaps + changes == c.table(anchor, path)[-1][-1]


def test_vote_requires_whole_insertions_and_accepts_deletions():
    def voted(a, b, d):
        return c.propose(([a], [b], [d]))[1]["vote1"]
    assert voted("go now", "go to a now", "go to b now") == ("go", "now")
    assert voted("go now", "go to a now", "go to a now") == ("go", "to", "a", "now")
    assert voted("go right now", "go now", "go now") == ("go", "now")
    assert voted("go", "", "") == ()
    assert voted("red", "green", "blue") == ("red",)


def test_normalized_duplicate_paths_cannot_give_one_reader_extra_weight():
    lists, choices = c.propose((["A!", "a", "b"], ["b"], ["a", "b", "c"]))
    assert lists[0] == (("a",), ("b",))
    assert c.weights(lists, 3) == {("a",): 26, ("b",): 34, ("c",): 3}
    assert choices["vote1"] == ("a",)
    assert choices["vote3"] == ("b",)
    assert choices["medoid3"] == ("b",)


def test_majority_differs_from_medoid_and_medoid_can_use_second_choice():
    paths = (["red", "gold"], ["blue", "gold"], ["green", "gold"])
    _, choices = c.propose(paths)
    assert choices["vote3"] == choices["medoid1"] == choices["stock_medoid"] == ("red",)
    assert choices["medoid3"] == ("gold",)
    _, choices = c.propose((["a b", "a", ""], ["a"], ["b"]))
    assert choices["stock_medoid"] == ("a", "b")


def test_measure_separates_synthesized_wins_from_selection_oracles_and_losses():
    new = c.propose((["red blue green"], ["red black gold"], ["pink blue gold"]))
    assert new[1]["vote1"] == ("red", "blue", "gold")
    assert new[1]["medoid1"] == new[1]["stock"]
    broken = c.propose((["good"], ["bad"], ["bad"]))
    extra = c.propose((["blue"], ["green", "red"], ["pink"]))
    rows = [c.measure(new, "red blue gold", 1), c.measure(broken, "good", 2),
            c.measure(extra, "red", 2)]
    result = c.summarize(rows)
    assert (result["clips"], result["words"], result["clusters"]) == (3, 5, 2)
    assert result["scores"]["pool1"]["exact"] == 1
    assert result["scores"]["pool3"]["exact"] == 2
    assert result["pooling"]["base3"]["unique_exact"] == 1
    assert result["pooling"]["stock"]["unique_exact"] == 1
    assert result["pool3_vs_pool1"]["gain"] == 1
    diff = result["vs_stock"]["vote1"]
    assert (diff["gain"], diff["loss"], diff["changed"]) == (1, 1, 2)
    assert diff["novel"] == diff["novel_vs_pool"]["gain"] == 1
    assert not result["meets_rule"]
    assert "gold" not in str(result)


def test_equal_size_menus_can_both_add_and_remove_an_exact_answer():
    proposals = c.propose((["a", "b", "c"], ["d"], ["e"]))
    result = c.summarize([c.measure(proposals, text, 1) for text in ("c", "d")])
    assert result["mean_choices"]["stock3"] == result["mean_choices"]["pool1"] == 3
    assert result["mean_choices"]["pool3"] == 5
    assert result["pool1_vs_top3"]["stock"] == dict(improved=1, hurt=1, gain=1, loss=1)
    assert result["pool3_vs_pool1"]["loss"] == 0


def test_bootstrap_paired_by_cluster_and_reproduction_guard():
    example = c.propose((["a", "b"], ["b"], ["b"]))
    rows = [c.measure(example, "b", i) for i in (1, 1, 2)]
    result = c.summarize(rows, full=True)
    assert result["vote1_vs"]["stock"]["ci95_pp"] == [-100, -100]
    original = dict(clips=3, words=3, errors=3, exact=0, best3=0, exact_best3=3)
    c.verify(result, "stock", original)
    with pytest.raises(ValueError, match="reproduce"):
        c.verify(result, "stock", {**original, "exact_best3": 2})


def test_reject_misalignment_labels_and_unknown_inputs(tmp_path):
    arms = [[["ok"]]] * 3
    row = dict(id="k", user="x")
    with pytest.raises(ValueError, match="labeled"):
        c.freeze([dict(row, reference="no")], arms, "user")
    with pytest.raises(ValueError, match="Unmatched"):
        c.freeze([row], arms[:2], "user")
    with pytest.raises(ValueError, match="n-best"):
        c.propose((["ok"], [], ["ok"]))
    with pytest.raises(ValueError, match="Unknown study"):
        c.replay(tmp_path, "test")
    with pytest.raises(ValueError, match="Unknown public"):
        c.checked(tmp_path, "unregistered.json")
    (tmp_path / "reserve").mkdir()
    (tmp_path / "reserve/index.json").write_text("[]")
    with pytest.raises(ValueError, match="Changed"):
        c.checked(tmp_path, "reserve/index.json")


def test_dev_replay_freezes_before_keys_and_never_requests_other_panels(monkeypatch, tmp_path):
    index = [dict(id=str(i), user=i, role="check") for i in range(2)]
    text = "a b c d e"
    outputs = [dict(id=r["id"], attention=[text]) for r in index]
    packet = dict(protocol=dict(split="dev", shots=4, passes=4, seed=42, beam=6),
                  predictions=dict(stock=outputs, clean=outputs))
    totals = dict(clips=2, words=10, errors=0, exact=2, best3=0, exact_best3=2)
    arm = dict(scores=dict(attention=totals))
    decisions = []
    propose = c.propose

    def record(raw):
        decisions.append(True)
        return propose(raw)

    def checked(root, name):
        assert root == tmp_path
        if name == "clean-prior/panel-dev/index.json":
            return index
        if name == "clean-prior/sealed/dev.json":
            assert len(decisions) == len(index)
            return [dict(id=r["id"], reference=text) for r in index]
        for stem in ("base-dev", "weighted-dev"):
            path = c.CONFIRM + stem
            if name == path + ".json":
                return packet
            if name == path + "-scores.json":
                scores = dict(stock=arm, clean=arm)
                return dict(predictions_sha256=c.PINS[path + ".json"], all=scores, short=scores)
        pytest.fail("Unexpected packet")

    monkeypatch.setattr(c, "propose", record)
    monkeypatch.setattr(c, "checked", checked)
    result = c.replay(tmp_path, "dev")
    assert result["dev"]["short"]["scores"]["vote1"]["exact"] == 2
    assert text not in str(result)


def test_reject_unmatched_fit_before_opening_indexes_or_keys(monkeypatch, tmp_path):
    def checked(root, name):
        assert name.startswith(c.CONFIRM)
        shots = 4 if name.endswith("base-depth.json") else 24
        return dict(design=dict(groups=list(c.TRANSFER),
                                recipe=dict(support=shots, beam=6, seed=42, passes=4)))

    monkeypatch.setattr(c, "checked", checked)
    with pytest.raises(ValueError, match="Unmatched transfer"):
        c.replay(tmp_path, "transfer")
