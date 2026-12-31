"""Tiny fabricated clips, logits and decisions. No recognizer or real phone data."""
import copy
from hashlib import sha256
import json
from types import SimpleNamespace

import numpy as np
import pytest

from prime import span_benchmark as trial


@pytest.fixture
def corpus(tmp_path,monkeypatch):
    root = tmp_path / "source"
    root.mkdir()
    (root/"SOURCE.txt").write_bytes(b"synthetic")
    monkeypatch.setattr(trial,"NOTICE",sha256(b"synthetic").hexdigest())
    monkeypatch.setattr(trial,"SIZES",((8,4),))
    monkeypatch.setattr(trial,"COUNTS",dict(repeats=4,removed=4,sparse_repeats=2,
                                            unsaved=2,cross_topic=4,hard_six=4))
    labels, inventory = {}, {}

    def clip(i,j):
        key = f"liptype_p01_v{('07','10')[i%2]}_ph{i:02d}_{j:010d}"
        blob = bytes([i*2+j])*7744*32
        (root/(key+".gray")).write_bytes(blob)
        inventory[key] = dict(frames=32, sha256=sha256(blob).hexdigest())
        labels[key] = f"private phrase sample {chr(97+i)} saved"
        return key

    saved = [clip(i,0) for i in range(8)]
    sparse = trial.repeat.sparse(saved)
    others = [i for i in range(8) if i not in sparse]
    queries = [clip(i,1) for i in (*sparse,*others[:2])]
    monkeypatch.setattr(trial.phone, "phone", lambda p,split: (labels, inventory, {1:(saved,queries)})
                        if p == root and split == "dev" else pytest.fail("Requested a held split"))
    packets, answers, _, _ = trial.layout(root)
    monkeypatch.setattr(trial,"INDEX",sha256(trial.encode(packets)).hexdigest())
    return root, packets, answers


def test_prepare_hides_prompt_identity_and_detects_unexpected_or_changed_files(corpus,tmp_path):
    root, packets, _ = corpus
    stage = tmp_path/"stage"
    trial.prepare(root,stage)
    assert trial.load_stage(stage) == packets
    raw = (stage/"index.json").read_bytes()
    assert b"liptype_" not in raw and b"target" not in raw
    assert all(set(r) == {"frames","sha256","file"} for r in packets[0]["queries"])
    assert len(list(stage.glob("*.gray"))) == 12
    with pytest.raises(ValueError):
        trial.prepare(root,stage)
    extra = stage/"manifest.json"
    extra.write_text("unblinded")
    with pytest.raises(ValueError,match="Unexpected files"):
        trial.load_stage(stage)
    extra.unlink()
    (stage/"0001.gray").write_bytes(b"changed")
    with pytest.raises(ValueError,match="Changed development"):
        trial.load_stage(stage)
    (stage/"index.json").write_bytes(raw.replace(b'"queries"',b'"reference"'))
    with pytest.raises(ValueError,match="index"):
        trial.load_stage(stage)


def span(veto=False):
    return dict(status="aligned", blocks=1, changed_saved_words=1, draft_only_words=0,
                weakest_word=-3. if veto else 2., weakest_reversion=1., weakest_visual=.1,
                rotated_visual=-.1, rotated=False, corroborated=not veto, tenfold_word_veto=veto,
                tenfold_reversion_veto=False, tenfold_veto=veto)


def synthetic_predictions(group,answers):
    results = []
    for target, _ in answers:
        order = list(dict.fromkeys([target,*group["sparse"],*range(8)]))
        entries = [trial.gate.Evidence(text=row["phrase"], sim=.98-order.index(i)*.1, ratio=.9,
                   support=False, agrees=True, anchors=False, length=5, gap=1., cost=2., avg=2.,
                   fragile=False, duration=32) for i,row in enumerate(group["saved"])]
        choices = trial.cases(entries, ["some invented draft for testing"], group)
        details = {str(i):span(veto=True) for i in trial.candidates(choices)}
        results.append(dict(choices=choices, evidence=details, raw=[4]*8))
    return [results]


def test_local_scoring_blindly_selects_removals_and_separates_correct_losses(corpus,tmp_path):
    root, packets, answers = corpus
    predictions = synthetic_predictions(packets[0], answers[0])
    design = dict(test_recipe=True)
    path = tmp_path/"predictions.json"
    path.write_bytes(trial.encode(dict(protocol=design,predictions=predictions)))
    score = trial.score(root,path,design)
    assert score["sparse_hits_lost"] == score["any_sparse_wrong_stopped"] == 2
    assert score["panels"]["unsaved"]["any_hits_lost"] == 0
    assert score["panels"]["removed"]["current_wrong"] == 4
    assert score["panels"]["hard_six"]["any_wrong_stopped"] == 4
    assert score["panels"]["repeats"]["current_hits"] == 4
    assert b"private phrase" not in trial.encode(score)
    with pytest.raises(ValueError,match="recipe"):
        trial.score(root,path,dict(test_recipe=False))
    with pytest.raises(ValueError):
        trial.evaluate(packets,answers,[predictions[0][:-1]])
    broken = copy.deepcopy(predictions)
    q = broken[0][0]
    first = answers[0][0][0]
    q["choices"]["removed"][first][0] = first
    with pytest.raises(ValueError,match="omitted"):
        trial.evaluate(packets,answers,broken)
    predictions[0][0]["evidence"].clear()
    with pytest.raises(ValueError,match="Missing candidate"):
        trial.evaluate(packets,answers,predictions)


def test_manual_only_signal_never_changes_the_draft_or_counts_an_existing_offer():
    labels = ["a b c d e", "a b x y z"]
    result = dict(raw=[3,2],evidence={"0":span()})
    counts = trial.Counter()
    trial.record(counts,result,[0,False,False,True],labels,0,True)
    assert counts["opportunity"] == counts["new_hits"] == 1 and counts["rotated_hits"] == 0
    assert counts["current_hits"] == 0 and counts["any_errors"] == counts["raw_errors"] == 3
    trial.record(counts,result,[0,False,True,True],labels,0,True)
    assert counts["manual_hits"] == counts["new_hits"] == counts["opportunity"] == 1
    trial.record(counts,result,[0,False,False,True],labels,1,False)
    assert counts["new_wrong"] == 1 and counts["current_wrong"] == 0
    result["evidence"]["0"] = dict(status="unalignable")
    trial.record(counts,result,[0,False,False,True],labels,1,False)
    assert counts["unsupported"] == counts["new_wrong"] == 1


@pytest.mark.parametrize("invalid", [
    dict(tenfold_word_veto=True), dict(weakest_word=float("nan")), dict(weakest_visual=4.),
    dict(rotated=True), dict(corroborated=False), dict(status="ctc_only"), dict(text="forbidden")
])
def test_inconsistent_or_leaking_evidence_fails(invalid):
    trial.validate_span(span())
    with pytest.raises(ValueError):
        trial.validate_span(dict(span(),**invalid))


def test_numerical_worker_glue_uses_only_captured_states(corpus,monkeypatch):
    """Pass synthetic observations through the worker and independent scorer."""
    torch = pytest.importorskip("torch")
    root, packets, answers = corpus
    group = packets[0]
    original = torch.get_num_threads()
    torch.set_num_threads(1)
    try:
        vocab = ["<blank>", "<unk>", *(f"▁{i}" for i in range(2,18)), "<eos>"]
        texts = {r["phrase"]:[2,3,4,5+i,13] for i,r in enumerate(group["saved"])}
        texts["synthetic top"] = [2,3,14,15,13]
        model = SimpleNamespace(tokens=vocab,labels=lambda t:torch.tensor(texts[t]))
        signals = np.random.default_rng(11).normal(size=(24,12))
        signature = torch.tensor(signals/np.linalg.norm(signals,axis=1,keepdims=True),dtype=torch.float32)

        def observation(i):
            logits = torch.full((32,len(vocab)),-10.)
            logits[:,0] = 0.
            for t,symbol in zip((1,8,14,21,27),texts[group["saved"][i]["phrase"]]):
                logits[t,symbol] = 12.
            return SimpleNamespace(logits=logits,signature=signature,paths=["synthetic top"])

        fake = [observation(i) for i in range(8)]
        monkeypatch.setattr(trial,"observations",lambda *_:(fake,[observation(i) for i,_ in answers[0]]))
        monkeypatch.setattr(trial.phone,"distances",lambda *args:[
            [.95 if j==i else .15 for j in range(8)] for i,_ in answers[0]])
        predictions = trial.predict_group(model,root,group,None)
        assert all(r["evidence"][str(i)]["status"]=="aligned" for r,(i,_) in zip(predictions,answers[0]))
        assert b"synthetic" not in trial.encode(predictions) and b"private" not in trial.encode(predictions)
        stats = trial.evaluate(packets,answers,[json.loads(trial.encode(predictions))])
        assert stats["panels"]["repeats"]["current_exact"] == 4
        assert stats["panels"]["unsaved"]["current_wrong"] == 0
    finally:
        torch.set_num_threads(original)


def test_read_batch_keeps_the_existing_encoder_and_observes_one_rerank():
    ctc = SimpleNamespace(ctc_lo=lambda encoded:encoded+" logits")
    video = SimpleNamespace(ctc=ctc,encoder=object(),proj_encoder=object(),decoder=object(),blank=0,eos=9,sos=9)
    model = SimpleNamespace(video=video,tokens=[])
    inputs = [(object(),None)]

    def fake_predict(proxy,batches,width):
        assert proxy.video.encoder is video.encoder and proxy.video.decoder is video.decoder
        assert width==6 and batches==[(inputs,[])]
        assert proxy.video.ctc.ctc_lo("states") == "states logits"
        return [["draft"]]

    assert trial.read_batch(model,inputs,SimpleNamespace(predict=fake_predict)) == ([["draft"]],"states","states logits")
    assert model.video.ctc is ctc
    with pytest.raises(ValueError,match="CTC rerank"):
        trial.read_batch(model,inputs,SimpleNamespace(predict=lambda *_:[["draft"]]))
