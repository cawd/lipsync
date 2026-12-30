from hashlib import sha256

import pytest

from prime import context_probe as probe


def words(text):
    return tuple(text.split())


def corpus(*sentences):
    return [(n, words(sentence)) for n in range(3) for sentence in sentences]


def test_recording_filter_removes_whole_sessions_and_known_duplicate():
    plan = dict(sessions=[dict(session=n, json_sha256=str(n)) for n in (1, 2, 3, 29)])
    keep = probe.allowed(plan, [dict(session=1)], [dict(id="train_00050", role="fit", session=2)])
    assert keep == {3: "3"}
    with pytest.raises(ValueError, match="support"):
        probe.allowed(plan, [], [dict(id="test_00050", role="check", session=2)])


def test_changed_training_digest_and_spaced_overlap_are_rejected(tmp_path):
    path = tmp_path / "data.json"
    path.write_bytes(b"[]")
    assert probe.pinned(path, sha256(b"[]").hexdigest()) == []
    with pytest.raises(ValueError, match="Unverified"):
        probe.pinned(path, "0"*64)
    seen = {probe.normalized(words("moon light"))}
    probe.audit(seen, ["other words"])
    with pytest.raises(ValueError, match="repeated"):
        probe.audit(seen, ["MOONLIGHT!"])


def test_cloze_uses_order_when_word_frequencies_are_equal():
    text = corpus("move red box", "turn green wheel")
    model = probe.Context(text)
    paths = [words("move green box"), words("move red box")]
    assert model.choose(paths) == 1
    assert model.choose(paths, unigram=True) == 0
    assert model.choose(paths[::-1]) == 0
    assert model.choose(paths[:1]) == 0
    assert model.choose([paths[0], paths[1], paths[1]]) == 1


def test_both_directions_must_help_and_frequency_is_insufficient():
    model = probe.Context(corpus("move red box", "turn green box"))
    paths = [words("move green box"), words("move red box")]
    assert model.choose(paths) == 0
    popular = probe.Context(corpus(*(["move red box"]*5 + ["move green box"])))
    assert popular.choose(paths, unigram=True) == 1
    assert popular.choose(paths) == 0


def test_eligibility_is_session_based_and_protects_quantities_and_negation():
    text = corpus("move red box", "turn green wheel", "not never two 34 his")
    model = probe.Context(text + [(0, words("rare rare rare rare"))])
    first = words("move red box")
    for replacement in ("unknown", "rare", "never", "not", "two", "34", "his"):
        assert model.span(first, ("move", replacement, "box")) == ()
    assert model.span(first, words("turn green box")) == (0, 1)
    assert model.span(first, words("turn red wheel")) == ()
    assert model.span(first, words("turn green wheel")) == ()
    assert model.span(first, words("move box")) == ()
    assert model.span(first, first) == ()


def test_smoothing_normalizes_at_edges_and_falls_back_on_new_contexts():
    model = probe.Context(corpus("move red box", "turn green box"))
    for step in (-1, 1):
        for left, right in (((), ("red",)), (("turn",), ()), (("unseen",), ("unknown",))):
            ps = [model.probability(left + (w,) + right, len(left), step) for w in model.counts]
            assert sum(ps) == pytest.approx(1)
            if left == ("unseen",):
                assert ps == pytest.approx([n/model.total for n in model.counts.values()])


def test_shuffle_preserves_support_and_decisions_precede_labels():
    text = corpus("move red box", "turn green wheel")
    model, shuffled = probe.Context(text), probe.Context(text, shuffle=True)
    assert model.allowed == shuffled.allowed
    assert model.counts == shuffled.counts
    assert model.events != shuffled.events
    assert shuffled.events == probe.Context(text, shuffle=True).events
    paths = [words("move green box"), words("move red box"), words("other answer")]
    decision = probe.decide(paths, model, shuffled)
    assert decision[1]["context"] == 1 and decision[2] == [0, 1]
    rows = [probe.measure(decision, ref, 0) for ref in paths]
    result = probe.aggregate(rows)
    counts = result["comparisons"]["context"]
    assert counts == dict(improved=1, hurt=1, changed=3, tied_changed=1, gain=1, loss=1)
    assert result["scores"]["eligible"]["exact"] == 2
    assert result["scores"]["best3"]["exact"] == 3
    assert "green" not in str(result)


def test_oracle_breakdown_never_grants_selector_extra_choices():
    text = corpus("move red box", "turn green wheel")
    model = probe.Context(text)
    paths = [words("move red box"), words("turn green wheel"), words("move red")]
    decision = probe.decide(paths, model, model)
    short = probe.measure(decision, paths[2], 1)["errors"]
    long = probe.measure(decision, paths[1], 1)["errors"]
    assert short["best3"] == 0 and short["same_length"] == short["context"] == 1
    assert short["same_or_gap"] == 0
    assert probe.single_gap(words("a a b"), words("a b"))
    assert probe.single_gap(words("a b"), words("c a b"))
    assert not probe.single_gap(words("a b"), words("c b c"))
    assert not probe.single_gap(words("a b"), words("c a b d"))
    assert long["same_length"] == 0 and long["local"] == long["eligible"] == long["context"] == 3


def test_strict_soni_rule_rejects_equal_errors_and_exact_losses():
    scores = {k: dict(errors=20, exact=1) for k in ("first", "frequency", "shuffled", "context")}
    assert probe.passes("days", scores)
    assert not probe.passes("reserve", scores)
    scores["context"] = dict(errors=19, exact=1)
    assert probe.passes("later", scores)
    scores["context"]["exact"] = 0
    assert not probe.passes("later", scores)
    assert not probe.passes("days", scores)
    with pytest.raises(ValueError, match="Unexpected public study"):
        probe.run(None, "test")
