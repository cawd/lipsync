import json
import sqlite3

import pytest

from mac_learn import status
from progress import PAGE, publish, snapshot


@pytest.fixture(autouse=True)
def isolated_cleanup_results(tmp_path, monkeypatch):
    monkeypatch.setattr("progress.CLEANUP_RESULTS", tmp_path / "cleanup-results.json")


def test_local_report_tracks_worker_without_exporting_samples(tmp_path):
    folder = tmp_path / 'parker'
    folder.mkdir()
    (folder / '03.clip').write_bytes(b'private calibration phrase')
    with sqlite3.connect(folder / 'corrections.sqlite3') as db:
        db.execute('CREATE TABLE feedback(kind, phrase, frames)')
        db.executemany('INSERT INTO feedback VALUES (?, ?, ?)', [
            ('corrected', 'private correction', b'private video'),
            ('confirmed', 'private confirmation', b'private frames'),
            ('corrected', 'text only', None)])
    publish(tmp_path)
    status(tmp_path, 'learning', 'Pass 2 of 4')
    assert snapshot(tmp_path)['phase'] == ('2', '4')
    assert '"phase":["2","4"]' in (tmp_path / PAGE).read_text()
    result = dict(words=38, stock=6, active=2, candidate=5, selected='previous')
    status(tmp_path, 'ready', 'private note', result)
    current = snapshot(tmp_path)
    assert current['counts'] == dict(calibration=1, confirmed=1, corrected=1)
    assert current['run'] == result and current['study'] is None
    for name in (PAGE, 'progress-update.js'):
        f = tmp_path / name
        assert 'private' not in f.read_text() and '"active":2' in f.read_text()
        assert f.stat().st_mode & 0o077 == 0


def test_old_scores_and_reporting_failure_do_not_affect_training(tmp_path):
    publish(tmp_path)
    (tmp_path / 'projection.bin').write_bytes(b'new')
    study = tmp_path / 'lighting-scores.json'
    study.write_text(json.dumps({'projection': 'older'}))
    assert not snapshot(tmp_path)['study']['current']
    study.write_text('{')
    assert status(tmp_path, 'learning', 'Checking results')['state'] == 'learning'
    assert json.loads((tmp_path / 'status.json').read_bytes())['state'] == 'learning'


def evaluation():
    model = dict(errors=8, exact=2, cleanErrors=7, cleanExact=3, helped=2, hurt=1)
    return dict(state="running", updated="2026-12-25T19:13:22Z", target=5000,
                etaSeconds=6400, groups=[
                    dict(name="WildVSR", clips=10, words=140, base=model.copy(),
                         personal=dict(model, errors=6, exact=4)),
                    dict(name="TaL", clips=10, words=100, base=model.copy(),
                         personal=dict(model, errors=9, exact=1))])


def test_benchmark_includes_only_aggregate_counters(tmp_path):
    run = evaluation()
    group = run["groups"][0]
    group["id"] = "private clip"
    group["base"]["beams"] = ["private transcript"]
    run["statusMessage"] = "private note"
    (tmp_path / "eval5k.json").write_text(json.dumps(run))
    publish(tmp_path)
    current = snapshot(tmp_path)["evaluation"]
    assert current["etaSeconds"] == 6400 and current["state"] == "running"
    assert sum(g["clips"] for g in current["groups"]) == 20
    assert current["groups"][0]["personal"]["exact"] == 4
    assert current["groups"][1]["base"]["helped"] == 2
    for name in (PAGE, "progress-update.js"):
        result = (tmp_path / name).read_text()
        assert "private" not in result
        assert '"etaSeconds":6400' in result and '"cleanExact":3' in result


def test_benchmark_estimate_only_for_running_and_no_false_completion(tmp_path):
    run = evaluation()
    path = tmp_path / "eval5k.json"
    assert snapshot(tmp_path)["evaluation"] is None
    for stage in ("preparing", "paused", "failed", "complete"):
        run["state"] = stage
        path.write_text(json.dumps(run))
        result = snapshot(tmp_path)["evaluation"]
        if stage == "complete":
            assert result == {"state": "unavailable"}
        else:
            assert result["state"] == stage and result["etaSeconds"] is None
    run["target"] = 20
    path.write_text(json.dumps(run))
    assert snapshot(tmp_path)["evaluation"]["state"] == "complete"


def test_missing_or_bad_benchmark_does_not_block_training_report(tmp_path):
    bad_group = evaluation()["groups"][0]
    bad_group["personal"]["cleanExact"] = bad_group["clips"] + 1
    for raw in ["invalid", "{}", json.dumps(dict(evaluation(), groups=[bad_group])),
                json.dumps(dict(evaluation(), groups=evaluation()["groups"] * 2))]:
        (tmp_path / "eval5k.json").write_text(raw)
        publish(tmp_path)
        assert snapshot(tmp_path)["evaluation"] == {"state": "unavailable"}
        assert '"study":null' in (tmp_path / PAGE).read_text()


def test_offline_trials_compare_only_rescored_clips_and_filter_fields(tmp_path):
    path = tmp_path / "cleanup-results.json"
    (tmp_path / "eval5k.json").write_text(json.dumps(evaluation()))
    assert snapshot(tmp_path)["evaluation"]["trials"] is None

    complete = dict(clips=10, wins=2, losses=1, before=7, after=6, text="private")
    partial = dict(clips=3, wins=1, losses=0, before=4, after=2)
    report = dict(scored=13, results={
        "wild": {"smol": complete, "masked": dict(complete, wins=0, losses=2, after=10)},
        "tal": {"smol": partial, "masked": partial},
    })
    path.write_text(json.dumps(report))
    publish(tmp_path)
    trial = snapshot(tmp_path)["evaluation"]["trials"]
    assert trial == dict(scored=13, rows=[
        dict(name="SmolLM2", wins=3, losses=1, delta=-3),
        dict(name="BERT Mini", wins=1, losses=2, delta=1),
    ])
    for name in (PAGE, "progress-update.js"):
        result = (tmp_path / name).read_text()
        assert "private" not in result and '"delta":-3' in result


def test_unavailable_or_inconsistent_offline_trials_leave_primary_scores_intact(tmp_path):
    path = tmp_path / "cleanup-results.json"
    (tmp_path / "eval5k.json").write_text(json.dumps(evaluation()))
    score = dict(clips=10, wins=0, losses=0, before=7, after=7)
    for raw in ["{", '{"scored":0,"results":{}}', *[
        json.dumps(dict(scored=10, results={"wild": {"smol": score, "masked": altered}}))
        for altered in [dict(score, clips=9), dict(score, wins=11), dict(score, before=6),
                        dict(score, after="private"), dict(score, losses=-1)]
    ]]:
        path.write_text(raw)
        current = snapshot(tmp_path)["evaluation"]
        assert current["trials"] is None
        assert current["groups"][0]["personal"]["cleanErrors"] == 7


def test_same_speaker_scores_must_match_primary_recordings(tmp_path):
    run = evaluation()
    group = run["groups"][0]
    group.update(name="SoniSpeech",clips=650,words=8000)
    group["personal"]["best3"] = 5
    (tmp_path / "eval5k.json").write_text(json.dumps(run))
    report = dict(pairs=650,words=8000,stock=8,stockExact=2,adapted=5,adaptedExact=4)
    path = tmp_path / "soni-followup-results.json"
    path.write_text(json.dumps(dict(report, text="hidden")))
    current = snapshot(tmp_path)["evaluation"]
    assert current["sameSpeaker"] == report and current["groups"][0]["personal"]["best3"] == 5
    for field in ("pairs","words","stock","stockExact","adaptedExact"):
        path.write_text(json.dumps(dict(report, **{field:9999})))
        assert snapshot(tmp_path)["evaluation"]["sameSpeaker"] is None
