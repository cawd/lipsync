import ast
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import zlib

import numpy as np
import pytest

import corrections
from corrections import MAX_BIAS, CorrectionMemory, edits, words


def look(word, frames=12):
    """A repeatable, time-varying visual pattern for one spoken word."""
    rng = np.random.default_rng(zlib.crc32(word.encode()))
    knots = rng.standard_normal((4, 768))
    at = np.linspace(0, 3, frames)
    low = np.minimum(at.astype(int), 2)
    mix = (at - low)[:, None]
    return (1 - mix) * knots[low] + mix * knots[low + 1]


def say(text, seed=0, noise=0.5, pace=2.0, looks=None):
    """Features of a spoken sentence. `looks` overrides what a word looks like."""
    rng = np.random.default_rng(seed)
    parts = [look((looks or {}).get(w, w), round(pace * (len(w) + 2))) for w in text.split()]
    x = np.concatenate(parts)
    return (x + noise * rng.standard_normal(x.shape)).astype(np.float32)


def other(text, seed=99):
    """Unrelated visual input of the same length."""
    return say(" ".join(f"zz{seed}x{i}" for i, _ in enumerate(text.split())), seed)


@pytest.fixture
def path(tmp_path):
    return tmp_path / "store" / "Corrections.json"


@pytest.fixture
def memory(path):
    return CorrectionMemory(path)


def pairs(memory):
    return [(e["heard"], e["corrected"]) for e in memory.entries()]


TAUGHT = "please call parker tomorrow morning"
MISREAD = "please call parka tomorrow morning"
LATER = "i think parker is waiting outside now"
LATER_MISREAD = "i think parka is waiting outside now"


def teach(memory):
    assert memory.record(MISREAD, TAUGHT, say(TAUGHT)) == 1
    return memory


# ------------------------------------------------------------ text

def test_words_normalize_case_punctuation_and_accents():
    assert words("  Don’t  forget, the CAFÉ—now! ") == ("don't", "forget", "the", "cafe", "now")
    assert words("...") == () and words(None) == ()


def test_edits_find_each_kind_of_span():
    def spans(a, b):
        a, b = words(a), words(b)
        return [(" ".join(a[i:j]), " ".join(b[k:l])) for i, j, k, l in edits(a, b)[0]]
    assert spans("i saw a cat today", "i saw a bat today") == [("cat", "bat")]
    assert spans("i saw cat today", "i saw the cat today") == [("", "the")]
    assert spans("i saw the the cat", "i saw the cat") == [("the", "")]
    assert spans("call me in to the room", "call me into the room") == [("in to", "into")]
    assert spans("bring the read folder by fryday", "bring the red folder by friday") == [
        ("read", "red"), ("fryday", "friday")]


def test_long_runs_become_short_spans(memory):
    heard = "alpha bravo charlie delta echo foxtrot golf hotel"
    fixed = "one two three four five six seven eight"
    assert memory.record(heard, fixed, say(fixed)) > 1
    for wrong, right in pairs(memory):
        assert len(wrong.split()) <= corrections.MAX_WORDS
        assert len(right.split()) <= corrections.MAX_WORDS
    assert " ".join(right for _, right in reversed(pairs(memory))) == fixed


def test_each_wrong_piece_is_its_own_entry(memory):
    fixed = "bring the red folder before friday"
    assert memory.record("bring the read folder before fryday", fixed, say(fixed)) == 2
    assert sorted(pairs(memory)) == [("fryday", "friday"), ("read", "red")]


def test_nothing_to_learn(memory, path):
    x = say(TAUGHT)
    assert memory.record(TAUGHT, "Please call Parker tomorrow morning.", x) == 0
    assert memory.record("", TAUGHT, x) == 0
    assert memory.record(TAUGHT, "", x) == 0
    assert memory.record(TAUGHT, "?!", x) == 0
    assert memory.record("hello " + "a" * 40, "hello " + "b" * 40, x) == 0
    memory.confirm(TAUGHT, x)
    assert memory.entries() == [] and not path.exists()


# ------------------------------------------------------------ matching

def test_empty_memory_is_inert(memory, path):
    assert memory.entries() == []
    assert memory.propose(MISREAD, say(TAUGHT)) == []
    assert memory.bias(TAUGHT, say(TAUGHT)) == 0.0
    assert not memory.remove("abc")
    memory.clear()
    assert not path.parent.exists()


def test_same_reading_is_corrected(memory):
    teach(memory)
    x = say(TAUGHT, seed=1)
    assert memory.propose(MISREAD, x) == [TAUGHT]
    assert 0 < memory.bias(TAUGHT, x) <= MAX_BIAS
    assert memory.bias(MISREAD, x) == 0.0


def test_generalizes_to_a_new_sentence(memory):
    teach(memory)
    x = say(LATER, seed=2)
    assert memory.propose(LATER_MISREAD, x) == [LATER]
    assert memory.bias(LATER, x) > 0
    assert memory.bias(LATER_MISREAD, x) == 0.0


def test_tolerates_speed_and_timing_changes(memory):
    teach(memory)
    assert memory.propose(LATER_MISREAD, say(LATER, seed=3, pace=2.4)) == [LATER]
    shifted = np.concatenate([say("umm") * 0.2, say(LATER, seed=4), say("errand") * 0.2])
    assert memory.propose(LATER_MISREAD, shifted) == [LATER]


def test_dissimilar_input_is_untouched(memory):
    teach(memory)
    for heard, fixed in ((MISREAD, TAUGHT), (LATER_MISREAD, LATER)):
        x = other(fixed)
        assert memory.propose(heard, x) == []
        assert memory.bias(fixed, x) == 0.0


def test_match_must_be_near_the_word(memory):
    teach(memory)
    filler = "one two three four five six seven eight nine ten eleven twelve"
    heard, fixed = "parka " + filler, "parker " + filler
    x = np.concatenate([say("nothing " + filler.rsplit(" ", 1)[0]), say("parker")])
    assert memory.propose(heard, x) == []
    assert memory.bias(fixed, x) == 0.0


def test_unrelated_text_is_untouched(memory):
    teach(memory)
    text = "we should leave before the traffic starts"
    assert memory.propose(text, say(text)) == []
    assert memory.bias(text, say(text)) == 0.0
    assert memory.propose("", say(text)) == [] and memory.bias("", say(text)) == 0.0


def test_phrase_substitution(memory):
    fixed, heard = "send it to kubernetes tonight please", "send it to cuber netties tonight please"
    assert memory.record(heard, fixed, say(fixed)) == 1
    assert pairs(memory) == [("cuber netties", "kubernetes")]
    later = "our kubernetes cluster failed again today"
    assert memory.propose("our cuber netties cluster failed again today", say(later, seed=5)) == [later]


def test_insertion(memory):
    fixed, heard = "remind me about groceries after lunch", "remind me about after lunch"
    assert memory.record(heard, fixed, say(fixed)) == 1
    assert pairs(memory) == [("", "groceries")]
    x = say(fixed, seed=1)
    assert memory.propose(heard, x) == [fixed]
    assert memory.bias(fixed, x) > 0 and memory.bias(heard, x) == 0.0
    assert memory.propose(fixed, x) == []
    assert memory.propose(heard, other(fixed)) == []


def test_deletion(memory):
    fixed, heard = "remind me about lunch tomorrow", "remind me banana about lunch tomorrow"
    assert memory.record(heard, fixed, say(fixed)) == 1
    assert pairs(memory) == [("banana", "")]
    x = say(fixed, seed=1)
    assert memory.propose(heard, x) == [fixed]
    assert memory.bias(fixed, x) > memory.bias(heard, x) == 0.0
    assert memory.propose(heard, other(fixed)) == []
    assert memory.bias(fixed, other(fixed)) == 0.0


def test_new_misreading_of_the_same_look(memory):
    teach(memory)
    again = MISREAD.replace("parka", "barker")
    assert memory.propose(again, say(TAUGHT, seed=1)) == [TAUGHT]
    assert memory.propose(again, say(again, seed=1)) == []


def test_every_proposal_outranks_its_source(memory):
    lessons = [(MISREAD, TAUGHT), ("remind me about after lunch", "remind me about groceries after lunch"),
               ("send me banana the report today", "send me the report today"),
               ("we can meat at the station", "we can meet at the station")]
    for heard, fixed in lessons:
        memory.record(heard, fixed, say(fixed))
    for heard, fixed in lessons:
        x = say(fixed, seed=4)
        options = memory.propose(heard, x)
        assert options and options[0] == fixed
        assert all(memory.bias(o, x) > memory.bias(heard, x) for o in options)


def test_several_corrections_combine(memory):
    fixed = "bring the red folder before friday please"
    heard = "bring the read folder before fryday please"
    memory.record(heard, fixed, say(fixed))
    x = say(fixed, seed=1)
    options = memory.propose(heard, x)
    assert options[0] == fixed and 1 < len(options) <= corrections.MAX_PROPOSALS
    assert len(set(options)) == len(options) and heard not in options
    assert all(0 < memory.bias(o, x) < memory.bias(fixed, x) for o in options[1:])


def test_bias_is_bounded(memory):
    fixed = "amber one basil two cedar three dahlia four ember five fennel"
    heard = "ambre one basel two ceder three dalia four embre five fenel"
    for seed in range(8):
        memory.record(heard, fixed, say(fixed, seed=seed))
    assert memory.bias(fixed, say(fixed, seed=50)) == pytest.approx(MAX_BIAS)


def test_common_words_need_stronger_evidence(memory):
    fixed, heard = "put the folder on the table", "put the folder in the table"
    memory.record(heard, fixed, say(fixed))
    assert memory.propose(heard, say(fixed, seed=1)) == [fixed]


def test_without_features_only_matching_context_applies(memory):
    assert memory.record(MISREAD, TAUGHT, None) == 1
    assert memory.propose(MISREAD, None) == [TAUGHT]
    weak = memory.bias(TAUGHT, None)
    assert weak > 0
    assert memory.propose(LATER_MISREAD, None) == []
    assert memory.bias(LATER, None) == 0.0
    memory.clear()
    teach(memory)
    assert memory.bias(TAUGHT, say(TAUGHT, seed=1)) > weak


@pytest.mark.parametrize("bad", [
    np.zeros((40, 768)), np.full((40, 768), np.nan), np.ones((40, 10)), np.ones(768),
    np.ones((2, 768)), "junk", [[1, 2], [3]], 25])
def test_unusable_features_count_as_missing(memory, bad):
    assert memory.record(MISREAD, TAUGHT, bad) == 1
    assert memory.propose(MISREAD, bad) == [TAUGHT]
    assert memory.bias(TAUGHT, bad) > 0


def test_short_and_constant_clips(memory):
    x = np.tile(look("solo")[0], (10, 1)).astype(np.float16)
    assert memory.record("hello", "yellow", x) == 1
    assert memory.propose("hello", x) == ["yellow"]
    assert memory.propose("hello", np.tile(look("other")[0], (10, 1))) == []


def test_cache_follows_changed_features(memory):
    teach(memory)
    x = say(TAUGHT, seed=1)
    assert memory.bias(TAUGHT, x) > 0
    x[:] = np.random.default_rng(123).standard_normal(x.shape)
    assert memory.bias(TAUGHT, x) == 0.0


# ------------------------------------------------------------ feedback

def test_repetition_reinforces(memory):
    teach(memory)
    x = say(LATER, seed=7)
    first = memory.bias(LATER, x)
    ident = memory.entries()[0]["id"]
    assert memory.record(MISREAD, TAUGHT, say(TAUGHT, seed=1)) == 1
    assert memory.entries() == [dict(id=ident, heard="parka", corrected="parker", count=2)]
    assert memory.bias(LATER, x) > first


def test_confirm_reinforces_applied_entry(memory):
    teach(memory)
    x = say(LATER, seed=7)
    first = memory.bias(LATER, x)
    memory.confirm(TAUGHT, say(TAUGHT, seed=1))
    assert memory.entries()[0]["count"] == 2
    assert memory.bias(LATER, x) > first


def test_confirm_weakens_entry_that_would_have_changed_it(memory):
    teach(memory)
    memory.record(MISREAD, TAUGHT, say(TAUGHT, seed=1))
    x = say(TAUGHT, seed=2)
    first = memory.bias(TAUGHT, x)
    memory.confirm(MISREAD, x)
    assert memory.propose(MISREAD, x) == []
    assert memory.bias(TAUGHT, x) < first
    # Teaching it again restores it.
    memory.record(MISREAD, TAUGHT, x)
    assert memory.propose(MISREAD, x) == [TAUGHT]


def test_rejection_is_local_until_it_repeats(memory):
    second = {"parker": "second"}
    teach(memory)
    memory._remember(memory._entries[0].examples,
                     memory._example(corrections._clip(say(LATER, looks=second)), words(LATER), 2, 3), 4)
    x = say(LATER, seed=2, looks=second)
    memory.confirm(MISREAD, say(TAUGHT, seed=1))
    assert memory.propose(MISREAD, say(TAUGHT, seed=1)) == []
    assert memory.propose(LATER_MISREAD, x) == [LATER]
    memory.confirm(LATER_MISREAD, x)
    assert memory.entries() == []


def test_confirm_ignores_unrelated_input(memory, path):
    teach(memory)
    saved = path.read_bytes()
    memory.confirm(MISREAD, other(TAUGHT))
    memory.confirm(TAUGHT, other(TAUGHT))
    memory.confirm("", None)
    assert path.read_bytes() == saved


def test_untouched_words_in_a_correction_count_as_approved(memory):
    teach(memory)
    x = say(TAUGHT, seed=1)
    assert memory.record(MISREAD.replace("morning", "mourning"), MISREAD, x) == 1
    assert memory.propose(MISREAD, x) == []
    assert {e["heard"]: e["count"] for e in memory.entries()} == {"parka": 1, "mourning": 1}


# ------------------------------------------------------------ contradictions

def test_newer_contradiction_wins(memory):
    teach(memory)
    rival = TAUGHT.replace("parker", "carter")
    assert memory.record(MISREAD, rival, say(TAUGHT, seed=1)) >= 1
    x = say(TAUGHT, seed=2)
    assert memory.propose(MISREAD, x)[0] == rival
    assert memory.bias(rival, x) > memory.bias(TAUGHT, x)


def test_contradiction_weakens_established_entry(memory):
    for seed in range(4):
        memory.record(MISREAD, TAUGHT, say(TAUGHT, seed=seed))
    x = say(TAUGHT, seed=9)
    first = memory.bias(TAUGHT, x)
    rival = TAUGHT.replace("parker", "carter")
    assert memory.record(MISREAD, rival, say(TAUGHT, seed=5)) == 2
    assert sorted(pairs(memory)) == [("parka", "carter"), ("parka", "parker")]
    assert memory.bias(TAUGHT, x) < first


def test_same_misreading_with_different_looks_coexists(memory):
    teach(memory)
    rival = "my friend carter lives here now"
    memory.record(rival.replace("carter", "parka"), rival, say(rival))
    assert len(memory.entries()) == 2
    assert memory.propose(MISREAD, say(TAUGHT, seed=1)) == [TAUGHT]
    assert memory.propose(rival.replace("carter", "parka"), say(rival, seed=1)) == [rival]


def test_reversal_retracts(memory):
    teach(memory)
    assert memory.record(TAUGHT, MISREAD, say(TAUGHT, seed=1)) == 1
    assert memory.entries() == []
    x = say(TAUGHT, seed=2)
    assert memory.propose(MISREAD, x) == [] and memory.propose(TAUGHT, x) == []


def test_reversal_on_unrelated_input_is_independent(memory):
    teach(memory)
    memory.record(TAUGHT, MISREAD, say(MISREAD))
    assert sorted(pairs(memory)) == [("parka", "parker"), ("parker", "parka")]
    assert memory.propose(MISREAD, say(TAUGHT, seed=1)) == [TAUGHT]
    assert memory.propose(TAUGHT, say(MISREAD, seed=1)) == [MISREAD]


def test_overwriting_an_applied_correction_weakens_it(memory):
    teach(memory)
    fixed = TAUGHT.replace("parker", "carter")
    memory.record(TAUGHT, fixed, say(TAUGHT, seed=1))
    assert pairs(memory) == [("parker", "carter")]


def test_text_only_contradiction(memory):
    memory.record(MISREAD, TAUGHT, None)
    rival = TAUGHT.replace("parker", "carter")
    memory.record(MISREAD, rival, None)
    assert memory.propose(MISREAD, None) == [rival]


# ------------------------------------------------------------ storage

def test_persistence(memory, path):
    teach(memory)
    memory.record(MISREAD, TAUGHT, say(TAUGHT, seed=1))
    memory.record("remind me about after lunch", "remind me about groceries after lunch", None)
    x = say(LATER, seed=3)
    again = CorrectionMemory(str(path))
    assert again.entries() == memory.entries()
    assert again.propose(LATER_MISREAD, x) == [LATER]
    assert again.bias(LATER, x) == pytest.approx(memory.bias(LATER, x), abs=0.01)
    again.record("see you on fryday", "see you on friday", None)
    assert again.entries()[0]["corrected"] == "friday"


def test_storage_is_private_and_compact(memory, path):
    teach(memory)
    assert stat.S_IMODE(path.stat().st_mode) == 0o600
    assert [p.name for p in path.parent.iterdir()] == [path.name]
    raw = path.read_text()
    assert len(raw) < 2000
    # The surrounding sentence is kept once per entry, for display.
    assert raw.count("please") == 1 and raw.count("morning") == 1
    assert set(memory.entries()[0]) == {"id", "heard", "corrected", "count"}
    assert len(memory.entries()[0]["id"]) <= 16


def context(memory):
    row = memory.listing()[0]
    return row["before"], row["after"], row["cut_before"], row["cut_after"]


def test_listing_keeps_the_corrected_sentence(memory, path):
    teach(memory)
    assert context(memory) == ("please call", "tomorrow morning", False, False)
    assert {k: memory.listing()[0][k] for k in memory.entries()[0]} == memory.entries()[0]
    memory.confirm(LATER, say(LATER, seed=7))
    assert context(memory)[0] == "please call"
    memory.record(LATER_MISREAD, LATER, say(LATER, seed=7))
    assert context(memory) == ("i think", "is waiting outside now", False, False)
    assert CorrectionMemory(path).listing() == memory.listing()


def test_listing_bounds_long_sentences(memory, path):
    filler = " ".join(f"word{i}" for i in range(30))
    memory.record(f"{filler} parka {filler}", f"{filler} parker {filler}", None)
    before, after, cut_before, cut_after = context(memory)
    assert before.split()[-1] == "word29" and after.split()[0] == "word0"
    assert len(before.split()) == len(after.split()) == corrections.MAX_CONTEXT
    assert cut_before and cut_after
    assert CorrectionMemory(path).listing() == memory.listing()


@pytest.mark.parametrize("value", [None, "text", ["UPPER", "", False, False], ["a", "b", 1, False],
                                   [" ".join("a" * 13), "", False, False]])
def test_listing_falls_back_to_neighbors(memory, path, value):
    teach(memory)
    data = json.loads(path.read_text())
    del data["entries"][0]["context"]
    if value is not None:
        data["entries"][0]["context"] = value
    path.write_text(json.dumps(data))
    again = CorrectionMemory(path)
    assert again.entries() == memory.entries()
    assert context(again) == ("call", "tomorrow", True, True)
    again.record(MISREAD, TAUGHT, say(TAUGHT, seed=1))
    assert context(again) == ("please call", "tomorrow morning", False, False)


def test_newest_first_remove_and_clear(memory, path):
    memory.record("see you fryday", "see you friday", None)
    memory.record("call parka", "call parker", None)
    assert pairs(memory) == [("parka", "parker"), ("fryday", "friday")]
    memory.record("see you fryday", "see you friday", None)
    assert pairs(memory)[0] == ("fryday", "friday")
    ident = memory.entries()[0]["id"]
    assert memory.remove(ident) and not memory.remove(ident)
    assert pairs(CorrectionMemory(path)) == [("parka", "parker")]
    memory.clear()
    assert memory.entries() == [] and not path.exists()
    assert CorrectionMemory(path).entries() == []


def test_size_is_bounded(memory, path, monkeypatch):
    monkeypatch.setattr(corrections, "MAX_ENTRIES", 5)
    for i in range(9):
        memory.record(f"say wrong{i} now", f"say right{i} now", None)
    assert len(memory.entries()) == 5 and pairs(memory)[0] == ("wrong8", "right8")
    for i in range(9):
        memory.record(f"left{i} wrong8 right{i}", f"left{i} right8 right{i}", None)
    assert len(json.loads(path.read_text())["entries"][-1]["examples"]) == corrections.MAX_EXAMPLES
    assert len(CorrectionMemory(path).entries()) == 5


def test_awkward_input_round_trips(memory, path):
    long = "x" * 50
    memory.record(f"{long} parka {long}", f"{long} parker {long}", say("a b c"))
    memory.record("parka and parka", "parker and parker", None)
    memory.record("parka or parka", "parker or parker", say("parker or parker"))
    assert memory.entries()[0]["count"] == 3
    memory.record("a b c d e f g h i j k l m n o p q r s t u v w x y z", "totally different words here", None)
    memory.record("totally", "some many other words in this place now", None)
    assert CorrectionMemory(path).entries() == memory.entries()


def test_failed_write_keeps_previous_state(memory, path, monkeypatch):
    teach(memory)
    memory.record("call sam", "call pam", None)
    saved, listed = path.read_bytes(), memory.entries()

    def fail(*_):
        raise OSError("disk full")
    monkeypatch.setattr(os, "replace", fail)
    with pytest.raises(OSError):
        memory.record("see you fryday", "see you friday", None)
    with pytest.raises(OSError):
        memory.remove(listed[0]["id"])
    assert memory.entries() == listed and path.read_bytes() == saved
    assert [p.name for p in path.parent.iterdir()] == [path.name]


@pytest.mark.parametrize("raw", [
    b"", b"\xff\xfe\x00", b"{", b"[]", b"null", b'{"version": 99, "entries": []}',
    b'{"version": 1}', b'{"version": 1, "entries": {}}', b'{"version": 1, "entries": [3]}',
    b"[" * 100000])
def test_corrupt_file_loads_empty(path, raw):
    path.parent.mkdir()
    path.write_bytes(raw)
    memory = CorrectionMemory(path)
    assert memory.entries() == []
    assert memory.record(MISREAD, TAUGHT, None) == 1
    assert len(CorrectionMemory(path).entries()) == 1


@pytest.mark.parametrize("field,value", [
    ("id", 5), ("id", "../x"), ("heard", "UPPER"), ("heard", "parker"), ("corrected", "a b c d e"),
    ("count", 0), ("count", True), ("weight", "1"), ("weight", float("nan")), ("weight", 1e9),
    ("order", -1), ("examples", []), ("examples", [{"left": "", "right": "", "key": "!!", "frames": 9}]),
    ("examples", [{"left": "", "right": "", "key": "AAAA", "frames": 9}]), ("rejects", None)])
def test_corrupt_entry_loads_empty(memory, path, field, value):
    teach(memory)
    data = json.loads(path.read_text())
    data["entries"][0][field] = value
    path.write_text(json.dumps(data))
    assert CorrectionMemory(path).entries() == []


def test_truncated_and_duplicated_files(memory, path):
    teach(memory)
    raw = path.read_bytes()
    path.write_bytes(raw[:len(raw) // 2])
    assert CorrectionMemory(path).entries() == []
    data = json.loads(raw)
    data["entries"] *= 2
    path.write_text(json.dumps(data))
    assert CorrectionMemory(path).entries() == []


def test_directory_in_place_of_file(tmp_path):
    assert CorrectionMemory(tmp_path).entries() == []


def test_imports_only_numpy_and_stdlib():
    tree = ast.parse(Path(corrections.__file__).read_text())
    names = {a.name.split(".")[0] for n in ast.walk(tree) if isinstance(n, ast.Import) for a in n.names}
    names |= {n.module.split(".")[0] for n in ast.walk(tree) if isinstance(n, ast.ImportFrom)}
    assert names - set(sys.stdlib_module_names) == {"numpy"}
    code = "import sys, corrections; assert 'mlx' not in sys.modules"
    subprocess.run([sys.executable, "-c", code], cwd=Path(corrections.__file__).parent, check=True)
