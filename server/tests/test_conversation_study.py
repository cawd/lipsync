"""Small synthetic CPU tests for the public short-conversation study."""
from collections import Counter
from contextlib import nullcontext
import hashlib
import json
from pathlib import Path
import random
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from prime import conversation_study as study


def test_paired_schedule_same_shared_slots_masks_and_balanced_extras():
    control, treatment = [list(study.schedule(a)) for a in study.ARMS]
    assert treatment == list(study.schedule("treatment"))
    assert len(control) == len(treatment) == 4
    assert study.STEPS == 472
    extras = [Counter(), Counter()]
    image = torch.arange(64.)[:, None]
    shared = (image, None, -image)
    for left, right in zip(control, treatment, strict=True):
        for i, slots in enumerate((left, right)):
            assert len(slots) == 705
            assert sorted(index for extra, index, _ in slots if not extra) == list(range(555))
            quota = [index for extra, index, _ in slots if extra]
            assert len(quota) == len(set(quota)) == 150
            extras[i].update(quota)
        for a, b in zip(left, right, strict=True):
            assert a[0] == b[0] and a[2] == b[2]
            if not a[0]:
                assert a[1] == b[1]
                x, _ = study.ft.augmented_record(shared, random.Random(a[2]))
                y, _ = study.ft.augmented_record(shared, random.Random(b[2]))
                assert torch.equal(x, y)
    assert Counter(extras[0].values()) == {1: 510, 2: 45}
    assert extras[1] == {i: 2 for i in range(300)}
    with pytest.raises(ValueError):
        list(study.schedule("other"))


def test_tiny_cpu_fit_keeps_passes_optimizer_and_shared_exposures_matched(monkeypatch):
    # Keep production CUDA and framework switches untouched. Substitute only
    # the study module's device-specific contexts and tiny model objective.
    for key, value in dict(TAL=6, SONI=2, QUOTA=1, BATCH=3, STEPS=12).items():
        monkeypatch.setattr(study, key, value)
    optimizers, lengths = [], []

    def optimizer(params, lr, fused):
        assert lr == 4e-6 and fused
        optimizers.append(lr)
        return torch.optim.AdamW(params, lr=lr, fused=False)

    def objective(video, batch):
        lengths.append(len(batch))
        return video(torch.cat([x for x, _ in batch])).square().mean()

    monkeypatch.setattr(study, "torch", SimpleNamespace(
        manual_seed=lambda seed: None, optim=SimpleNamespace(AdamW=optimizer), nn=torch.nn,
        autocast=lambda *a, **kw: nullcontext(), bfloat16=torch.bfloat16))
    monkeypatch.setattr(study, "ft", SimpleNamespace(
        augmented_record=study.ft.augmented_record, joint_loss=objective))
    monkeypatch.setattr(study, "continuation", SimpleNamespace(training_precision=nullcontext))

    def record(n):
        return (torch.ones(n, 2), torch.ones(n // 2, dtype=torch.long), -torch.ones(n, 2))

    data = ([record(10)] * 6, [record(6)] * 2)
    video = torch.nn.Linear(2, 2)
    initial = video.weight.detach().clone()
    for arm, extra in zip(study.ARMS, [10, 6], strict=True):
        result = study.fit(video, dict(video.named_parameters()), data, arm)
        assert result == dict(updates=12, clips=28, frames=240+4*extra, tokens=120+2*extra,
                              quota_clips=4, quota_frames=4*extra, quota_tokens=2*extra)
        assert not torch.equal(video.weight, initial)
        assert all(p.grad is None for p in video.parameters())
    assert len(optimizers) == 2 and lengths == [3, 3, 1] * 8


def test_cache_pairs_clean_and_shifted_mirror_before_removing_padding(monkeypatch):
    calls = []

    def frontend(video, chunk, device, mirror=False, shift=False):
        assert device == "cuda" and not torch.is_grad_enabled()
        calls.append((mirror, shift, len(chunk)))
        xs = [torch.full((n, 2), -n if mirror else n, dtype=torch.float32) for n, *_ in chunk]
        return torch.nn.utils.rnn.pad_sequence(xs, batch_first=True, padding_value=float("nan"))

    monkeypatch.setattr(study, "torch", SimpleNamespace(
        autocast=lambda *a, **kw: nullcontext(), bfloat16=torch.bfloat16))
    monkeypatch.setattr(study, "ft", SimpleNamespace(frontend=frontend))
    monkeypatch.setattr(study, "continuation", SimpleNamespace(training_precision=nullcontext))
    rows = [(n, None, None, SimpleNamespace(cuda=lambda n=n: n)) for n in range(5, 13)]
    records = study.cache(None, rows)
    assert calls == [(False, False, 6), (True, True, 6), (False, False, 2), (True, True, 2)]
    for a, n, b in records:
        assert a.shape == b.shape == (n, 2) and (a == n).all() and (b == -n).all()


def test_verified_pack_requires_pinned_local_plan(monkeypatch, tmp_path):
    monkeypatch.chdir(tmp_path)
    Path("conversation").mkdir()
    plan = Path("plan.json")
    plan.write_text("not the plan")
    with pytest.raises(ValueError, match="fingerprint"):
        study.verified_pack()
    plan.rename("real.json")
    plan.symlink_to("real.json")
    with pytest.raises(ValueError, match="Linked"):
        study.verified_pack()


def test_training_sources_do_not_request_evaluation_and_check_overlap(monkeypatch, tmp_path):
    monkeypatch.chdir(tmp_path)
    sources = {}
    refs = {}
    for folder, n in (("train", 555), ("conversation", 300)):
        root = Path(folder)
        root.mkdir()
        names = [f"TaL80_{i%58:02}fi_{i:03}_sil" if folder == "train" else f"train_{i:05}" for i in range(n)]
        refs[folder] = [dict(id=name, reference=f"reference number {name}") for name in names]
        (root / "manifest.json").write_text(json.dumps(refs[folder]))
        sources[folder] = [(7-i%2, root / (key + ".gray"), key.encode(), None) for i, key in enumerate(names)]
    calls = []

    def dataset(options, model):
        folder = options.data.name
        calls.append(folder)
        return sources[folder], study.paired.TRAIN if folder == "train" else "conversation"

    monkeypatch.setattr(study, "public", SimpleNamespace(checked_folder=Path))
    monkeypatch.setattr(study, "ft", SimpleNamespace(dataset=dataset))
    summary = dict(dataset_sha256="conversation")
    groups, reserved = study.training_rows(None, summary)
    assert list(map(len, groups)) == [555, 300]
    assert len(reserved.speakers) == 58 and len(reserved.hashes) == 855
    assert calls == ["train", "conversation"]
    assert all(rows[0][0] == 6 and rows[-1][0] == 7 for rows in groups)
    with pytest.raises(ValueError, match="cohort"):
        study.training_rows(None, dict(dataset_sha256="wrong"))
    refs["conversation"][0]["reference"] = refs["train"][0]["reference"].upper()+"!"
    Path("conversation/manifest.json").write_text(json.dumps(refs["conversation"]))
    with pytest.raises(ValueError, match="Overlapping"):
        study.training_rows(None, summary)
    refs["conversation"][0]["reference"] = "clean"
    Path("conversation/manifest.json").write_text(json.dumps(refs["conversation"]))
    sources["conversation"][0] = (6, sources["conversation"][0][1], sources["train"][0][2], None)
    with pytest.raises(ValueError, match="Repeated"):
        study.training_rows(None, summary)


def test_split_checks_speakers_text_and_pixels_across_all_sources(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    Path("dev").mkdir()
    Path("dev/clip.gray").write_bytes(b"synthetic")
    data = SimpleNamespace(ids=["clip"], refs=["Example Phrase!"], groups=["speaker"], split="dev")
    for people, texts, hashes in [
        ({"speaker"}, set(), set()),
        (set(), {"examplephrase"}, set()),
        (set(), set(), {hashlib.sha256(b"synthetic").digest()}),
    ]:
        with pytest.raises(ValueError, match="overlap"):
            study.check_split(data, SimpleNamespace(speakers=people, texts=texts, hashes=hashes))
    reserved = SimpleNamespace(speakers=set(), texts=set(), hashes=set())
    study.check_split(data, reserved)
    with pytest.raises(ValueError, match="overlap"):
        study.check_split(data, reserved)


def tiny_prior():
    video = torch.nn.Module()
    video.proj_encoder = torch.nn.Linear(2, 3)
    video.eval().requires_grad_(False)
    return SimpleNamespace(video=video), dict(video.named_parameters())


@pytest.fixture
def trained(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    study.OUT.mkdir()
    model, initial = tiny_prior()
    original = {k: p.detach().clone() for k, p in initial.items()}
    summary = dict(dataset_sha256="a"*64)
    recipe = study.configuration(summary)
    calls = []

    def fake_fit(video, params, records, arm):
        calls.append(arm)
        with torch.no_grad():
            for key, p in params.items():
                assert torch.equal(p, original[key])
                p.fill_(len(calls))
        return dict(updates=472)

    monkeypatch.setattr(study, "ft", SimpleNamespace(
        configure=lambda video, _: dict(video.named_parameters()),
        atomic_writer=study.ft.atomic_writer, public_path=study.ft.public_path))
    monkeypatch.setattr(study, "cache", lambda *_: [])
    monkeypatch.setattr(study, "fit", fake_fit)
    monkeypatch.setattr(study, "verified_pack", lambda: summary)
    monkeypatch.setattr(study, "training_rows", lambda *_: ([], None))
    monkeypatch.setattr(study, "prior_reader", tiny_prior)
    study.train(model, initial, ([], []), recipe)
    assert calls == ["control", "treatment"]
    assert all(torch.equal(v, original[k]) for k, v in initial.items())
    return recipe, study.fit_report(recipe)


def test_load_reader_verifies_both_complete_training_artifacts(trained):
    recipe, report = trained
    assert set(report["packets"]) == set(study.ARMS)
    assert all(v["updates"] == 472 for v in report["stats"].values())
    with torch.inference_mode():
        for i, arm in enumerate(study.ARMS, 1):
            video = study.load_reader(arm).video
            assert not video.training and all(not p.requires_grad and (p == i).all() for p in video.parameters())
    with pytest.raises(ValueError, match="Unknown"):
        study.load_reader("elsewhere")
    for key in ("plan_sha256", "base_sha256", "initial_sha256", "summary_sha256", "train_sha256"):
        with pytest.raises(ValueError, match="configuration"):
            study.fit_report(recipe | {key: "wrong"})
    (study.OUT / "control.pt").write_bytes(b"changed")
    with pytest.raises(ValueError, match="Changed"):
        study.load_reader("treatment")


@pytest.mark.parametrize("bad", ["arm", "weights", "shape", "nonfinite", "complete", "dtype", "extra"])
def test_even_rehashed_packets_cannot_replace_frozen_heads_or_change_recipe(trained, bad):
    recipe, report = trained
    path = study.OUT / "treatment.pt"
    packet = torch.load(path, weights_only=True, map_location="cpu")
    w = packet["weights"]
    if bad == "arm":
        packet["arm"] = "control"
    elif bad == "weights":
        w["decoder.weight"] = w.pop("proj_encoder.weight")
    elif bad == "shape":
        w["proj_encoder.bias"] = torch.ones(1)
    elif bad == "nonfinite":
        w["proj_encoder.bias"][0] = float("nan")
    elif bad == "complete":
        packet["complete"] = False
    elif bad == "dtype":
        w["proj_encoder.bias"] = w["proj_encoder.bias"].half()
    else:
        packet["additional"] = "unexpected"
    torch.save(packet, path)
    report["packets"]["treatment"] = study.paired.digest(path)
    (study.OUT / "fit.json").write_text(json.dumps(report))
    with pytest.raises(ValueError):
        study.load_reader("treatment")


def test_fixed_regressions_score_all_six_cells_without_transcript_output(trained, monkeypatch, capsys):
    _, report = trained
    model, params = tiny_prior()
    calls, outputs = [], {}

    def cohort(_, split):
        n, words, errors, exact = (97, 761, 435, 5) if split == "dev" else (101, 812, 560, 0)
        counts = [words//n + int(i < words % n) for i in range(n)]
        refs = ["secret " * count for count in counts]
        cost, remainder = divmod(errors, n-exact)
        outputs[split] = [[ref if i < exact else "secret " * (counts[i]-cost-int(i-exact < remainder))]
                          for i, ref in enumerate(refs)]
        return SimpleNamespace(split=split, refs=refs, counts=counts, groups=[i % 12 for i in range(n)],
                               inputs=split)

    def predict(reader, inputs, width):
        assert width == 6
        calls.append(inputs)
        return outputs[inputs]

    monkeypatch.setattr(study, "check_split", lambda *_: None)
    monkeypatch.setattr(study, "continuation", SimpleNamespace(
        evaluation_set=cohort, compare=study.continuation.compare))
    monkeypatch.setattr(study, "beam", SimpleNamespace(predict=predict))
    study.regressions(model, params, report, None)
    raw = (study.OUT / "tal.json").read_text()
    assert "secret" not in raw + capsys.readouterr().out
    results = json.loads(raw)
    assert not results["selection"] and calls == ["dev", "test"] * 3
    for split in ("dev", "test"):
        assert set(results[split]["scores"]) == {"prior", "control", "treatment"}
        assert results[split]["comparisons"]["treatment_vs_control"]["delta_errors"] == 0
    assert not list(study.OUT.glob("*.pred"))
