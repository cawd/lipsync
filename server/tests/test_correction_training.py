"""Exercise correction selection without a checkpoint or any stored user clips."""

from types import SimpleNamespace

import pytest

from samples import FRAME_BYTES
from train import prepare_training


def clip(marker, count=5):
    return bytes([marker]) * (FRAME_BYTES * count)


class FakeModel:
    def __init__(self):
        self.extracted = []

    def labels(self, text):
        tokens = {"Repeat": [3, 3, 3, 4], "Empty": []}.get(text, [2, 4])
        return SimpleNamespace(tolist=lambda: tokens)

    def features(self, data):
        self.extracted.append(data[0])
        steps = len(data) // FRAME_BYTES
        return SimpleNamespace(marker=data[0], size=lambda dim: steps)


def calibration():
    return [(f"Sentence {i}", clip(i)) for i in range(24)]


def test_corrections_are_training_only_and_leave_all_six_holdouts_unchanged():
    samples = calibration()
    extras = [("Other phrase", clip(30)), ("Sentence 3", clip(31)),
              (" sÉnTeNce—7?! ", clip(32)), ("sentence_11", clip(33)),
              ("Mislabeled duplicate", samples[15][1])]
    model = FakeModel()
    training, test = prepare_training(model, samples, extras)
    assert [(phrase, x.marker) for phrase, x in test] == [
        (f"Sentence {i}", i) for i in [3, 7, 11, 15, 19, 23]
    ]
    assert [x.marker for _, x in training] == [i for i in range(24) if i % 4 != 3] + [30]
    assert len(model.extracted) == 25


def test_newest_48_valid_corrections_and_invalid_clips_do_not_displace_older_ones(capsys):
    corrections = [(f"Private phrase {i}", clip(i)) for i in range(30, 90)]
    corrections.extend([
        ("Private phrase", b"invalid"),
        ("Repeat", clip(90)),  # Four token targets with two repeats need six steps.
        ("Empty", clip(91)),
        ("...", clip(92)),
        ("Sentence 23", clip(93)),
        ("Repeat", clip(94, count=6)),
    ])
    model = FakeModel()
    training, test = prepare_training(model, calibration(), corrections)
    assert len(test) == 6
    assert sorted(x.marker for _, x in training[18:]) == list(range(43, 90)) + [94]
    assert len(model.extracted) == 24 + 48
    assert capsys.readouterr() == ("", "")


def test_missing_corrections_preserve_calibration_and_invalid_base_clips_still_fail():
    samples = calibration()
    training, test = prepare_training(FakeModel(), samples, [])
    assert len(training) == 18 and len(test) == 6
    samples[0] = ("Repeat", clip(88))
    with pytest.raises(ValueError, match="too short") as error:
        prepare_training(FakeModel(), samples, [])
    assert "Repeat" not in str(error.value)


def test_stored_corrections_are_speaker_specific_and_clip_only(tmp_path, monkeypatch):
    from corrections import remember, training_samples

    monkeypatch.setenv("LIPSYNC_DATA", str(tmp_path))
    remember("other", "Guess", "Other speaker", clip(30))
    remember("tester", "Guess", "Only text")
    remember("tester", "Guess", "Only eligible clip", clip(31))
    remember("tester", "Guess", "Sentence 19!", clip(32))
    remember("tester", "Guess", "Repeat", clip(33))
    training, test = prepare_training(FakeModel(), calibration(), training_samples("tester"))
    assert [x.marker for _, x in training[18:]] == [31]
    assert len(test) == 6


def test_confirmation_and_correction_balance_protects_holdouts_and_name_sources():
    samples = calibration()
    corrected = [(f"Edited {i}", clip(i)) for i in range(30, 81)]
    confirmed = [(f"Accepted {i}", clip(i)) for i in range(101, 151)]
    confirmed += [("sentence_7!", clip(160)), ("Another phrase", clip(11)),
                  ("Another phrase", clip(0)), ("Duplicate", clip(150))]
    names = []
    training, test = prepare_training(FakeModel(), samples, corrected, confirmations=confirmed,
                                      name_sources=names)
    markers = [x.marker for _, x in training[18:]]
    assert markers[:24] == list(range(80, 56, -1))
    assert markers[24:] == list(range(150, 126, -1))
    assert [x.marker for _, _, x in names] == markers[:24]
    assert [x.marker for _, x in test] == [3, 7, 11, 15, 19, 23]
    only, _ = prepare_training(FakeModel(), samples, [], confirmations=confirmed)
    assert len(only) == 18 + 24
    mostly, _ = prepare_training(FakeModel(), samples, corrected, confirmations=confirmed[:3])
    assert len(mostly) == 18 + 48
