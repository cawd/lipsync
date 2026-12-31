"""Synthetic CPU fixtures only. No public recordings or trained weights."""
from copy import deepcopy
from types import SimpleNamespace

import pytest

torch = pytest.importorskip("torch")
from prime import internal_language as study

nn = torch.nn


@pytest.fixture
def tiny(monkeypatch):
    """Exercise the reviewed decoder implementation with small random weights."""
    vendor = study.low.ft.SERVER / "vendor/auto_avsr"
    if not (vendor / "espnet/nets/pytorch_backend/decoder/transformer_decoder.py").is_file():
        pytest.skip("Auto-AVSR vendor source is optional on test machines")
    monkeypatch.syspath_prepend(str(vendor))
    from espnet.nets.pytorch_backend.decoder.transformer_decoder import TransformerDecoder

    threads = torch.get_num_threads()
    torch.set_num_threads(1)
    try:
        with torch.random.fork_rng(devices=[]):
            torch.manual_seed(19)
            decoder = TransformerDecoder(odim=15, attention_dim=12, attention_heads=3,
                                         linear_units=19, num_blocks=2).eval().requires_grad_(False)
            language = study.fusion.EnglishLM(vocab=15, embedding=5, dim=12, heads=3, hidden=17,
                                              layers=3).eval().requires_grad_(False)
            yield decoder, language
    finally:
        torch.set_num_threads(threads)


class ZeroBranch(nn.Module):
    def forward(self, x, *_):
        return torch.zeros_like(x)


def bypassed(decoder):
    direct = deepcopy(decoder)
    for block in direct.decoders:
        block.src_attn = ZeroBranch()
    return direct


def causal(ids):
    return torch.ones(1, ids.shape[1], ids.shape[1], dtype=torch.bool).tril()


@torch.inference_mode()
def test_cached_prior_matches_full_causal_bypass_after_beam_splits(tiny):
    decoder = tiny[0].double()
    direct = bypassed(decoder)
    estimate = study.InternalPrior(decoder)
    ids = torch.full((3, 1), 14)
    cache = None
    zeros = torch.zeros(3, 5, 12, dtype=torch.double)
    baseline = decoder.forward_one_step(ids, causal(ids), zeros)[0]
    for block in decoder.decoders:
        block.src_attn.register_forward_pre_hook(lambda *_: pytest.fail("Read visual memory"))
    for step in range(8):
        scores, cache = estimate(ids, cache)
        expected = direct.forward_one_step(ids, causal(ids), None)[0]
        torch.testing.assert_close(scores, expected, atol=1e-11, rtol=1e-11)
        if not step:
            assert not torch.allclose(baseline, expected)
        assert len(cache) == 2 and cache[0].shape == (3, 3, step+1, 8)
        parents = torch.tensor([2, 0, 2])
        cache = [x[parents] for x in cache]
        ids = torch.cat((ids[parents], torch.randint(2, 14, (3, 1))), 1)
    for damaged in (None, cache[:1], [x[:, :, :-1] for x in cache]):
        with pytest.raises(ValueError):
            estimate(ids, damaged)
    with pytest.raises(ValueError):
        study.InternalPrior(decoder.train())
    decoder.eval().decoders[1].concat_after = True
    with pytest.raises(ValueError):
        study.InternalPrior(decoder)


@torch.inference_mode()
def test_joint_beam_preserves_visual_shortlist_and_all_three_cache_families(tiny):
    decoder, language = tiny
    visual_only = bypassed(decoder)
    external = study.fusion.FusionDecoder(decoder, language)
    trial = study.CompensatedDecoder(external)
    ids = torch.full((3, 1), 14)
    memory = torch.randn(3, 7, 12)
    valid = torch.arange(7)[None, None, :] < torch.tensor([7, 5, 6])[:, None, None]
    shared = original = None
    for _ in range(6):
        mask = causal(ids)
        actual, shared = trial.forward_one_step(ids, mask, memory, valid, shared)
        simple, original = external.forward_one_step(ids, mask, memory, valid, original)
        direct, _ = visual_only.forward_one_step(ids, mask, None)
        torch.testing.assert_close(actual, simple - (.15/.9) * direct, atol=1e-5, rtol=1e-5)
        assert len(shared) == 2 + 3 + 2
        assert torch.equal(actual.isfinite(), simple.isfinite())
        assert (actual.isfinite().sum(1) == 9).all() and actual[:, :2].isneginf().all()
        if ids.size(1) == 1:
            assert actual[:, -1].isneginf().all()
        parents = torch.tensor([2, 0, 2])
        shared = [x[parents] for x in shared]
        original = [x[parents] for x in original]
        memory, valid = memory[parents], valid[parents]
        ids = torch.cat((ids[parents], torch.randint(2, 14, (3, 1))), 1)


@torch.inference_mode()
def test_nonfinite_or_misaligned_internal_scores_fail_closed(tiny):
    decoder, language = tiny
    trial = study.CompensatedDecoder(study.fusion.FusionDecoder(decoder, language))
    ids = torch.full((2, 1), 14)
    memory = torch.randn(2, 5, 12)

    class BrokenPrior:
        depth = 2

        def __call__(self, ids, cache):
            return bad, []

    trial.prior = BrokenPrior()
    for bad in (torch.full((2, 15), float("nan")), torch.full((2, 15), -torch.inf), torch.zeros(2, 14)):
        with pytest.raises(ValueError, match="Invalid internal LM scores"):
            trial.forward_one_step(ids, causal(ids), memory, None, None)


class Encoder:
    encoders = []

    def __call__(self, features, mask):
        return features, mask


@torch.inference_mode()
def test_final_ctc_score_uses_both_coefficients_once_including_eos(tiny):
    decoder, language = tiny
    decoder.output_layer.weight.zero_()
    decoder.output_layer.bias.copy_(-torch.arange(15))
    decoder.output_layer.bias[14] = 7.
    language.decoder.weight.zero_()
    language.decoder.bias.zero_()
    language.decoder.bias[3] = 2.
    language.decoder.bias[13] = 25.  # unsupported visual token
    video = SimpleNamespace(encoder=Encoder(), proj_encoder=nn.Identity(), decoder=decoder,
                            ctc=SimpleNamespace(ctc_lo=nn.Linear(12, 15)), blank=0, sos=14, eos=14)
    model = SimpleNamespace(video=video, tokens=[])
    variants = study.readers(model, language)
    assert variants["raw"] is model and variants["external"].video.decoder.decoder is decoder
    features = [torch.randn(n, 12) for n in (5, 9)]
    paths, scores = study.fusion.beam.read(variants["compensated"].video, features, 6)
    visual, lm = (m.bias.log_softmax(-1) for m in (decoder.output_layer, language.decoder))
    # In this fixture the visual and prefix-only logits agree exactly.
    expected = (.9 - .15) * visual + .30 * lm
    for x, options, totals in zip(features, paths, scores, strict=True):
        for ids, value in zip(options, totals, strict=True):
            piece = ids[0]
            assert 2 <= piece <= 10 and ids[1:] == [14, 14, 14]
            ctc = video.ctc.ctc_lo(x)[:, None].log_softmax(-1)
            loss = nn.functional.ctc_loss(ctc, torch.tensor([piece]), [len(x)], [1])
            assert value == pytest.approx(float(expected[piece]+expected[14]-.1*loss), abs=1e-5)


def queries(n):
    return [dict(role="check", id=f"row{n}_{i}", path=f"file{i}", frames=n+7-i, sha256=f"{n}_{i}",
                 session=17+i%4 if n == 200 else i%26, user=str(i%4)) for i in range(n)]


def test_both_cohorts_share_one_fit_and_rotating_batches_preserve_order(monkeypatch):
    rows = queries(200)
    rows[-2]["path"] = None
    later = queries(300)
    support = [dict(path=f"fit{i}", role="fit", reference="synthetic") for i in range(24)]
    model = SimpleNamespace(video=SimpleNamespace(proj_encoder=nn.Linear(1, 1)))
    projection = torch.ones(1, 1)
    arms = dict(raw=model, external=object(), compensated=object())
    calls = []
    events = []
    monkeypatch.setattr(study.low, "reserve", lambda: (support, rows))
    monkeypatch.setattr(study.low, "blind_extra", lambda samples: later if samples == support + rows else None)
    monkeypatch.setattr(study.session, "support", lambda rows: {"unique24":rows})
    monkeypatch.setattr(study.fusion, "visual_model", lambda: model)
    monkeypatch.setattr(study.fusion, "load_lm", lambda path: SimpleNamespace(cuda=lambda: "lm"))
    monkeypatch.setattr(study, "readers", lambda reader,lm: arms)
    monkeypatch.setattr(torch.cuda, "synchronize", lambda: None)

    def features(reader, samples):
        assert reader is model
        events.append(len(samples))
        if samples != support:
            assert events[:2] == [24, "fit"] and all("reference" not in r for r in samples)
        return {r["path"]:r["frames"] for r in samples} if samples != support else {}

    def learn(reader, clips, samples):
        assert reader is model and samples == support
        events.append("fit")
        return projection

    def predict(reader, clips, batch, updates, width):
        assert width == 6 and len(batch) <= 6 and all(p is projection for p in updates.values())
        assert [r["frames"] for r in batch] == sorted(clips[r["path"]] for r in batch)
        calls.append(reader)
        return [[r["id"]] for r in batch]

    monkeypatch.setattr(study.few, "features", features)
    monkeypatch.setattr(study.few, "learn", learn)
    monkeypatch.setattr(study.few, "predict", predict)
    result = study.predict()
    assert events == [24, "fit", 199, 300]
    assert calls[:6] == [model, arms["external"], arms["compensated"], arms["external"], arms["compensated"], model]
    assert result["protocol"]["lm_weight"] == .30 and result["protocol"]["internal_weight"] == .15
    for key, samples in (("reserve",rows), ("extra",later)):
        for predictions in result[key]["predictions"].values():
            assert predictions == [[r["id"]] if r["path"] else [""] for r in samples]
    rows[0]["reference"] = "forbidden"
    with pytest.raises(ValueError, match="blinded"):
        study.decode(arms, rows, projection)


def test_batch_timing_excludes_first_and_incomplete_batches_and_rejects_nan():
    rows = queries(200)
    times = {k:[1000.] + [.1]*32 + [2000.] for k in study.ARMS}
    report = study.timing(times, rows)
    assert report["compensated"]["full_batches"] == 32
    assert report["compensated"]["median_batch_ms"] == 100.
    assert report["compensated"]["clips_per_second"] == pytest.approx(60.)
    times["external"][3] = float("nan")
    with pytest.raises(ValueError):
        study.timing(times, rows)


def test_changes_and_marker_harm_are_paired_by_session():
    labels = ["I want two", "No more", "start now", "hello"]
    before = [[x] for x in ("I want two", "more", "start now", "hello")]
    after = [[x] for x in ("I want three", "No more", "start now", "hello")]
    data = dict(raw=before, external=before, compensated=after)
    result = study.panel(labels, [17,18,19,20], data, unit="reserve")
    change = result["comparisons"]["compensated_vs_external"]
    assert change["delta_errors"] == 0 and change["changed"] == 2 and change["change_rate"] == .5
    assert change["marker_changes"] == 2 and change["new_marker_mismatch"] == change["resolved_marker_mismatch"] == 1
    assert change["exact_gained"] == change["exact_lost"] == change["sessions_hurt"] == 1
    assert "exact_sign_flip_p" in change and "speakers_hurt" not in change
    assert b"I want" not in study.session.encode(result)


def test_dev_has_no_speaker_fit_and_uses_only_the_dev_cohort(monkeypatch):
    model = object()
    variants = {name:object() for name in study.ARMS}
    frames = object()
    data = SimpleNamespace(inputs=frames, fingerprint="synthetic", groups=list(range(12)), refs=["A"]*12)
    monkeypatch.setattr(study.fusion, "visual_model", lambda: model)
    monkeypatch.setattr(study.fusion, "load_lm", lambda path: SimpleNamespace(cuda=lambda: object()))
    monkeypatch.setattr(study.fusion, "cohort", lambda m,k: data if m is model and k == "dev" else None)
    monkeypatch.setattr(study, "readers", lambda *_: variants)
    monkeypatch.setattr(study, "fit", lambda *_: pytest.fail("Unexpected speaker fit"))

    def predict(reader, inputs, width):
        assert reader in variants.values() and inputs is frames and width == 6
        return [["A"]] * 12

    monkeypatch.setattr(study.fusion.beam, "predict", predict)
    with pytest.raises(ValueError, match="Unmatched TaL"):
        study.dev()
    monkeypatch.setattr(study, "panel", lambda *_, unit: dict(
        scores={"raw":dict(errors=435, exact=5)}, speakers=12, evaluated=unit))
    report = study.dev()
    assert report["split"] == report["evaluated"] == "dev" and report["support"] == 0
    assert report["selection"] is False and report["speakers"] == 12


def test_scoring_separates_nested_subsets_and_refuses_changed_design_before_labels(tmp_path, monkeypatch):
    first, extra = queries(200), queries(300)
    labels = ["synthetic "*n for n in ([7]*34+[6]*8+[16]*106+[17]*52)]
    more = ["synthetic "*n for n in ([7]*139+[6]*24+[9]*61+[10]*76)]
    assert sum(len(r.split()) for r in labels) == 2866 and sum(len(r.split()) for r in more) == 2426
    accessed = []

    def read(path, digest):
        if digest == study.low.INDEX:
            return first
        assert digest == study.low.MANIFEST
        accessed.append("extra")
        return [dict(id=r["id"], reference=ref) for r,ref in zip(extra, more, strict=True)]

    def references(root, rows):
        accessed.append("reserve")
        return labels,list(range(42))

    def predictions(refs):
        texts = [[r] for r in refs]
        times = [0.2] * ((len(refs)+5)//6)
        return dict(predictions={k:texts for k in study.ARMS}, seconds={k:times for k in study.ARMS})

    monkeypatch.setattr(study.session, "read", read)
    monkeypatch.setattr(study.session, "split", lambda rows: ([], rows))
    monkeypatch.setattr(study.low, "extra_rows", lambda root: extra)
    monkeypatch.setattr(study.session, "reference_sets", references)
    original_compare = study.paired.compare
    monkeypatch.setattr(study.paired, "compare", lambda *args: original_compare(*args, draws=40))
    packet = dict(protocol=study.protocol(), reserve=predictions(labels), extra=predictions(more))
    path = tmp_path / "packet.json"
    for damage in [dict(protocol=dict(study.protocol(), internal_weight=.3)),
                   dict(extra=dict(packet["extra"], predictions={"raw":[]}))]:
        path.write_bytes(study.session.encode(dict(packet, **damage)))
        with pytest.raises(ValueError):
            study.score(tmp_path, tmp_path, path)
    assert not accessed
    path.write_bytes(study.session.encode(packet))
    report = study.score(tmp_path, tmp_path, path)
    assert accessed == ["reserve","extra"] and not report["selection"]
    assert report["reserve"]["short"]["clips"] == 42 and report["extra"]["short"]["words"] == 1117
    result = report["extra"]["all"]
    assert result["sessions"] == 26 and result["scores"]["compensated"]["exact"] == 300
    assert "exact_sign_flip_p" not in result["comparisons"]["compensated_vs_external"]
    assert b"synthetic" not in study.session.encode(report)
