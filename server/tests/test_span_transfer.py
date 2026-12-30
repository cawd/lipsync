"""Exhaustive tiny CTC examples and synthetic public archive controls."""
from collections import defaultdict
from itertools import product
import json
import math

import numpy as np
import pytest

from prime import span_transfer as study


def enumerate_paths(logits, columns):
    """Independent reference: collapse every frame assignment and record its spans."""
    output = defaultdict(list)
    shifted = logits - logits.max(1, keepdims=True)
    for path in product(range(len(columns)), repeat=len(logits)):
        previous = None
        labels, spans = [], []
        for frame, index in enumerate(path):
            token = columns[index]
            if token:
                if token != previous:
                    labels.append(token)
                    spans.append([frame, frame])
                else:
                    spans[-1][1] = frame
            previous = token
        weight = math.exp(sum(shifted[t,k] for t,k in enumerate(path)))
        output[tuple(labels)].append((weight, spans))
    return output


def likelihood(paths):
    return math.log(sum(w for w,_ in paths))


@pytest.fixture(scope="module")
def fixture():
    columns = (2, 0, 307)
    logits = np.random.default_rng(123).normal(size=(7,len(columns)))
    return columns, logits, enumerate_paths(logits,columns)


@pytest.mark.parametrize("labels", [(2,), (2,2), (2,307,2), (2,307,307,2), (2,2,2,2)])
def test_all_half_open_edits_match_exhaustive_ctc_including_adjacent_duplicates(fixture, labels):
    columns, logits, paths = fixture
    scored = study.CTCSpans(logits, labels, columns=columns)
    baseline = likelihood(paths[labels])
    assert scored.total == pytest.approx(baseline, abs=1e-10)
    for a in range(len(labels)+1):
        for b in range(a,len(labels)+1):
            for replacement in ((), (2,), (307,), (2,2), (307,2), (307,307)):
                altered = labels[:a] + replacement + labels[b:]
                if altered not in paths:
                    with pytest.raises(ValueError, match="Infeasible"):
                        scored.margin(a,b,replacement)
                    continue
                expected = baseline - likelihood(paths[altered])
                assert scored.margin(a,b,replacement) == pytest.approx(expected, abs=1e-10)


def test_word_occupancy_sums_distinct_paths_with_internal_blanks(fixture):
    columns, logits, paths = fixture
    for labels in ((2,), (2,2), (2,307,2), (307,2,2,307)):
        scored = study.CTCSpans(logits, labels, columns=columns)
        for a in range(len(labels)):
            for b in range(a+1, len(labels)+1):
                truth = np.zeros(len(logits))
                for weight, ranges in paths[labels]:
                    truth[ranges[a][0]:ranges[b-1][1]+1] += weight
                truth /= sum(w for w,_ in paths[labels])
                np.testing.assert_allclose(scored.occupancy(a,b), truth, atol=1e-11)


def test_compact_frames_match_full_logits_under_large_frame_shifts():
    rng = np.random.default_rng(10)
    logits = rng.normal(size=(55,18))
    labels = (2,4,3,4,4,7)
    cols = [7,0,3,2,5,4]
    full = study.CTCSpans(logits, labels, eos=17)
    kept = study.CTCSpans(logits[:,cols] + np.linspace(-10000,10000,55)[:,None],
                          labels, columns=cols, eos=17)
    for a,b in ((0,1), (0,6), (2,4), (5,6)):
        assert full.margin(a,b,(5,2)) == pytest.approx(kept.margin(a,b,(5,2)), abs=1e-8)
        np.testing.assert_allclose(full.occupancy(a,b), kept.occupancy(a,b), atol=1e-8)


def test_boundary_ids_are_taken_from_the_decoder_and_reject_ambiguous_groups():
    vocabulary = ["<blank>", "<unk>", "▁", "HI", "▁W", "OR", "LD", "▁TWO▁WORDS", "<eos>"]
    assert study.word_groups([2,3,4,5,6], vocabulary) == ((2,3),(4,5,6))
    for damaged in ([], [0], [1], [3], [2], [2,2,3], [7], [8], [4,1], [4,True]):
        with pytest.raises(ValueError):
            study.word_groups(damaged,vocabulary)


def peaked(labels, count=24):
    logits = np.full((count, 8), -10.)
    logits[:,0] = 0.
    for token, index in zip(labels, np.linspace(3,count-4,len(labels),dtype=int)):
        logits[index,token] = 12.
    return logits


def test_counterfactual_word_isolation_beats_a_shared_sentence_average():
    # The complete proposal easily beats the draft because the first edit
    # fixes a strong visual error. The second edit inserts an unsupported word.
    logits = peaked((2,3,4,5))
    logits[3,2] = 40.
    saved = ((2,),(3,),(6,),(4,),(5,))
    draft = ((6,),(3,),(4,),(5,))
    proposal = study.CTCSpans(logits, study._flat(saved), eos=7)
    assert proposal.margin(0,5,study._flat(draft)) > 0
    results = study.inspect_candidate(proposal, draft, saved, visual=[.2]*5)
    assert results["blocks"] == 2 and results["changed_saved_words"] == 2
    assert results["weakest_word"] < -math.log(10)
    assert results["tenfold_veto"] and not results["corroborated"]
    assert "tokens" not in json.dumps(results)


def test_visual_support_needs_the_right_word_at_the_right_position():
    words = ((2,),(3,),(4,),(5,))
    saved = study.CTCSpans(peaked((2,3,4,5), 48), (2,3,4,5), eos=7)
    query = study.CTCSpans(peaked((2,3,4,5), 24), (2,3,4,5), eos=7)
    signature = np.repeat(np.eye(4), 6, axis=0)
    correct = study.local_margins(query, saved, words, signature, signature)
    shuffled = study.local_margins(query, saved, words, signature, np.roll(signature, 6, axis=0))
    assert min(correct) > .9 and max(shuffled) < -.9
    draft = ((2,),(6,),(4,),(5,))
    result = study.inspect_candidate(query, draft, words, visual=correct)
    assert result["corroborated"] and result["changed_saved_words"] == 1
    assert not study.inspect_candidate(query, draft, words, visual=shuffled)["corroborated"]
    assert not study.inspect_candidate(query, draft, words)["corroborated"]
    with pytest.raises(ValueError, match="signature"):
        study.local_margins(query, saved, words, signature, np.zeros_like(signature))


def test_removing_a_qualifier_from_draft_cannot_be_corroborated():
    saved = ((2,), (3,), (4,))
    query = study.CTCSpans(peaked((2,3,4)), (2,3,4), eos=7)
    draft = ((2,), (5,), (3,), (4,))
    result = study.inspect_candidate(query, draft, saved, visual=[.9]*3)
    assert result["draft_only_words"] == 1 and result["weakest_word"] is None
    assert not result["corroborated"]
    shorter = study.inspect_candidate(query, ((2,),(5,),(6,),(4,)), saved, visual=[.9]*3)
    assert shorter["draft_only_words"] == 1 and not shorter["corroborated"]
    with pytest.raises(ValueError, match="No proposed"):
        study.inspect_candidate(query, saved, saved)


def test_missing_columns_unalignable_paths_nonfinite_data_and_invalid_spans_fail_closed(fixture):
    cols, logits, _ = fixture
    for changed in ((2,2,307), (0,2,2), (2,3), (0,True,307)):
        with pytest.raises(ValueError):
            study.CTCSpans(logits,(2,),columns=changed)
    for tokens in ((), (0,), (1,), (5048,), (2,999), (2,)*5):
        with pytest.raises(ValueError):
            study.CTCSpans(logits,tokens,columns=cols)
    with pytest.raises(ValueError):
        study.CTCSpans(logits*np.nan,(2,),columns=cols)
    scored = study.CTCSpans(logits,(2,307),columns=cols)
    with pytest.raises(ValueError):
        scored.margin(0,1,(25,))
    for left,right in ((-1,1), (2,1), (0,3), (0.,2)):
        with pytest.raises(ValueError):
            scored.margin(left,right)
    with pytest.raises(ValueError):
        scored.occupancy(1,1)


def test_coverage_cannot_use_removed_target_as_a_cached_deletion(monkeypatch, tmp_path):
    from prime import calibrated_repeat as study_cache
    batch = dict(samples=["sample_user_v10_a_0","sample_user_v10_b_0"], phrases=["a b","a x b"],
                 pieces=[2,3], lengths=[50,50],
                 queries=[dict(id="sample_user_v10_a_1", paths=["unrelated"], frames=50,
                               similarity=[.7,.6], ctc=[10.,8.,7.], peaks=4.)])
    monkeypatch.setattr(study_cache,"development_logs",lambda _:dict(mixed=dict(group=batch)))
    result = study.coverage(tmp_path)
    assert result["mixed"]["removed"]["deletion_text_found"] == 0
    assert not result["measured_span_logits"]
    assert "unrelated" not in json.dumps(result) and "sample_user" not in json.dumps(result)
