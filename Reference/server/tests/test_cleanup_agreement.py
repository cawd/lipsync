from collections import Counter

import pytest

from prime import cleanup_agreement as study
from prime import memory_safety as memory


BEAMS = ["bring the car", "bring the cat", "bring the card"]


def decision(**changed):
    response = dict(possible=True, picked=2, agreed=2, alternate=2, margin=0.2)
    return {**response, **changed}


def test_agreement_counts_only_the_apple_choice_and_its_veto():
    totals = Counter()
    study.tally(totals, decision(), BEAMS[2], BEAMS)
    study.tally(totals, decision(picked=1, agreed=0, alternate=0, margin=-0.1), BEAMS[0], BEAMS)
    study.tally(totals, decision(alternate=0), BEAMS[1], BEAMS)
    study.tally(totals, dict(possible=False, picked=0, agreed=0, alternate=0), "yes", ["yes"])
    assert totals["clips"] == 4 and totals["words"] == 10 and totals["possible"] == 3
    assert (totals["raw"], totals["raw_exact"]) == (2, 2)
    assert (totals["picked_lost"], totals["picked_gained"]) == (1, 1)
    assert (totals["picked_improved"], totals["picked_hurt"]) == (1, 1)
    assert (totals["agreed_swaps"], totals["alternate_swaps"]) == (2, 1)
    assert (totals["agreed_errors"], totals["alternate_exact"]) == (1, 3)


@pytest.mark.parametrize("response", [
    {}, decision(picked=True), decision(agreed=1), decision(alternate=1),
    decision(picked=3), decision(possible=False), decision(margin=float("nan")),
    decision(margin=None), decision(margin=0.0), decision(agreed=0, alternate=0),
])
def test_invalid_worker_selection_fails_before_changing_counts(response):
    totals = Counter()
    with pytest.raises(ValueError):
        study.tally(totals, response, BEAMS[0], BEAMS)
    assert not totals


def test_different_length_edits_are_out_of_scope():
    with pytest.raises(ValueError):
        study.tally(Counter(), decision(), BEAMS[0], [*BEAMS[:2], "bring the card today"])


def test_diagnostic_uses_all_three_beams_without_storing_text():
    row = dict(nearest=0, automatic=-1, manual=0, legacy=-1, beams=BEAMS,
               match=dict(eligible=3, margin=0.17))
    data = memory.markers(row, BEAMS[2], [BEAMS[2], "other"])
    assert data["nearest"] and data["manual_hit"] and not data["auto_hit"]
    assert data["longest"] == 5 and data["unique_shared"] == 3
    assert data["top_shared"] == 2 and data["n_shared"] == 3
    assert data["min_edits"] == 0 and data["raw_edits"] == 1
    assert all(isinstance(v, (int, float)) for v in data.values())
    assert not memory.markers(row, "different", [BEAMS[2]])["manual_hit"]
    with pytest.raises(ValueError):
        memory.markers(dict(row, nearest=-1), BEAMS[2], [BEAMS[2]])


def test_aggregate_private_report_requires_the_same_three_cohorts():
    pytest.importorskip("torch")
    from prime import private_prior as study

    rows = {name: dict(clips=clips, words=words, raw=dict(errors=7, exact=3),
                       clean=dict(errors=8, exact=2))
            for name, clips, words in [("calibration", 6, 38), ("practice", 6, 41), ("later", 5, 40)]}
    totals = study.summarize(dict(cohorts=rows))
    assert totals["raw"] == dict(errors=21, exact=9)
    assert totals["clean"] == dict(errors=24, exact=6)
    rows["practice"]["words"] -= 1
    with pytest.raises(ValueError):
        study.summarize(dict(cohorts=rows))
