import json

import pytest
from prime import dashboard


def test_preview_does_not_publish_paths_or_guesses(tmp_path, monkeypatch):
    assert dashboard.preview_results(tmp_path) is None
    report = tmp_path / "mac-preview.json"
    run = dict(clips_timed=16, exhaustive=180, original=140, path="PRIVATE")
    counts = dict(current_exact=1, suggest_exact=1, current=8, suggest=8)
    data = dict(Quick=run, Personal=run, transcript="PRIVATE",
                repeat=dict(**counts, clips=13, current_found=1, suggest_found=7),
                unrelated=dict(**counts, clips=40, offers=0))
    report.write_text(json.dumps(data))
    assert dashboard.preview_results(tmp_path)["after"] == 7
    assert "PRIVATE" not in json.dumps(dashboard.preview_results(tmp_path))
    monkeypatch.setattr(dashboard, "ROOT", tmp_path)
    monkeypatch.setattr(dashboard, "report", lambda _: {"runs":[]})
    for dest in (tmp_path, tmp_path/"export"):
        dest.mkdir(exist_ok=True)
        dashboard.publish(tmp_path,dest)
        js = (dest/"training-update.js").read_text()
        assert ('"preview"' in js) == (dest == tmp_path)
        assert "PRIVATE" not in js
    for key, field, bad in [("Quick","original","private"), ("Personal","clips_timed",0),
                            ("repeat","suggest_exact",2), ("unrelated","offers",-1)]:
        old = data[key][field]
        data[key][field] = bad
        report.write_text(json.dumps(data))
        with pytest.raises(ValueError):
            dashboard.preview_results(tmp_path)
        data[key][field] = old


def test_latency_keeps_cleanup_separate_and_checks_all_candidates():
    pytest.importorskip("torch")
    from prime.quick_latency import summarize
    pair = ("exhaustive", "original")
    groups = {"example":[("expected", b"")]*2}
    lines = []
    for n, method in enumerate((*pair,*reversed(pair))):
        for i in range(2):
            ms = 200 if method == "exhaustive" else 110
            lines.append(f"study-ms {method} {i} {ms} 100")
            lines.append(json.dumps([str(i), "changed" if n==0 else "expected","expected","alternate"]))
        lines.append(f"{method} missing 0 median ms {ms}")
    result = summarize(lines,groups,pair)
    assert result["through_cleanup"]["paired_ms"] == -90
    assert result["decoder"]["paired_ms"] == 0
    assert result["cleanup_repeat_changes"] == {"exhaustive":2,"original":0}
    assert result["scores"]["exhaustive"][0]["example"]["raw"]["exact"] == 2
    with pytest.raises(ValueError):
        summarize(lines[:-1],groups,pair)
    for invalid in (["0","expected","expected","changed"], ["0","expected",""], ["1","expected","expected"]):
        changed = lines.copy()
        changed[6] = json.dumps(invalid)
        with pytest.raises(ValueError):
            summarize(changed,groups,pair)
