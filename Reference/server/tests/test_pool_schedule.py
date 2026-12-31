import json
import pytest

from prime.pool_schedule import validate_sources
from prime.liptype_score import cohort


def test_rejects_reused_prompt_speaker_or_video(tmp_path):
    offset = 0
    for folder, count, speakers in (("test",101,12),("dev",97,12),("train",555,58)):
        root = tmp_path/folder
        root.mkdir()
        rows=[]
        for i in range(count):
            name=f"TaL80_{offset+i%speakers:02}fi_{i:03}_sil"
            rows.append(dict(id=name,reference=f"{folder} {i}"))
            (root/(name+".gray")).write_text(name)
        (root/"manifest.json").write_text(json.dumps(rows))
        offset += speakers
    aux = tmp_path/"auxiliary"
    aux.mkdir()
    def check(name,text,data):
        (aux/(name+".gray")).write_text(data)
        (aux/"manifest.json").write_text(json.dumps([dict(id=name,reference=text)]))
        validate_sources(tmp_path/"train",aux)
    check("train_3456","silent example","original")
    check("TaL80_24fi_008_aud","voiced example","original")
    with pytest.raises(ValueError,match="excluded speaker"):
        check("TaL80_22fi_008_aud","voiced example","original")
    with pytest.raises(ValueError,match="reference"):
        check("train_10","Test, 1!","original")
    with pytest.raises(ValueError,match="Duplicate recording"):
        check("train_10","silent example","TaL80_00fi_000_sil")


def test_liptype_scoring_requires_all_rows_including_tracking_failures(tmp_path):
    rows = [dict(id=f"liptype_p01_v10_ph00_{i:010x}",reference="test") for i in range(867)]
    (tmp_path/"manifest.json").write_text(json.dumps(rows))
    (tmp_path/"valid.json").write_text(json.dumps(rows[:1]))
    (tmp_path/(rows[0]["id"]+".gray")).touch()
    refs, tracked = cohort(tmp_path)
    assert len(refs)==867 and len(tracked)==1
    (tmp_path/"manifest.json").write_text(json.dumps(rows[:1]))
    with pytest.raises(ValueError):
        cohort(tmp_path)


def test_selection_uses_same_beam_and_requires_complete_trials(tmp_path):
    from prime.pooled_gate import select, TRIALS, SPLIT
    for key, errors in zip(TRIALS,[470,446,452,455]):
        scores = [dict(epoch=i, dataset_sha256=SPLIT, complete=True, words=761,
                       word_errors=500-i,teacher_forced_joint_loss=2.0) for i in range(6)]
        (tmp_path/f"{key}.ctc").write_text("\n".join(map(json.dumps, scores)))
        base = dict(errors=681, model="stock", digest=SPLIT, width=6, words=761)
        trial = dict(base, model="trial", errors=errors, exact=5)
        (tmp_path/f"{key}.beam").write_text(json.dumps(base)+"\n"+json.dumps(trial))
    assert select(tmp_path)["key"]=="shifted"
    (tmp_path/"control.ctc").write_text("")
    with pytest.raises(ValueError):
        select(tmp_path)


def test_prime_receipt_handles_terminal_line_break(tmp_path):
    from prime.dashboard import evaluation_url
    f = tmp_path/"one.push"
    address = "https://app.primeintellect.ai/dashboard/evaluations/example"
    for space in (" ", " \n"):
        f.write_text("View results:"+space+address+"\n")
        assert evaluation_url(f)==address


def test_dashboard_tracks_current_teacher_and_limits_published_data(tmp_path):
    from prime.dashboard import report
    (tmp_path/"runs.txt").write_text("multipaired 5 Matched teacher\n")
    events = [dict(event="ready", pairs=554, kept_tokens=5100, train_tokens=6204, secret="hidden"),
              dict(event="train", epoch=1, token_kl=.025, label="hidden")]
    (tmp_path/"multipaired.jsonl").write_text("\n".join(map(json.dumps,events)))
    current = report(tmp_path)
    assert current["state"]=="running" and "hidden" not in json.dumps(current)
    assert current["runs"][0]["events"][0]["pairs"]==554
    assert current["pooled"]["development"]==[]


def test_transfer_uses_predeclared_pass_and_exact_floor(tmp_path):
    from prime.transfer_gate import TRANSFER, SPLIT, PUBLIC_PRIOR, shortlist
    models = dict(prior=dict(sha256=PUBLIC_PRIOR, errors=435, exact=5),
                  **{"continue": dict(errors=440)})
    report = dict(dataset_sha256=SPLIT, beam=6, speakers=12, models=models)
    for name in TRANSFER:
        if name in ("paired", "selfview"):
            models[name] = dict(epoch=5, words=761, clips=97, errors=430,
                                exact=3, sha256="a" * 64)
            continue
        scores = [dict(epoch=i, dataset_sha256=SPLIT, complete=True, words=761,
                       word_errors=510-i,teacher_forced_joint_loss=2.) for i in range(6)]
        (tmp_path/f"{name}.ctc").write_text("\n".join(map(json.dumps, scores)))
        base = dict(errors=681, model="stock", digest=SPLIT, width=6, words=761)
        trial = dict(base, model="trial", errors=435, exact=8)
        (tmp_path/f"{name}.beam").write_text(json.dumps(base)+"\n"+json.dumps(trial))
    def choose():
        (tmp_path/"paired-report.json").write_text(json.dumps(report))
        return shortlist(tmp_path)
    assert choose() is None
    models["paired"]["exact"] = 5
    assert choose()["key"] == "paired"
    models["continue"]["errors"] = 428
    assert choose() is None
    models["paired"]["epoch"] = 1
    with pytest.raises(ValueError):
        choose()


def test_dashboard_requires_verified_transfer_and_complete_paired_tests(tmp_path):
    from prime.dashboard import pooled
    base = tmp_path / "pooled"
    base.mkdir()
    night = tmp_path / "night"
    night.mkdir()
    runs = [dict(key="multivoiced", name="Mixed"), dict(key="multivaried", name="Varied")]
    (base / "selected.json").write_text(json.dumps(dict(key="voiced", epoch=4)))
    candidate = dict(key="varied", epoch=4, path="varied/epoch-004.pt")
    (night / "transfer-selection.json").write_text(json.dumps(dict(winner=candidate)))
    stock = dict(model="stock", clips=101, words=812, exact=0, errors=765, width=6,
                 digest="6d1d9fbea187fc454ec7580862337a984485d0828e6571f0ba434b08dbd2b4eb")
    trial = dict(stock, model="trial", errors=555, transcript="hidden")
    (night / "transfer-tal.jsonl").write_text(json.dumps(stock)+"\n"+json.dumps(trial))
    lip = dict(checkpoint=candidate["path"], people=10, tracked=dict(clips=866),
               all=dict(clips=867, words=4877, errors=3401, exact=110, transcript="hidden"))
    external = night / "transfer-liptype.jsonl"
    external.write_text(json.dumps(lip))
    assert pooled(tmp_path, runs)["transferPending"]
    (night / "closed").touch()
    result = pooled(tmp_path, runs)
    assert result["test"][0]["errors"] == 555 and result["external"][0]["errors"] == 3401
    assert not result["transferPending"] and "hidden" not in json.dumps(result)
    lip["all"]["clips"] = 866
    external.write_text(json.dumps(lip))
    assert pooled(tmp_path, runs)["test"] == []
