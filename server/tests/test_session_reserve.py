import json
from pathlib import Path
import struct
import tarfile
import zipfile
import zlib

import pytest

from prime import session_reserve as reserve


def test_support_order_is_nested_balanced_and_independent_of_input_order():
    groups = {}
    for i, session in enumerate(reserve.FIT):
        groups[session] = [dict(id=f"train_{50 * (session-1) + n:05}", words=lengths[i],
                                session=session, reference=f"sample {n} {session}")
                           for n, lengths in enumerate(reserve.LENGTHS)]
    rows = reserve.choose(groups)
    assert rows == reserve.choose({n: g[::-1] for n, g in groups.items()})
    assert len({r["id"] for r in rows}) == 24
    for i in range(0, 24, 4):
        batch = rows[i:i+4]
        assert tuple(r["session"] for r in batch) == reserve.FIT
        assert sum(r["words"] for r in batch) == 27
        assert all(5 <= r["words"] <= 8 for r in batch)
    groups[137] = []
    with pytest.raises(ValueError, match="support"):
        reserve.choose(groups)


@pytest.mark.parametrize("case", ["other-mode", "earlier-eval", "public-training", "same-take"])
def test_leakage_checks_include_normalized_phrases_and_both_modes(case):
    train = {f"train_{i*50:05}": dict(id=f"train_{i*50:05}", reference=f"old {i}", session=i+1)
             for i in range(28)}
    test = {f"test_{i:05}": dict(id=f"test_{i:05}", session=1 + i//50, reference=f"example {i}")
            for i in range(1000)}
    prior = {k: reserve.normalized(r["reference"]) for k, r in train.items()}
    release = {("silent", "eval"): test, ("voiced", "eval"): test.copy(),
               ("silent", "train"): train, ("voiced", "train"): train.copy()}
    alias = "EX_ample-8,00!"
    seen = set(prior.values())
    if case == "other-mode":
        release["voiced", "train"]["train_00000"] = dict(reference=alias)
    elif case == "earlier-eval":
        test["test_00000"]["reference"] = alias
    elif case == "public-training":
        seen.add(reserve.normalized(alias))
    else:
        prior["test_00800"] = reserve.normalized(test["test_00800"]["reference"])
    with pytest.raises(ValueError, match="exposure"):
        reserve.select(release, prior, seen)


def test_cues_give_vision_no_text_and_clamp_only_one_frame():
    row = dict(id="test_00800", reference="withheld", start=1., end=2.03)
    assert reserve.cues([row], 2.) == [dict(id=row["id"], start=1., end=2.)]
    with pytest.raises(ValueError, match="outside"):
        reserve.cues([dict(row, end=2.034)], 2.)


@pytest.mark.parametrize("status,span", [(200, "2-4"), (206, "1-3"), (206, "2-5")])
def test_range_reader_rejects_full_or_wrong_response(monkeypatch, status, span):
    uid, total = next(iter(reserve.ARCHIVES.items()))

    def respond(args, **kwargs):
        assert args[args.index("--max-filesize") + 1] == "3"
        Path(args[args.index("--dump-header") + 1]).write_text(
            f"HTTP/2 {status}\r\ncontent-range: bytes {span}/{total}\r\n\r\n")
        Path(args[args.index("-o") + 1]).write_bytes(b"abc")

    monkeypatch.setattr(reserve.subprocess, "run", respond)
    with pytest.raises(ValueError, match="HTTP range"):
        reserve.fetch(uid, 2, 3)


def test_zip_member_requires_matching_path_and_crc(monkeypatch):
    name = "SoniSpeech_silent_eval/session_017/video.mp4"
    info = zipfile.ZipInfo(name)
    info.header_offset, info.file_size, info.compress_size = 10, 3, 3
    info.CRC = zlib.crc32(b"abc")
    prefix = b"PK\x03\x04" + bytes(10) + struct.pack("<IIIHH", info.CRC, 3, 3, len(name), 28)
    data = prefix + name.encode() + bytes(28) + b"abc"
    monkeypatch.setattr(reserve, "fetch", lambda *a: data)
    assert reserve.member(None, info) == b"abc"
    for bad in (data.replace(b"silent", b"voiced"), data[:-1] + b"z"):
        monkeypatch.setattr(reserve, "fetch", lambda *a: bad)
        with pytest.raises(ValueError, match="ZIP"):
            reserve.member(None, info)


def test_archive_keeps_failed_checks_and_excludes_held_text_and_other_files(tmp_path):
    fit = [dict(id="train_00000", session=1, reference="enrollment")]
    held = [dict(id=f"test_{i:05}", session=17, reference="withheld") for i in (800, 801)]
    rows = fit + held
    reports = [dict(id=r["id"], smoothed=5, native=5) for r in rows[:2]]
    reports.append(dict(id=rows[2]["id"], error="tracking"))
    folder = tmp_path / "smoothed"
    folder.mkdir()
    for i, r in enumerate(rows[:2]):
        (folder / (r["id"] + ".gray")).write_bytes(bytes([i]) * 7744 * 5)
    (folder / "unselected.gray").write_bytes(b"not selected")
    (tmp_path / "tracking").mkdir()
    (tmp_path / "tracking/sample.json").write_bytes(reserve.encode(reports))
    (tmp_path / "tracking/fit.json").write_bytes(reserve.encode(reports[:1]))
    reserve.pack(tmp_path, {"fit": fit}, fit, [], set(), True)
    with tarfile.open(tmp_path / "support.tar") as archive:
        assert set(archive.getnames()) == {"reserve/index.json", "reserve/SOURCE.txt",
                                           "reserve/train_00000.gray"}
    assert not (tmp_path / "index.json").exists()
    for build in (True, False):
        reserve.pack(tmp_path, {"sample": rows}, fit, held, set(), build)
    index = json.loads((tmp_path / "index.json").read_bytes())
    assert index[0]["reference"] == "enrollment"
    assert all("reference" not in r for r in index[1:])
    assert index[-1]["path"] is None and index[-1]["frames"] == 0
    with tarfile.open(tmp_path / "reserve.tar") as archive:
        assert set(archive.getnames()) == {"reserve/index.json", "reserve/SOURCE.txt",
                                           "reserve/train_00000.gray", "reserve/test_00800.gray"}
        assert b"withheld" not in archive.extractfile("reserve/index.json").read()
    with pytest.raises(ValueError, match="Repeated"):
        reserve.index_rows(tmp_path, fit, held, reports, {index[0]["sha256"]})
    with pytest.raises(ValueError, match="Missing or repeated"):
        reserve.index_rows(tmp_path, fit, held, reports[:-1], set())
    with pytest.raises(ValueError, match="Missing support"):
        reserve.index_rows(tmp_path, fit, held, [dict(reports[0], error="tracking"), *reports[1:]], set())
    (folder / "test_00800.gray").write_bytes(bytes(5 * 7744))
    with pytest.raises(ValueError, match="Repeated"):
        reserve.index_rows(tmp_path, fit, held, reports, set())
