import pytest
from prime.eval_bundle import sample

torch = pytest.importorskip("torch")
from prime.word_risk import alternatives, distance, expected_wer


def test_prime_reward_grades_near_misses():
    row = {"id":"test_00000", "reference":"let us meet today"}
    readings = ["Let us meet today!", "let us meet tomorrow", "let us", "other", "", "one two three four five"]
    values = [sample(i, row, text) for i, text in enumerate(readings)]
    assert [v["reward"] for v in values] == [1, .75, .5, 0, 0, 0]
    assert [v["correct"] for v in values] == [True] + [False] * 5
    assert values[-1]["metrics"]["wer"] == 1.25


def test_alternatives_distinguish_repeat_and_blank():
    hypotheses = alternatives([[1, 0], [1, 0], [1, 0]], [1, 2, 0], [1, 1])
    assert hypotheses == [(1, 1), (1,)]
    assert distance(["a", "b", "c"], ["a", "c"]) == 1


def test_expected_error_has_gradient_toward_closer_transcript():
    # One frame with one competing wrong word. Check probability and derivative.
    tokens = ["<blank>", "▁one", "▁two", "▁three"]
    x = torch.tensor([[[-3., 0., 2., -4.]]], requires_grad=True)
    loss = expected_wer(x, [torch.tensor([1])], torch.tensor([1]), tokens)
    assert loss.item() == pytest.approx(1/(1 + __import__("math").exp(-1)))
    loss.backward()
    assert x.grad[0, 0, 1] < 0 < x.grad[0, 0, 2]
    assert x.grad[0, 0, 3] == 0


def test_padding_does_not_change_risk_or_receive_gradients():
    tokens = ["<blank>", "▁a", "▁b", "▁c"]
    x = torch.randn((2, 7, 4), generator=torch.Generator().manual_seed(17), requires_grad=True)
    labels = [torch.tensor([1, 1]), torch.tensor([2, 3])]
    lengths = torch.tensor([7, 3])
    risk = expected_wer(x, labels, lengths, tokens)
    single = [expected_wer(x[i:i+1, :n], [labels[i]], lengths[i:i+1], tokens)
              for i, n in enumerate(lengths)]
    assert risk.item() == pytest.approx(torch.stack(single).mean().item())
    risk.backward()
    assert torch.isfinite(x.grad).all() and x.grad[1, 3:].count_nonzero() == 0
