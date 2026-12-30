import random
import pytest

torch = pytest.importorskip("torch")
from prime.finetune import transfer_views


def test_transfer_never_mutates_source_or_labels_and_keeps_timing_order():
    x = torch.arange(100).float().reshape(50, 2)
    y = torch.tensor([1, 2, 3])
    batch = [(x, y), (x[:24] * 3 + 18, y)]
    lengths = set()
    for seed in range(20):
        config = dict(tempo=True, mix_style=True)
        first = transfer_views(batch, random.Random(seed), **config)
        second = transfer_views(batch, random.Random(seed), **config)
        for (features, label), (again, _) in zip(first, second, strict=True):
            assert torch.equal(features, again)
            assert label is y
            assert torch.isfinite(features).all()
            assert (features.diff(dim=0) >= 0).all()
        lengths.add(len(first[0][0]))
    assert min(lengths) < 50 < max(lengths)
    assert torch.equal(x, torch.arange(100).float().reshape(50, 2))


def test_ctc_repeat_constraint_and_flat_bfloat16_features():
    x = torch.ones(19, 3).bfloat16()
    y = torch.ones(10, dtype=torch.long)
    batch = [(x, y), (x + 3, y)]
    mixed = False
    for seed in range(16):
        a, b = transfer_views(batch, random.Random(seed), tempo=True, mix_style=True)
        for features, _ in (a, b):
            assert len(features) >= 19
            assert features.dtype == torch.bfloat16 and torch.isfinite(features).all()
        mixed |= a[0].mean().item() > 1
    assert mixed
    assert transfer_views([(x, y)], random.Random(0), mix_style=True)[0][0] is x


def test_fusion_does_not_change_timeline_or_original():
    from prime.view_study import fuse
    x = torch.arange(4.).view(2, 2)
    views = (x, x + 2, x + 6)
    assert torch.equal(fuse("blend", *views), x + 1)
    assert torch.equal(fuse("offset", *views), x + 3)
    assert torch.equal(fuse("combined", *views), x + 2)
    assert torch.equal(fuse("native", *views), torch.arange(4.).view(2, 2))
    with pytest.raises(ValueError):
        fuse("blend", x, x[:1], x)
