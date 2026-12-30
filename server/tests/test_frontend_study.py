import random

import pytest

torch = pytest.importorskip("torch")
from prime import frontend_study as study


def test_views_preserve_time_and_do_not_create_motion():
    source = torch.arange(88*88, dtype=torch.uint8).reshape(1, 1, 88, 88).expand(5, -1, -1, -1)
    for seed in (0, 1, 4, 7, 10, 20):
        pixels = study.augment(source, random.Random(seed), True)
        assert pixels.shape == source.shape
        torch.testing.assert_close(pixels, pixels[0:1].expand_as(pixels))
        assert torch.isfinite(pixels).all()
        assert pixels.min() >= -.421/.165 and pixels.max() <= .579/.165


def test_frozen_decoder_and_normalization_state(tmp_path):
    video = torch.nn.Module()
    video.frontend = torch.nn.Sequential(torch.nn.Linear(4, 4), torch.nn.BatchNorm1d(4))
    video.proj_encoder = torch.nn.Linear(4, 4)
    video.encoder = torch.nn.Linear(4, 2)
    params = study.prepare(video, "projection")
    assert set(params) == {"proj_encoder.weight", "proj_encoder.bias"}
    for arm in ("pixels", "camera"):
        params = study.prepare(video, arm)
        assert all(k.startswith(("frontend.", "proj_encoder.")) for k in params)
        assert not video.frontend[1].training
        video.encoder(video.proj_encoder(video.frontend(torch.ones(2, 4)))).sum().backward()
        assert video.frontend[0].weight.grad is not None and video.encoder.weight.grad is None
        assert not video.frontend[1].num_batches_tracked
    path = tmp_path / "study.pt"
    packet = dict(prior=study.paired.PUBLIC_PRIOR, train=study.paired.TRAIN,
                  arm="camera", epoch=study.EPOCHS, weights=params)
    torch.save(packet, path)
    study.restore(video, path, "camera")
    with pytest.raises(ValueError):
        study.restore(video, path, "projection")
    params["encoder.weight"] = video.encoder.weight
    torch.save(packet, path)
    with pytest.raises(ValueError):
        study.restore(video, path, "camera")


def test_gate_rejects_incomplete_runs_regressions_and_changes_in_the_baseline():
    scores = {name: dict(clips=97, words=761, errors=435, exact=5) for name in ("prior", *study.ARMS)}
    assert study.choose(scores) is None
    scores["projection"].update(errors=433, exact=4)
    assert study.choose(scores) is None
    scores["camera"].update(errors=434)
    assert study.choose(scores) == "camera"
    scores["prior"].update(errors=436)
    with pytest.raises(ValueError):
        study.choose(scores)
    del scores["pixels"]
    with pytest.raises(ValueError):
        study.choose(scores)


def test_diagnostic_counts_reference_misses_separately_from_extra_words():
    from prime.frontend_diagnostics import analyze, word_misses
    assert word_misses(["a", "b"], []) == ({0, 1}, 0)
    assert word_misses([], ["a"]) == (set(), 1)
    train = [{"reference": "one two two two two two"}]
    dev = [{"id": "TaL80_01fi_001_sil", "reference": "three one two"}]
    preds = [{"id": dev[0]["id"], "text": "four one two more"}]
    report = analyze(train, dev, preds)
    assert report["total"] == dict(words=3, errors=2, exact=0, insertions=1)
    assert report["reference_words"]["absent"]["missed"] == 1
    assert report["reference_words"]["five_plus"]["missed"] == 0
    with pytest.raises(ValueError):
        analyze(train, dev, preds * 2)


def test_frontend_dashboard_only_uses_aggregate_dev_results(tmp_path):
    import json
    from prime.dashboard import frontend_results
    events = [dict(event="train", epoch=i, arm="pixels", mean_loss=1/i, processed=555)
              for i in range(1, 4)]
    events.append(dict(event="score", split="dev", clips=97, words=761, errors=420, best3=393,
                       exact=5, digest=study.paired.SPLIT, arm="pixels", transcript="hidden"))
    events.append(dict(events[-1], split="test"))
    log = tmp_path / "progress.jsonl"
    log.write_text("\n".join(map(json.dumps, events)))
    result = frontend_results(tmp_path)
    assert len(result) == 1 and result[0]["losses"] == [1, .5, 1/3]
    assert "hidden" not in json.dumps(result)
    log.write_text("\n".join(map(json.dumps, events[1:])))
    with pytest.raises(ValueError):
        frontend_results(tmp_path)


def test_frontend_regression_checks_require_matching_checkpoint_and_cohorts(tmp_path):
    import json
    from prime.dashboard import frontend_check
    def counts(clips, words):
        return dict(clips=clips, words=words, errors=30, best3=25, exact=12)
    test = dict(counts(101, 812), split="test", arm="pixels", digest=study.TEST, event="score")
    external = dict(frontend="pixels", frontend_sha256="a"*64, people=10, all=counts(867, 4877),
                    tracked=counts(866, 4868), everyday=counts(525, 2669))
    (tmp_path/"progress.jsonl").write_text(json.dumps(test))
    (tmp_path/"decision.json").write_text(json.dumps(dict(winner="pixels", sha256="a"*64)))
    path = tmp_path/"external.json"
    path.write_text(json.dumps(external))
    assert frontend_check(tmp_path) is None
    (tmp_path/"closed").touch()
    assert [r["clips"] for r in frontend_check(tmp_path)] == [101, 867, 525]
    path.write_text(json.dumps(dict(external, frontend_sha256="b"*64)))
    with pytest.raises(ValueError):
        frontend_check(tmp_path)
