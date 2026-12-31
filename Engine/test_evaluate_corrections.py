import json
import sys

import numpy as np
import pytest

import evaluate_corrections as ec
import runner
from runner import Reading
from test_learning import FakeMemory


class Reader:
    """Always hears 'see' as 'sea' until taught."""

    def evidence(self, lips, face):
        return lips or None

    def choose(self, evidence, memory=None):
        text = evidence
        if memory is not None:
            for heard, fixed in memory.fixes.items():
                text = text.replace(heard, fixed)
        return Reading(text, .3 if "sea" in text else .9, "sea" in text, None)


class WordMemory(FakeMemory):
    def record(self, heard, corrected, features):
        self.calls.append(("record", heard, corrected))
        for a, b in zip(heard.split(), corrected.split()):
            if a != b:
                self.fixes[a] = b
        return 1


def clips(pairs):
    rows = [dict(id=str(i), mode="silent" if ref else "idle", reference=ref, heard=h)
            for i, (h, ref) in enumerate(pairs)]
    return ec.observe(Reader(), rows, lambda row: (row["heard"], None))


PAIRS = [("sea you", "see you"), ("sea them", "see them"), ("good day", "good day"), ("", "lost words")]


def test_learning_improves_held_out_and_cleans_up():
    made = []
    data = clips(PAIRS)
    result = ec.evaluate(Reader(), ec.folds(data, 2), lambda p: made.append(WordMemory(p)) or made[-1])
    assert result["before"]["errors"] == 4 and result["after"]["errors"] == 2
    assert result["after_minus_before"]["delta_edits"] == -2 and result["after_minus_before"]["wins"] == 2
    assert result["changed"] == 2 and result["teaching"] == dict(corrected=2, confirmed=1, learned=2)
    assert len(made) == 2 and made[0].path != made[1].path and not made[0].path.parent.exists()
    assert "sea" not in json.dumps(result)


def test_only_low_skips_confident_readings():
    memory = WordMemory()
    assert ec.teach(memory, clips(PAIRS), only_low=True) == dict(corrected=2, confirmed=0, learned=2)


def test_overlap_and_bad_splits_are_rejected():
    data = clips(PAIRS)
    with pytest.raises(ValueError):
        ec.evaluate(Reader(), [(data, data[:1])], WordMemory)
    with pytest.raises(ValueError):
        list(ec.folds(data, 1))
    with pytest.raises(ValueError):
        ec.evaluate(Reader(), [(data, clips([("sea you", "see you"), ("", "")])[1:])], WordMemory)


def test_repeated_phrases_are_counted():
    data = clips([("sea you", "See you"), ("sea you", "see you!")])
    result = ec.evaluate(Reader(), [(data[:1], data[1:])], WordMemory)
    assert result["held_out_repeats_of_taught_phrases"] == 1


def raw_manifest(folder, items):
    folder.mkdir(exist_ok=True)
    for key, frames in items.items():
        if frames:
            (folder / f"{key}.gray").write_bytes(bytes(88 * 88 * frames))
    path = folder / "manifest.json"
    path.write_text(json.dumps([dict(id=k, reference="see you") for k in items]))
    return path


def test_load_raw_and_paired_manifests(tmp_path):
    rows, read = ec.load_clips(raw_manifest(tmp_path / "raw", dict(a=20, b=0, c=300)))
    assert [r["id"] for r in rows] == ["a"]
    lips, face = read(rows[0])
    assert lips.shape == (20, 88, 88) and face is None
    with pytest.raises(ValueError):
        ec.load_clips(raw_manifest(tmp_path / "bad", {"../x": 0}))
    paired = tmp_path / "m.jsonl"
    paired.write_text(json.dumps(dict(id="s1", mode="silent", clip="s1.npz", instruction="hi", reference="hi")))
    with pytest.raises(ValueError):
        ec.load_clips(paired)
    frames = np.zeros((20, 88, 88), np.uint8)
    np.savez(tmp_path / "s1.npz", lips=frames, face=frames, fps=25)
    rows, read = ec.load_clips(paired)
    assert read(rows[0])[1].shape == (20, 88, 88)


def test_cli(tmp_path, monkeypatch, capsys):
    class Fake(Reader):
        def __init__(self, models):
            pass

        def evidence(self, lips, face):
            return "sea you"

    monkeypatch.setattr(runner, "LiveReader", Fake)
    monkeypatch.setattr(ec, "open_memory", WordMemory)
    one = raw_manifest(tmp_path / "one", dict(a=20, b=20, c=20))
    two = raw_manifest(tmp_path / "two", dict(a=20))

    def run(*args):
        monkeypatch.setattr(sys, "argv", ["evaluate_corrections.py", *map(str, args)])
        ec.main()
        return json.loads(capsys.readouterr().out)

    result = run(one, "--limit", 2, "--replay")
    assert result["after"]["errors"] == 0 and result["replay"]["better"] == 2
    assert run(one, "--held-out", two)["after"]["silent"] == 1
    assert set(run(one, "--confidence-only")) == {"confidence"}
    with pytest.raises(SystemExit):
        run(one, "--held-out", one)


def test_replay_teaches_each_clip_alone():
    made = []
    result = ec.replay(Reader(), clips(PAIRS), lambda p: made.append(WordMemory(p)) or made[-1])
    assert result["before"]["silent"] == 2 and result["before"]["errors"] == 2
    assert result["after"]["errors"] == 0 and (result["better"], result["worse"]) == (2, 0)
