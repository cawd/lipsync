import random

import pytest

torch = pytest.importorskip("torch")
from prime.finetune import augmented_record, frontend
from hashlib import sha256
from types import SimpleNamespace


def test_mirrored_frontend_preserves_temporal_padding(tmp_path):
    batch = []
    for n in (5, 8):
        path = tmp_path / str(n)
        data = bytes(range(88)) * (88 * n)
        path.write_bytes(data)
        batch.append((n, path, sha256(data).digest(), None))
    video = SimpleNamespace(frontend=lambda x: x)
    raw = frontend(video, batch, "cpu")
    mirror = frontend(video, batch, "cpu", mirror=True)
    assert torch.equal(raw.flip(-1), mirror)
    assert not mirror[0, 5:].count_nonzero()
    assert mirror[0, 0, 0, 0, 0] > mirror[0, 0, 0, 0, -1]


def test_cached_views_and_targets_are_immutable():
    original = torch.arange(160.).view(80, 2)
    record = (original.clone(), torch.tensor([3, 4]), -original)
    rng = random.Random(42)
    outputs = [augmented_record(record, rng) for _ in range(60)]
    assert any(torch.equal(x, original) for x, _ in outputs)
    assert any(torch.equal(x, -original) for x, _ in outputs)
    assert torch.equal(record[0], original) and torch.equal(record[2], -original)
    masked = []
    for x, label in outputs:
        assert x.shape == original.shape and label is record[1]
        masked.append((x.abs() != original).any(-1).sum().item())
    assert max(masked) == 4


def test_shift_is_fixed_across_time_and_preserves_padding(tmp_path):
    batch = []
    for n in (5, 8):
        path = tmp_path / str(n)
        data = bytes(range(88)) * (88*n)
        path.write_bytes(data)
        batch.append((n, path, sha256(data).digest(), None))
    shifted = frontend(SimpleNamespace(frontend=lambda x:x), batch, "cpu", mirror=True, shift=True)
    assert shifted.shape == (2, 8, 1, 88, 88)
    assert not shifted[0, 5:].count_nonzero()
    assert torch.equal(shifted[0, 0], shifted[0, 4])


def test_pool_cycles_through_each_source_before_repetition():
    from prime.pool_schedule import epoch_rows
    primary = list(range(555))
    auxiliary = list(range(555, 1803))
    views = [epoch_rows(primary, auxiliary, i, 42, 278) for i in range(1, 6)]
    assert all(len(set(rows)) == 833 and rows[:555] == primary for rows in views)
    assert set.union(*map(set, views)) == set(range(1803))
    assert views[0] == epoch_rows(primary, auxiliary, 1, 42, 278)
    with pytest.raises(ValueError):
        epoch_rows(primary, auxiliary, 1, 42, 2000)
