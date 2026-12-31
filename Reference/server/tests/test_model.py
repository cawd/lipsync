"""Optional, offline integration test against the real upstream architecture."""

import os
import pytest


@pytest.mark.skipif(not os.getenv("LIPSYNC_TEST_MODEL"), reason="Opt in to random-weight architecture test")
def test_beam_audio_and_lora(monkeypatch, tmp_path):
    import torch
    import avsr
    import train

    torch.manual_seed(42)
    monkeypatch.setenv("LIPSYNC_MODEL", "random")
    monkeypatch.setenv("LIPSYNC_AUDIO_MODEL", "random")
    monkeypatch.setenv("LIPSYNC_DATA", str(tmp_path))
    monkeypatch.setattr(avsr, "load_model", lambda path, size, modality:
                        avsr.E2E(size, modality).eval().requires_grad_(False))
    model = avsr.Recognizer()
    frames = bytes([128]) * 88 * 88 * 15
    features = model.features(frames)
    assert features.shape == (1, 15, 512)
    assert isinstance(model.preview(frames, "parker"), str)
    adapter = avsr.ProjectionAdapter(model.video.proj_encoder)
    encoded = model.encode(features, adapter)
    labels = model.labels("Good morning")
    assert torch.equal(labels, model.labels("Good morning!"))
    loss = train.joint_loss(model.video, encoded, labels)
    # A new LoRA adapter starts at zero, so the loss should match upstream E2E
    # before the first update, apart from per-token normalization.
    with torch.no_grad():
        clip = torch.full((1, 15, 1, 88, 88), (128 / 255 - 0.421) / 0.165)
        reference, *_ = model.video(clip, torch.tensor([15]), labels.unsqueeze(0))
        torch.testing.assert_close(loss, reference / len(labels))
    loss.backward()
    assert torch.isfinite(loss) and adapter.up.weight.grad.norm() > 0
    pcm = torch.randint(-1000, 1000, (9600,), dtype=torch.int16).numpy().tobytes()
    assert len(model.hypotheses(features, adapter, pcm)) == 3

    # Exercise the production trainer with cached features and deterministic WER gates.
    monkeypatch.setattr(avsr, "Recognizer", lambda training: model)
    monkeypatch.setattr(model, "features", lambda frames: features)
    monkeypatch.setattr(train, "load_samples", lambda speaker: [("Good morning", frames)] * 4)
    scores = iter([3, 2, 3, 3, 3])
    monkeypatch.setattr(train, "evaluate", lambda *args: next(scores))
    train.train("parker", 1)
    assert model.adapter_for("parker") is not None
    assert model.adapter_for("other") is None
    train.train("parker", 1)
    assert model.adapter_for("parker") is None
