import json
import pytest

torch = pytest.importorskip("torch")
from prime.paired_teacher import eligible, regularizer, validate


def test_teacher_omits_disagreements_and_end_of_sentence():
    targets = torch.tensor([0, 1])
    teacher = eligible(torch.tensor([[2., 1.], [8., 1.], [3., 4.]]), targets)
    assert teacher.shape == (2, 2)
    assert teacher[1].sum() == 0
    predicted = torch.zeros(2, 3, 2, requires_grad=True)
    penalty = regularizer(predicted, [teacher, None])
    expected = torch.nn.functional.kl_div(torch.zeros(2).log_softmax(0), teacher[0], reduction="sum")
    assert torch.allclose(penalty, expected / 2)
    penalty.backward()
    assert predicted.grad[0, 0, 0] < 0
    assert not predicted.grad[0, 1:].any() and not predicted.grad[1].any()


def test_wrong_teacher_and_identical_distribution():
    logits = torch.tensor([[[1., 0.], [0., 1.]]], requires_grad=True)
    for index in (0, 1):
        teacher = eligible(logits[0].detach(), torch.tensor([index]))
        penalty = regularizer(logits, [teacher])
        assert abs(penalty.item()) < .00001
    with pytest.raises(ValueError):
        regularizer(logits, [torch.zeros(2, 2)])


def test_matching_requires_same_training_key_and_label_but_distinct_video(tmp_path):
    train, voice = tmp_path / "train", tmp_path / "pairs"
    y = torch.tensor([2, 1])
    for folder in [train, voice]:
        folder.mkdir()
        (folder / "manifest.json").write_text(json.dumps([dict(id="s1", reference="go there")]))
    silent = [(10, train / "s1.gray", b"x", y)]
    voiced = [(13, voice / "s1.gray", b"y", y)]
    validate(train, voice, silent, voiced, same_view=False)
    validate(train, train, silent, silent, same_view=True)
    with pytest.raises(ValueError):
        validate(train, voice, silent, silent, same_view=False)
    (voice / "manifest.json").write_text(json.dumps([dict(id="s1", reference="new")]))
    with pytest.raises(ValueError):
        validate(train, voice, silent, voiced, same_view=False)
