import pytest
from prime.repeat_replay import role, summarize


def test_days_and_phrase_ids_are_separate():
    assert role("TaL1_day1_no_vid_sync_004_xsil") == "library"
    assert role("TaL1_day6_004_xsil") == "dev"
    assert role("TaL1_day6_005_xsil") == "test"
    assert role("TaL1_day2_004_sil") == "dev"
    assert role("TaL1_day4_004_sil") == "test"
    with pytest.raises(ValueError):
        role("TaL80_04me_004_sil")


def test_correct_alternative_has_no_automatic_credit_and_wrong_ones_are_counted():
    library = [dict(ref=f"Phrase {i}") for i in range(26)]
    query = dict(choice=-1,offer=0,next_offer=-1,alternate=-1,lure=0,
                 scores=[.8]+[.1]*25,beams=["Phrase now","Phrase then","Phrase tomorrow"])
    result = summarize(library + [dict(query,target=0,ref="Phrase 0"),
                                  dict(query,target=-1,ref="Phrase now")])
    assert result['repeat']['suggest_exact'] == result['repeat']['raw_exact'] == 0
    assert result['repeat']['suggest_found'] == result['repeat']['trial_exact'] == 1
    assert result['unrelated']['wrong_offer'] == result['unrelated']['lure'] == 1
    assert result['unrelated']['trial_exact'] == 0
    assert result['unrelated']['suggest_exact'] == 1


def test_consensus_preserves_default_on_ties_and_missing_paths():
    from prime.consensus_replay import choose
    assert choose(["yes", "no"], 0) == 0
    assert choose(["call one","call two","call three"], 0) == 0
    paths = ["could you go","can we meet here","can we meet there"]
    assert choose(paths,0) == 1
    assert choose(paths,3) == 0
