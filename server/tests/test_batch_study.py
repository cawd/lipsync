"""Synthetic CPU tests. No speaker directory, active adapter, or checkpoint."""
from copy import deepcopy

import pytest

torch = pytest.importorskip("torch")
from torch import nn
from batch_study import blend, update, validate_split


class Adapter(nn.Module):
    def __init__(self):
        super().__init__()
        self.up = nn.Linear(3, 11, bias=False)
        self.down = nn.Linear(9, 3, bias=False)

    def delta(self):
        return self.up.weight @ self.down.weight


def test_blend_is_invariant_to_signed_basis_and_keeps_inputs():
    torch.manual_seed(100)
    a = Adapter()
    b = deepcopy(a)
    original = a.delta().detach().clone()
    with torch.no_grad():
        b.up.weight.mul_(-2.)
        b.down.weight.mul_(-.5)
    result = blend(a, b)
    torch.testing.assert_close(result.delta(), original)
    assert result.up.weight.requires_grad and result.down.weight.requires_grad
    with torch.no_grad():
        result.up.weight.zero_()
    torch.testing.assert_close(a.delta(), original)
    torch.testing.assert_close(b.delta(), original)


def test_blend_minimizes_frobenius_error_at_fixed_rank():
    torch.manual_seed(101)
    a, b = Adapter(), Adapter()
    target = (a.delta() + b.delta()) / 2.
    # At most three singular directions can survive projection export.
    lower_bound = torch.linalg.svdvals(target)[3:].norm()
    result = blend(a, b)
    torch.testing.assert_close((result.delta() - target).norm(), lower_bound)
    assert result.down.out_features == result.up.in_features == 3


@pytest.mark.parametrize("values,expected", [
    ([4., -3., -.5, .5], .25),  # Clipping each example first would erase the update.
    ([4., -3.], .5),
    ([.25], .25),
    ([4., 8.], 1.),
])
def test_gradient_average_before_clipping_and_short_final_batch(values, expected):
    linear = nn.Linear(1, 1, bias=False)
    with torch.no_grad():
        linear.weight.zero_()
    optimizer = torch.optim.SGD(linear.parameters(), lr=1.)
    update(linear, optimizer, values, lambda x: linear.weight.sum() * x)
    assert linear.weight.item() == pytest.approx(-expected, abs=1e-6)
    update(linear, optimizer, [0.], lambda x: linear.weight.sum() * x)
    assert linear.weight.item() == pytest.approx(-expected, abs=1e-6)


def test_validation_and_recent_are_disjoint_from_training():
    rows = [(f"Sample {i}", bytes([i])) for i in range(40)]
    train, test, recent = rows[:32], rows[32:38], rows[38:]
    validate_split(train, test, recent)
    with pytest.raises(ValueError):
        validate_split(train, test, recent[:1])
    with pytest.raises(ValueError):
        validate_split(train, test, [("Sámple_0!", bytes([50])), recent[1]])
    with pytest.raises(ValueError):
        validate_split(train, test, [("other", test[-1][1]), recent[1]])
    with pytest.raises(ValueError):
        validate_split(train, test, [recent[0], recent[0]])


def test_four_way_pool_gives_every_fit_equal_weight_and_ignores_order():
    torch.manual_seed(102)
    adapters = [Adapter() for _ in range(4)]
    target = torch.stack([m.delta() for m in adapters]).mean(0)
    optimal = torch.linalg.svdvals(target)[3:].norm()
    result = blend(*adapters)
    torch.testing.assert_close((result.delta() - target).norm(), optimal)
    torch.testing.assert_close(result.delta(), blend(*reversed(adapters)).delta())
