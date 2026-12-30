from types import SimpleNamespace
from pathlib import Path
import json

import pytest

from prime import native_activity as activity


def test_closed_subset_is_not_counted_twice():
    rows = []
    for group,blocked in [("closed",1),("closed",1),("edges",0),("tal",0)]:
        row = dict.fromkeys(activity.FIELDS,0)
        row.update(group=group,words_present=1,weak=blocked,quiet=blocked,blocked=blocked)
        rows.append(row)
    stats=activity.summarize(rows)
    assert stats["all_edges"]["n"]==3
    assert stats["all_edges"]["retained"]==1
    assert stats["closed"]["n"]==2 and stats["tal"]["blocked"]==0


def test_signed_preview_requires_weak_token_and_quiet_pixels(monkeypatch):
    values = [0,25,0,0,0.,3.,.2,.14,2.,.6,1,1,1]
    def fixture(cmd,**kwargs):
        assert "--preview" in cmd
        env=kwargs["env"]
        assert "LIPSYNC_MODEL" not in env
        root=Path(env["LIPSYNC_BENCHMARK"])
        assert json.loads((root/"manifest.json").read_text())==[{"id":"0","reference":"hidden"}]
        return SimpleNamespace(stdout="study-reader Personal\nactivity "+json.dumps(values))
    monkeypatch.setenv("LIPSYNC_MODEL","forbidden")
    monkeypatch.setattr(activity,"run",fixture)
    def check():
        return activity.run_probe([("closed",bytes(25*7744))],"Personal",preview=True)
    assert check()[0]["blocked"]==1
    for index,bad in [(0,3),(1,24),(2,1),(7,.20),(10,0),(11,0),(12,0),(9,float("inf"))]:
        saved=values[index]
        values[index]=bad
        with pytest.raises(ValueError):
            check()
        values[index]=saved
