"""Synthetic prompts and tiny dummy crops only. No benchmark files needed."""
from hashlib import sha256
import json
import struct
import tarfile

import pytest

from prime import tal_sessions as study


def distribute(total, count):
    average, more = divmod(total, count)
    return [average + 1] * more + [average] * (count - more)


def recordings():
    # Keep the source inventory and the dose denominators, invent all content.
    shared = {6: (3, 89), 7: (11, 138), 9: (15, 151), 22: (9, 125)}
    second = [(9, 131), (9, 139), (10, 139), (8, 127), (9, 131), (7, 134), (7, 164),
              (8, 153), (8, 129), (6, 128), (7, 120), (8, 115), (8, 134), (7, 122),
              (7, 132), (8, 153), (7, 151), (7, 135), (8, 149), (6, 137)]
    geometry = {2: dict(enumerate(second, 4))}
    for day, count, short, short_words, words, frames in (
        (3, 20, 15, 106, 151, 2894), (4, 20, 12, 92, 167, 2807),
        (5, 20, 18, 129, 147, 3004), (6, 22, 1, 8, 386, 4943),
    ):
        counts = distribute(short_words, short) + distribute(words - short_words, count - short)
        keys = sorted(set(range(4, 30)) - shared.keys()) if day == 6 else range(4, 24)
        geometry[day] = dict(zip(keys, zip(counts, distribute(frames, count), strict=True), strict=True))
    geometry[6].update(shared)
    geometry[1] = geometry[6]
    rows = []
    for day, data in sorted(geometry.items()):
        for k, (count, frames) in sorted(data.items()):
            suffix = "xsil" if day in (1, 6) else "sil"
            prefix = "day1_no_vid_sync" if day == 1 else f"day{day}"
            key = f"TaL1_{prefix}_{k:03}_{suffix}"
            prompt = f"unit{6 if day == 1 else day:02}{k:03}" + " word" * (count - 1)
            rows.append(dict(id=key, reference=prompt, frames=frames, sha256=sha256(key.encode()).hexdigest()))
    return rows


def test_order_balances_both_doses_and_excludes_later_repeats():
    rows = recordings()
    fit, held = study.select(rows)
    assert study.select(rows[::-1]) == (fit, held)
    for half in (fit[:12], fit[12:]):
        assert [study.number(r) for r in half if study.day(r) == 1] in ([6, 9], [7, 22])
        stats = study.summary(half)
        assert (stats["frames"], stats["words"], stats["short"]) == (1613, 96, 8)
    assert len({study.phrase(r) for r in fit + held}) == 106
    assert [sum(study.day(r) == n for r in held) for n in study.DAYS] == [20, 20, 20, 22]
    assert not {6, 7, 9, 22}.intersection(study.number(r) for r in held if study.day(r) == 6)


def test_rejects_repeated_content_normalized_prompt_overlap_and_misaligned_days():
    rows = recordings()
    fit, held = study.select(rows)
    original = held[0].copy()
    held[0]["sha256"] = fit[0]["sha256"]
    with pytest.raises(ValueError, match="take inventory"):
        study.select(rows)
    held[0].update(original)
    held[0]["reference"] = fit[0]["reference"].upper().replace(" ", "_-") + "!"
    with pytest.raises(ValueError, match="prompts"):
        study.select(rows)
    held[0].update(original)
    rows[0]["reference"] += " changed"
    with pytest.raises(ValueError, match="Unmatched"):
        study.select(rows)


def test_original_timing_uses_edited_presentation_times(tmp_path):
    def atom(kind, data):
        return struct.pack(">I4s", 8 + len(data), kind) + data

    def integers(*numbers):
        return struct.pack(">" + "I" * len(numbers), *numbers)

    def video(last_shift=1):
        # Four 60 Hz frames, displayed out of decode order after a one-tick edit.
        header = atom(b"mdhd", integers(0, 0, 0, 60, 4)) + atom(b"hdlr", bytes(8) + b"vide")
        codec = atom(b"stsd", bytes(12) + b"avc1" + bytes(24) + struct.pack(">HH", 320, 240))
        times = atom(b"stts", integers(0, 1, 4, 1)) + atom(
            b"ctts", integers(0, 4, 1, 1, 1, 2, 1, 0, 1, last_shift))
        media = atom(b"mdia", header + atom(b"minf", atom(b"stbl", codec + times)))
        edit = atom(b"edts", atom(b"elst", integers(0, 1, 4, 1)))
        return atom(b"moov", atom(b"trak", edit + media))

    path = tmp_path / "sample.mp4"
    path.write_bytes(video())
    assert study.timing(path, 2) == 4
    with pytest.raises(ValueError, match="timing"):
        study.timing(path, 1)
    path.write_bytes(video(2))
    with pytest.raises(ValueError, match="timing"):
        study.timing(path, 2)


@pytest.fixture
def packet(tmp_path, monkeypatch):
    fit, held = study.select(recordings())
    prior = {study.phrase(r) for r in held[::2]}
    tal = tmp_path / "tal"
    tal.mkdir()
    (tal / "SOURCE.txt").write_bytes(b"Synthetic credits\n")
    monkeypatch.setattr(study, "CREDIT", sha256(b"Synthetic credits\n").hexdigest())
    for i, row in enumerate(fit + held):
        payload = bytes([i]) * 7744
        row.update(frames=1, sha256=sha256(payload).hexdigest())
        (tal / (row["id"] + ".gray")).write_bytes(payload)
    monkeypatch.setattr(study, "audit", lambda public: (fit, held, prior, {}))
    rows, local, _, source, _ = study.material(tmp_path)
    for name, blob in (("INDEX", study.encode(rows)), ("SUPPORT", study.encode(rows[:24])),
                       ("ANSWERS", study.encode(local)), ("SOURCE", source)):
        monkeypatch.setattr(study, name, sha256(blob).hexdigest())
    root = tmp_path / "local"
    study.pack(tmp_path, root)
    return root


def test_archive_and_loader_have_only_support_labels(packet, tmp_path, monkeypatch):
    worker = tmp_path / "worker"
    worker.mkdir()
    with tarfile.open(packet / "tal-sessions.tar") as archive:
        assert len(archive.getnames()) == 108
        assert all("TaL1" not in key and "sealed" not in key for key in archive.getnames())
        archive.extractall(worker, filter="data")
    monkeypatch.chdir(worker)
    fit, held = study.reserve()
    assert len(fit) == 24 and all(r["reference"] for r in fit)
    assert len(held) == 82 and all("reference" not in r for r in held)
    assert b"unit03" not in (worker / "tal-sessions/index.json").read_bytes()
    extra = worker / "tal-sessions/answers.json"
    extra.write_bytes(b"{}")
    with pytest.raises(ValueError, match="unblinded"):
        study.reserve()
    extra.unlink()
    (worker / held[0]["path"]).write_bytes(b"")
    with pytest.raises(ValueError, match="Incomplete"):
        study.reserve()
    with pytest.raises(ValueError, match="new public pack"):
        study.pack(tmp_path, packet)


def test_local_scoring_rejects_reordered_or_tampered_answers(packet):
    _, held = study.split(json.loads((packet / "index.json").read_bytes()))
    with pytest.raises(ValueError, match="order"):
        study.reference_sets(packet, held[::-1])
    (packet / "sealed/manifest.json").write_text("[]")
    with pytest.raises(ValueError, match="fingerprint"):
        study.reference_sets(packet, held)


def test_score_is_aggregate_weighted_and_paired_by_session(packet):
    pytest.importorskip("torch")
    _, held = study.split(json.loads((packet / "index.json").read_bytes()))
    refs, _ = study.reference_sets(packet, held)
    before = [["", ref] for ref in refs]
    after = [[ref] for ref in refs]

    def score():
        return study.metrics(packet, dict(base=before, fit=after), keys=("base", "fit"),
                             contrasts=[("fit", "base")])

    result = score()
    assert "unit" not in json.dumps(result)
    assert (result["short"]["clips"], result["short"]["words"]) == (46, 335)
    assert result["outside_555"]["clips"] == 41
    base = result["all"]["scores"]["base"]
    assert base["wer"] == 1 and base["deletions"] == 851
    assert base["exact"] == 0 and base["exact_best3"] == 82
    change = result["all"]["comparisons"]["fit_vs_base"]
    assert change["sessions_improved"] == 4 and change["exact_sign_flip_p"] == .125
    assert change["exact_gained"] == 82 and change["delta_errors"] == -851
    before.pop()
    with pytest.raises(ValueError, match="every check"):
        score()
