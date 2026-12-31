import json
from pathlib import Path
import sys
from types import SimpleNamespace

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from scripts import tal_auxiliary as aux


def prompt(root, folder, name, text):
    path = root / folder / (name + ".txt")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text + "\n2000/01/01")
    return path.with_suffix(".mp4")


def test_only_train_speakers_and_unique_prompts(tmp_path):
    prompt(tmp_path, "TaL80/01fi", "004_xaud", "Shared prompt")
    prompt(tmp_path, "TaL80/01fi", "005_sil", "Silent prompt")
    prompt(tmp_path, "TaL80/01fi", "006_aud", "Do not include!")
    prompt(tmp_path, "TaL80/01fi", "007_aud", "Keep me.")
    prompt(tmp_path, "TaL80/05ms", "008_aud", "Held out")
    prompt(tmp_path, "TaL1/day2", "003_aud", "Keep me")
    prompt(tmp_path, "TaL1/day3", "004_aud", "A second prompt.")
    prompt(tmp_path, "TaL1/day4", "005_aud", "A third.")
    select = list(aux.select(tmp_path, ["01fi", "TaL1"], {"donotinclude"}))
    assert len(select) == 3
    assert {aux.normalized(t) for _, t, _ in select} == {"keepme", "asecondprompt", "athird"}
    assert not any("05ms" in key for key, _, _ in select)


def test_metadata_then_only_specific_video_paths(tmp_path, monkeypatch):
    calls = []
    monkeypatch.setattr(aux.subprocess, "run", lambda cmd, **kwargs: calls.append((cmd, kwargs)))
    cache = tmp_path / "cache"
    aux.sync(cache, ["01fi"])
    aux.sync(cache, ["01fi"], [cache / "TaL80/01fi/051_aud.mp4"])
    assert len(calls) == 2
    assert "--include=/01fi/" in calls[0][0] and "--include=*_aud.txt" in calls[0][0]
    assert "--exclude=*" in calls[0][0]
    assert calls[1][1]["input"] == "01fi/051_aud.mp4\n"
    assert "--files-from=-" in calls[1][0]


def test_dedup_pixels_and_mark_voiced(tmp_path, monkeypatch):
    for i in range(5):
        prompt(tmp_path, "TaL80/01fi", f"00{i}_aud", f"Speech {i}")
    def fake(path):
        i = int(path.stem[2])
        return f"Speech {i}", bytes([i//2]) * 7744 * 25, None
    monkeypatch.setitem(sys.modules, "tal_scale", SimpleNamespace(encode=fake, CREDIT="TaL"))
    out = tmp_path / "output"
    seen = {aux.sha256(bytes(7744 * 25)).hexdigest()}
    aux.prepare(tmp_path, out, ["01fi"], set(), seen, 5, 2, True)
    rows = json.loads((out / "manifest.json").read_text())
    assert len(rows) == 2
    assert len(list(out.glob("*.gray"))) == 2
    assert all(r["mode"] == "voiced" for r in json.loads((out / "inventory.json").read_text()))
    assert json.loads((out / "by_speaker.json").read_text()) == {"01fi": 2}


def test_incomplete_exclusion_set_is_rejected(tmp_path):
    (tmp_path / "inventory.json").write_text("[]")
    with pytest.raises(ValueError):
        aux.restrictions(tmp_path, [])


def test_continue_after_verified_first_tranche(tmp_path, monkeypatch):
    monkeypatch.setitem(sys.modules, "tal_scale", SimpleNamespace(
        encode=lambda path: ("Clip 5000", b"new", None), CREDIT="TaL"))
    rows = [(f"TaL80_01fi_{i}_aud", f"Clip {i}", tmp_path/f"{i}.mp4") for i in range(5001)]
    monkeypatch.setattr(aux, "select", lambda *_: rows)
    previous = tmp_path/"prior"
    previous.mkdir()
    source = previous/"manifest.json"
    source.write_text("[]")
    with pytest.raises(ValueError, match="first 5000"):
        aux.prepare(tmp_path, tmp_path/"out", ["01fi","02fi"], set(), set(), 3, 2, True, previous)
    source.write_text(json.dumps([dict(id=k,reference=t) for k,t,_ in rows[:5000]]))
    real_read = Path.read_bytes
    monkeypatch.setattr(Path, "read_bytes", lambda path: b"original" if path.suffix==".gray" else real_read(path))
    aux.prepare(tmp_path, tmp_path/"out", ["01fi","02fi"], set(), set(), 3, 2, True, previous)
    assert json.loads((tmp_path/"out/manifest.json").read_text()) == [dict(id=rows[-1][0],reference="Clip 5000")]
