"""Public training pack. Artificial ZIP envelopes and PTS records only."""
from fractions import Fraction
from hashlib import sha256
import io
import json
from pathlib import Path
import struct
from types import SimpleNamespace
import zlib

import pytest

from prime import conversation_pack as pack


def session(n, count=4):
    rows = {pack.key(n, i): dict(start=i, end=i+.8, transcript=f"Sample sentence number {n} {i}")
            for i in range(50)}
    data = b"\0\0\0\0ftyp" + bytes([n]) * 100
    labels = pack.encode(rows)
    plan = dict(session=n, uid="a"*36, total=100_000, offset=1234,
                video_bytes=len(data), crc32=zlib.crc32(data), json_bytes=len(labels),
                json_crc32=zlib.crc32(labels), json_sha256=sha256(labels).hexdigest(),
                picks=[pack.cue(i, r) for i, r in enumerate(rows.values())][:count])

    def member(name, payload):
        return (b"PK\x03\x04" + bytes(10) +
                struct.pack("<IIIHH", zlib.crc32(payload), len(payload), len(payload), len(name), 28) +
                name + bytes(28) + payload)
    movie, transcript = pack.filenames(plan)
    return plan, rows, member(movie, data) + member(transcript, labels)


def test_transcript_only_exclusions_distinguish_archive_roles():
    item = dict(transcript="Our five short words today!")
    assert pack.exclusion("train_01446", item, False, False, set()) == "eval_match"
    assert pack.exclusion("train_00001", item, True, False, set()) == "partly_used_session"
    assert pack.exclusion("train_00001", item, False, True, set()) == "support_session"
    seen = {pack.normalize("our_Five-short,words TODAY")}
    assert pack.exclusion("train_00001", item, False, False, seen) == "prior_text"
    assert pack.exclusion("train_00001", item, False, False, set()) is None
    assert pack.exclusion("train_07000", item, False, False, set()) == "late_session"
    assert pack.exclusion("train_00001", dict(transcript="too short"), False, False, set()) == "length"
    assert pack.exclusion("train_00001", dict(transcript="this has five words 1"), False, False, set()) == "alphabet"


def test_plan_budget_is_per_named_session_and_fail_closed(tmp_path):
    records = [session(n)[0] for n in (1, 2, 3)]
    size = sum(pack.transfer_size(r) for r in records[:2])
    assert pack.prefix(records, 5, size) == records[:2]
    assert pack.prefix(records, 4, size) == records[:1]
    with pytest.raises(ValueError, match="budget"):
        pack.prefix(records, 5, size-1)
    with pytest.raises(ValueError, match="Insufficient"):
        pack.prefix(records, 13, 10**8)
    file = tmp_path / "plan.json"
    file.write_bytes(pack.encode(records))
    with pytest.raises(ValueError, match="fingerprint"):
        pack.read_plan(file)


def test_bounded_range_stops_before_audio_and_binds_timing(tmp_path, monkeypatch):
    plan, rows, payload = session(12)
    assert len(payload) == pack.transfer_size(plan)

    def mocked(request, timeout):
        span = f"bytes={plan['offset']}-{plan['offset']+len(payload)-1}"
        assert request.get_header("Range") == span
        stream = io.BytesIO(payload)
        stream.status = 206
        stream.geturl = lambda: request.full_url
        stream.headers = {"Content-Range": "bytes " + span[6:] + "/" + str(plan["total"])}
        return stream

    monkeypatch.setattr(pack.urllib.request, "urlopen", mocked)
    output = tmp_path / "session.mp4"
    labels, fingerprint = pack.download(plan, output)
    assert labels == rows
    assert output.stat().st_size == plan["video_bytes"]
    assert fingerprint == sha256(output.read_bytes()).hexdigest()
    plan["picks"][0][2] += 1
    with pytest.raises(ValueError, match="Cue changed"):
        pack.download(plan, tmp_path / "changed.mp4")


@pytest.mark.parametrize("code,span", [(200, "bytes 10-14/50"), (206, "bytes 11-15/50"),
                                         (206, "bytes 10-14/51")])
def test_wrong_range_rejected_before_body(monkeypatch, code, span):
    response = SimpleNamespace(status=code, headers={"Content-Range": span},
                               geturl=lambda: "https://example.com", close=lambda: None)
    monkeypatch.setattr(pack.urllib.request, "urlopen", lambda *a, **kw: response)
    with pytest.raises(ValueError, match="unexpected range"):
        pack.response("a"*36, 50, 10, 5)
    with pytest.raises(ValueError, match="Invalid"):
        pack.response("a"*36, 50, 10, 41)


@pytest.mark.parametrize("bad", ["voice", "crc", "truncated", "trailing", "json"])
def test_wrong_split_corruption_or_trailing_member_never_accepted(monkeypatch, tmp_path, bad):
    plan, _, payload = session(12)
    data = dict(voice=payload.replace(b"silent_train", b"voiced_train"),
                crc=payload[:120] + bytes([255]) + payload[121:],
                truncated=payload[:-30], trailing=payload + b"audio", json=payload[:-1]+b"?")[bad]
    monkeypatch.setattr(pack, "response", lambda *args: io.BytesIO(data))
    with pytest.raises(ValueError):
        pack.download(plan, tmp_path / "clip.mp4")


class Container:
    def __init__(self):
        self.seeks, self.omit = [], set()
        codec = SimpleNamespace(name="h264", width=1920, height=1080)
        video = SimpleNamespace(codec_context=codec, average_rate=30, start_time=0,
                                duration=600*512, time_base=Fraction(1, 15360))
        class Tracks(list):
            pass
        self.streams = Tracks([video])
        self.streams.video = [video]

    def seek(self, pts, **kw):
        self.seeks.append(pts)

    def decode(self, video):
        for i in range(self.seeks[-1] // 512, 600):
            if i not in self.omit:
                yield SimpleNamespace(pts=i*512, width=1920, height=1080, time_base=Fraction(1, 15360))


def test_pts_windows_skip_gaps_use_exact_edges_and_reuse_decoder():
    stream = Container()
    picks = [[i, 7, start, end, None] for i, (start, end) in
             enumerate(((10, 210), (210, 400), (5501, 5701), (19900, 20010)))]
    output = list(pack.windows(stream, picks, 20010))
    assert [[round(30*t) for t in times] for _, _, times in output] == [
        list(range(1, 7)), list(range(7, 12)), list(range(166, 172)), [597, 598, 599]]
    assert len(stream.seeks) == 3 and stream.streams.video[0].codec_context.thread_count == 1
    stream.omit = {2}
    with pytest.raises(ValueError, match="presentation"):
        list(pack.windows(stream, picks, 20010))
    with pytest.raises(ValueError, match="durations"):
        list(pack.windows(Container(), picks, 20034))
    stream.streams.append(object())
    with pytest.raises(ValueError, match="one video"):
        list(pack.windows(stream, picks, 20010))


def test_resume_keeps_order_counts_tracking_and_duplicates_and_verifies_bytes(tmp_path):
    plan, rows, _ = session(3)
    cache, out = tmp_path / "cache", tmp_path / "out"
    folder = pack.session_folder(cache, plan)
    folder.mkdir(parents=True)
    records = []
    for i in range(4):
        name = pack.key(3, i)
        row = dict(id=name, reference=rows[name]["transcript"])
        if i == 1:
            row["excluded"] = "tracking"
        else:
            pixels = bytes([int(i == 3)]) * (5*7744)
            (folder / (name + ".gray")).write_bytes(pixels)
            row.update(sha256=sha256(pixels).hexdigest(), frames=5)
        records.append(row)
    receipt = dict(session=3, plan_sha256=pack.PLAN, mp4_sha256="a"*64, recipe=pack.RECIPE,
                   task_sha256=pack.TASK, rows=records)
    (folder / "session.json").write_bytes(pack.encode(receipt))
    kept, logs, skipped = pack.collect(cache, [plan])
    assert skipped == {"tracking": 1, "duplicate": 1}
    assert [row["id"] for _, row, _ in kept] == [pack.key(3, 0), pack.key(3, 3)]
    summary = pack.publish(out, [plan], 2, kept, logs)
    assert pack.verify(out, [plan], 2) == summary
    assert summary["clips"] == 2 and summary["frames"] == 10
    assert b"Sample sentence" not in (out / "inventory.json").read_bytes()
    assert len(json.loads((out / "manifest.json").read_bytes())) == 2
    with pytest.raises(ValueError, match="new output"):
        pack.publish(out, [plan], 2, kept, logs)
    (out / (pack.key(3, 3) + ".gray")).write_bytes(bytes(5*7744))
    with pytest.raises(ValueError, match="changed crop"):
        pack.verify(out, [plan], 2)


def test_target_replaces_only_failed_takes_and_reuses_completed_sessions(monkeypatch, tmp_path):
    calls = []
    records = [session(n, count=2)[0] for n in (3, 4, 5)]

    class Pool:
        def __init__(self, *args, **kwargs):
            assert kwargs["mp_context"].get_start_method() == "spawn"

        def __enter__(self):
            return self

        def __exit__(self, *args):
            pass

        def map(self, function, jobs):
            for cache, plan in jobs:
                n = plan["session"]
                calls.append(n)
                folder = pack.session_folder(cache, plan)
                folder.mkdir()
                _, source, _ = session(n)
                rows = []
                for i in range(2):
                    name = pack.key(n, i)
                    row = dict(id=name, reference=source[name]["transcript"])
                    if n == 3 and i == 1:
                        row["excluded"] = "tracking"
                    else:
                        data = bytes([n * 2 + i]) * (7744 * 5)
                        row.update(sha256=sha256(data).hexdigest(), frames=5)
                        (folder / (name + ".gray")).write_bytes(data)
                    rows.append(row)
                (folder / "session.json").write_bytes(pack.encode(dict(
                    plan_sha256=pack.PLAN, recipe=pack.RECIPE, task_sha256=pack.TASK,
                    mp4_sha256="a"*64, session=n, rows=rows)))
                yield n

    monkeypatch.setattr(pack, "ProcessPoolExecutor", Pool)
    monkeypatch.setattr(pack, "crop_module", lambda: SimpleNamespace(fetch_task=lambda p: p))
    for name in ("OMP_NUM_THREADS", "OPENBLAS_NUM_THREADS", "MKL_NUM_THREADS"):
        monkeypatch.setenv(name, "2")
    args = SimpleNamespace(out=tmp_path / "one", cache=tmp_path / "cache", workers=2, max_mb=1, count=2)
    initial = pack.prepare(args, records)
    assert calls == [3, 4] and initial["unused"] == 1 and initial["excluded"] == {"tracking": 1}
    args.out = tmp_path / "two"
    assert pack.prepare(args, records) == initial
    assert calls == [3, 4]
