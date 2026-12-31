"""Small synthetic public-driver fixtures only. No checkpoints, CUDA or downloads."""
from hashlib import sha256
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
import sys
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from prime import temporal_gain as study
from test_clean_panel import video
from test_speaker_depth import Delta

nn = torch.nn


def test_kernel_decomposition_and_motion_invariance_away_from_padding():
    kernel = torch.randn(7, 1, 5, 3, 3, dtype=torch.float64)
    g = torch.linspace(-20., 20., 7, dtype=kernel.dtype)
    dc = study.direction(kernel, "static")
    motion = study.direction(kernel, "dynamic")
    torch.testing.assert_close(dc + motion, kernel)
    torch.testing.assert_close(motion.sum(2), torch.zeros_like(motion[:, :, 0]))
    whole = study.folded(kernel, study.direction(kernel, "whole"), g)
    torch.testing.assert_close(whole, kernel * (1 + .15 * g.tanh())[:, None, None, None, None])
    assert torch.equal(study.folded(kernel, study.direction(kernel, "identity"), g), kernel)
    for arm in study.ARMS:
        assert torch.equal(study.folded(kernel, study.direction(kernel, arm), g * 0), kernel)
    x = torch.randn(1, 1, 1, 4, 4, dtype=kernel.dtype).expand(-1, -1, 9, -1, -1)
    original = nn.functional.conv3d(x, kernel, padding=(2, 1, 1))
    changed = nn.functional.conv3d(x, study.folded(kernel, motion, g), padding=(2, 1, 1))
    torch.testing.assert_close(original[:, :, 2:-2], changed[:, :, 2:-2])
    assert not torch.equal(original[:, :, 0], changed[:, :, 0])


class TinyFrontend(nn.Module):
    def __init__(self):
        super().__init__()
        self.frontend3D = nn.Sequential(
            nn.Conv3d(1, 64, (5, 7, 7), padding=(2, 3, 3), bias=False), nn.BatchNorm3d(64))

    def forward(self, pixels):
        # Subsample to 4 x 4 to keep synthetic tests small.
        z = self.frontend3D(pixels.transpose(1, 2)[..., 11::22, 11::22])
        return z.mean((-1, -2)).transpose(1, 2)[..., :2]


def objective(net, batch):
    assert len(batch) == 1
    x, label = batch[0]
    h = net.proj_encoder(x)
    for block in net.encoder.encoders:
        attention = block.self_attn
        h = h + .04 * (attention.linear_q(h) + attention.linear_v(h))
    return (h - label.float()).square().mean()


@pytest.fixture
def tiny(tmp_path, monkeypatch):
    torch.manual_seed(9)
    net = video()
    net.frontend = TinyFrontend().eval().requires_grad_(False)
    model = SimpleNamespace(video=net, labels=lambda s: torch.tensor([int(s)]))
    rows = []
    for i in range(24):
        n = 5 + (3*i) % 5
        path = tmp_path / f"train_{i:05}.gray"
        data = bytes(range(i, i+n)) * 7744
        path.write_bytes(data)
        rows.append(dict(id=path.stem, path=str(path), user="p0", frames=n, role="fit",
                         sha256=sha256(data).hexdigest(), reference=str(i+1)))
    ft = study.depth.ft
    raw_frontend = ft.frontend
    monkeypatch.setattr(ft, "frontend", lambda v, chunk, _: raw_frontend(v, chunk, "cpu"))
    monkeypatch.setattr(ft, "joint_loss", objective)
    monkeypatch.setitem(sys.modules, "avsr", SimpleNamespace(ProjectionAdapter=Delta, Recognizer=object))
    return model, rows


def test_identity_equals_original_attention_fit_tensor_for_tensor(tiny, monkeypatch):
    model, rows = tiny
    spec = spec_from_file_location("reference", Path(study.__file__).with_name("personal_study.py"))
    reference = module_from_spec(spec)
    monkeypatch.setattr(sys, "path", list(sys.path))
    spec.loader.exec_module(reference)
    monkeypatch.setitem(sys.modules, "personal_study", reference)
    expected = study.clean.fit_one(model, rows[:4], attention_only=True)["attention"]
    actual = study.fit(model, rows[:4], "identity")
    assert torch.equal(actual[study.KERNEL], model.video.get_parameter(study.KERNEL))
    assert set(actual) == set(expected) | {study.KERNEL}
    assert len(expected) == 25 and all(torch.equal(actual[k], v) for k, v in expected.items())


def test_train_each_direction_restore_kernel_and_no_base_mutation(tiny):
    model, rows = tiny
    net = model.video
    original = {k: v.clone() for k, v in net.state_dict().items()}
    kernel = net.get_parameter(study.KERNEL)
    for arm in ("static", "whole", "dynamic"):
        packet = study.fit(model, rows[:4], arm)
        assert not torch.equal(kernel, packet[study.KERNEL])
        assert not torch.equal(net.proj_encoder.weight, packet[study.depth.PROJECTION])
        assert all(not value.requires_grad for value in packet.values())
        with pytest.raises(RuntimeError, match="early exit"):
            with study.restore(net, packet) as qv:
                assert set(qv) == study.ATTENTION
                assert torch.equal(net.get_parameter(study.KERNEL), packet[study.KERNEL])
                raise RuntimeError("early exit")
        assert net.get_parameter(study.KERNEL) is kernel
        assert all(torch.equal(original[k], v) for k, v in net.state_dict().items())
        assert all(p.grad is None and not p.requires_grad for p in net.parameters())
        assert not any(m._forward_hooks or m._forward_pre_hooks for m in net.modules())
    repeat = study.fit(model, rows[:4], "dynamic")
    assert all(torch.equal(packet[k], repeat[k]) for k in repeat)
    for bad in (dict(packet, decoder=torch.ones(1)), dict(packet, **{study.KERNEL: kernel * torch.nan})):
        with pytest.raises(ValueError, match="packet"), study.restore(net, bad):
            pytest.fail("invalid weights installed")


def test_24_shot_grouped_cache_is_stable_and_enrollment_order_preserved(tiny, monkeypatch):
    model, rows = tiny
    session = study.clean.session
    with pytest.raises(ValueError, match="exact ordered"):
        study._support(model, rows)
    monkeypatch.setattr(session, "SUPPORT", sha256(session.encode(rows)).hexdigest())
    samples = study._support(model, rows)
    assert len({id(x[0]) for x in samples}) == 4
    for i, (pixels, j, x, y) in enumerate(samples):
        assert pixels.shape[0] == 6 and not pixels[j, len(x):].count_nonzero()
        assert y.item() == i+1 and len(x) == rows[i]["frames"]
        assert torch.equal(model.video.frontend(pixels)[j, :len(x)], x)


def test_reject_bad_rows_and_restore_after_failed_loss(tiny, monkeypatch):
    model, rows = tiny
    for bad in (dict(rows[0], role="check"), dict(rows[0], reference=""), rows[1],
                dict(rows[0], user="other"), dict(rows[0], frames=4)):
        with pytest.raises(ValueError):
            study.fit(model, [bad, *rows[1:4]], "dynamic")
    original = model.video.get_parameter(study.KERNEL)

    def fail(_video, _batch):
        raise RuntimeError("abort")

    monkeypatch.setattr(study.depth.ft, "joint_loss", fail)
    with pytest.raises(RuntimeError, match="abort"):
        study.fit(model, rows[:4], "dynamic")
    assert model.video.get_parameter(study.KERNEL) is original
    assert not any(m._forward_hooks or m._forward_pre_hooks for m in model.video.modules())
