"""Synthetic introductions and CTC emissions only. No private speaker state."""

import hashlib
import json
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
import name_training as names
from samples import FRAME_BYTES
from train import prepare_training


class Frozen:
    tokens = ["<blank>", "<unk>", "MY", "NAME", "IS", "ANN", "WEST", "<eos>"]

    def __init__(self):
        self.logits = torch.full((1, 30, len(self.tokens)), -20.0)
        self.logits[:, :, 0] = 0
        for i, t in enumerate([2, 6, 10, 16, 21], start=2):
            self.logits[0, t, i] = 20
        self.video = SimpleNamespace(ctc=SimpleNamespace(log_softmax=lambda x: x.log_softmax(-1)))
        self.calls = 0

    def encode(self, features):
        assert not torch.is_grad_enabled()
        self.calls += 1
        return self.logits

    def labels(self, text):
        labels = [self.tokens.index(w) if w in self.tokens else 1 for w in text.upper().rstrip(".").split()]
        return torch.tensor(labels, dtype=torch.long)

    def features(self, clip):
        return torch.arange(30 * 8).reshape(1, 30, 8).float()


def sample(i):
    return bytes([i]) * FRAME_BYTES * 30


def test_intro_only_recognizes_explicit_name_suffixes():
    assert names.introduction("Hi, my name is Ann West.") == ("Hi, my name is", "Ann West")
    assert names.introduction("MY NAME IS Lou") == ("MY NAME IS", "Lou")
    assert names.introduction("My name is Ana Mae O’Neill") == ("My name is", "Ana Mae O'Neill")
    for text in ["Ann West", "My name is", "Your name is Jo", "My name is Jo and I",
                 "my name is a secret", "my name is Jo Li on Tuesdays", "My name is 123"]:
        assert names.introduction(text) is None


def test_viterbi_repeated_tokens_need_a_blank():
    logits = torch.tensor([[-10., 0.], [0., -10.], [-10., 0.]]).numpy()
    assert names.align(logits, [1, 1]) == [[0, 1], [2, 3]]
    assert names.align(logits[:2], [1, 1]) is None


def test_stock_alignment_uses_prefix_anchor_and_rejects_unsupported_labels():
    model = Frozen()
    phrase = "My name is Ann West."
    features = model.features(sample(70))
    assert names.name_span(model, phrase, features) == ("Ann West", 11, 28)
    assert names.name_span(model, "My name is Unknown", features) is None
    model.logits[:, :, 4] = -20  # Anchor missing.
    assert names.name_span(model, phrase, features) is None
    model = Frozen()
    model.logits[:, :, 5:] = -20  # No evidence for the corrected name.
    assert names.name_span(model, phrase, features) is None
    model.logits[0, 0, 0] = float("nan")
    assert names.name_span(model, phrase, features) is None


def test_corrected_name_is_training_only_and_reuses_existing_features(tmp_path):
    model = Frozen()
    samples = [(f"Training phrase {i}", sample(i)) for i in range(24)]
    clip = sample(100)
    phrase = "My name is Ann West."
    sources = []
    training, test = prepare_training(model, samples, [(phrase, clip), (phrase, sample(3))],
                                      name_sources=sources)
    assert len(training) == 19 and len(test) == 6 and len(sources) == 1
    output = tmp_path / "name-spans.json"
    extra = names.examples(model, sources, samples, output)
    assert len(extra) == 1
    labels, features = extra[0]
    assert labels.tolist() == [5, 6]
    assert torch.equal(features, training[-1][1][:, 11:28, :])
    assert features.untyped_storage().data_ptr() == training[-1][1].untyped_storage().data_ptr()
    key = hashlib.sha256(clip + phrase.encode("utf8")).hexdigest()
    assert json.loads(output.read_text()) == {key: [11, 28]}
    assert list(tmp_path.iterdir()) == [output]
    # Drop stale rows when the correction is relabeled.
    assert not names.examples(model, [("Meet Ann West", clip, features)], samples, output)
    assert json.loads(output.read_text()) == {}


def test_reserved_labels_and_video_are_excluded_and_work_is_bounded(tmp_path):
    model = Frozen()
    phrase = "My name is Ann West"
    sources = [(phrase, sample(i), model.features(sample(i))) for i in range(12)]
    output = tmp_path / "name-spans.json"
    assert not names.examples(model, sources, [("Ann West", sample(99))], output)
    assert not names.examples(model, sources[:1], [("Different", sample(0))], output)
    assert model.calls == 0
    extra = names.examples(model, sources, [], output)
    assert len(extra) == names.MAX_EXAMPLES
    model.calls = 0
    model.logits[:, :, 4] = -20
    assert not names.examples(model, sources, [], output)
    assert model.calls == names.MAX_ALIGNMENTS
