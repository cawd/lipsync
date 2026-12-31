"""Synthetic proxy protocol checks. No real recordings, network, readers or GPU."""
from hashlib import md5, sha256
from io import BytesIO
import json
import tarfile
from types import SimpleNamespace

import pytest

from prime import ssr_proxy as worker, ssr_proxy_report as mac


def sha(data):
    return sha256(data).hexdigest()


@pytest.fixture
def protocol(monkeypatch):
    ids = ("ssr_000", "ssr_001", "ssr_002")
    monkeypatch.setattr(worker, "IDS", ids)
    raw = (b"; header\nIgnore me (sa1)\nAlso ignored (sa2)\n"
           b"Coffee today (sx1)\nI am waiting at home (sx2)\nTomorrow (si451)\n")
    texts = mac.numbered(raw)
    plan, answers = mac.associate(texts, {"coffeetoday"}, {"tomorrow"})
    monkeypatch.setattr(worker, "PLAN", sha(plan))
    monkeypatch.setattr(mac, "ANSWERS", sha(answers))
    members = worker.plan_entries(plan)
    return SimpleNamespace(plan=plan, answers=answers, members=members, ids=ids)


def test_proxy_association_drops_sa_and_is_blind(protocol):
    assert set(protocol.members) == {f"{worker.PREFIX}proxies/lip/timit/timit-{n}.mp4" for n in (3, 4, 453)}
    assert all(set(r) == {"id", "number"} for r in json.loads(protocol.plan))
    assert b"Coffee" not in protocol.plan
    assert set(a["overlap"] for a in json.loads(protocol.answers)) == {"pool", "extra", "outside"}
    assert mac.normalized("Cof_Fee, TODAY!") == "coffeetoday"
    with pytest.raises(ValueError, match="plan"):
        worker.plan_entries(protocol.plan + b" ")
    for bad in (b"go (sx451)", b"go (si450)", b"go (sx1)\nstop (sx1)", b"go (si2341)", b"go"):
        with pytest.raises(ValueError):
            mac.numbered(bad)


def sample_archive(path, protocol, monkeypatch, fault=None):
    data = {name: bytes([i]) * 42 for i, name in enumerate(protocol.members, 1)}
    inventory = "".join("./"+name.removeprefix(worker.PREFIX)+"\n" for name in data).encode()
    sums = "".join(f"{sha(v)}  release/{name}\n" for name, v in data.items()).encode()
    monkeypatch.setattr(worker, "FILES", sha(inventory))
    monkeypatch.setattr(worker, "SUMS", sha(sums))
    monkeypatch.setattr(worker, "CLIPS", sha(b"".join(sha256(v).digest() for v in data.values())))
    with tarfile.open(path, "w:gz") as f:
        def put(name, value, linked=False):
            meta = tarfile.TarInfo(name)
            if linked:
                meta.type = tarfile.SYMTYPE
                meta.linkname = "../undesired"
            else:
                meta.size = len(value)
            f.addfile(meta, BytesIO(value))
        put(worker.PREFIX+"FILES.txt", inventory)
        put(worker.PREFIX+"sha256sums.txt", sums + (b"!" if fault == "sums" else b""))
        put(worker.PREFIX+"splits/train/text", b"forbidden")
        put("../undesired", b"never unpack this")
        first = next(iter(data))
        for name, blob in reversed(data.items()):
            if name == first and fault == "missing":
                continue
            put(name, blob + (b"?" if fault == "clip" else b""), fault == "link")
        if fault == "duplicate":
            put(first, data[first])
    monkeypatch.setattr(worker, "SIZE", path.stat().st_size)
    monkeypatch.setattr(worker, "MD5", md5(path.read_bytes()).hexdigest())
    return data


@pytest.mark.parametrize("fault", ["sums", "missing", "duplicate", "clip", "link"])
def test_proxy_cannot_load_wrong_archive(protocol, monkeypatch, tmp_path, fault):
    path = tmp_path / "fixture"
    sample_archive(path, protocol, monkeypatch, fault)
    with pytest.raises(ValueError):
        list(worker.videos(path, protocol.members))
    assert not (tmp_path / "undesired").exists()


def test_proxy_resume_and_budget(monkeypatch, tmp_path):
    payload = b"abcdefghijkl"
    path = tmp_path / "proxies_dataset_v1.tar.gz"
    path.write_bytes(payload[:4])
    monkeypatch.setattr(worker, "SIZE", len(payload))
    monkeypatch.setattr(worker, "MD5", md5(payload).hexdigest())
    calls = []

    def request(url, offset, end, total):
        calls.append((offset, end, total))
        return BytesIO(payload[offset:end+1])

    monkeypatch.setattr(worker, "request_range", request)
    with pytest.raises(ValueError, match="budget"):
        worker.acquire(tmp_path, 7)
    assert worker.acquire(tmp_path, 8).read_bytes() == payload
    assert worker.acquire(tmp_path, 0) == path
    assert calls == [(4, 11, 12)]
    path.write_bytes(b"-"*12)
    with pytest.raises(ValueError, match="checksum"):
        worker.acquire(tmp_path, 0)


@pytest.mark.parametrize("status,span", [(200, "bytes 0-4/6"), (206, "bytes 1-5/6"), (206, "bytes 0-4/7")])
def test_proxy_range_checks(monkeypatch, status, span):
    response = BytesIO(b"hello")
    response.status = status
    response.geturl = lambda: "https://example.com"
    response.headers = {"Content-Range": span}
    monkeypatch.setattr(worker.urllib.request, "urlopen", lambda *a, **kw: response)
    with pytest.raises(ValueError, match="byte range"):
        worker.request_range("https://example.com", 0, 4, 6)
    assert response.closed


def test_proxy_preparation_replay_and_limits(protocol, tmp_path, monkeypatch):
    pytest.importorskip("av")
    pytest.importorskip("cv2")
    output, cache = tmp_path / "ssr", tmp_path / "cache"
    cache.mkdir()
    path = cache / "proxies_dataset_v1.tar.gz"
    sample_archive(path, protocol, monkeypatch)
    plan = tmp_path / "plan"
    plan.write_bytes(protocol.plan)
    monkeypatch.setattr(worker, "pixels", lambda d: d[:1] * worker.FRAME * (8 if d[0] != 2 else 0))
    pin = worker.prepare(output, plan, cache, 0)
    assert worker.prepare(output, plan, cache, 0) == pin
    rows = worker.verify(output, pin)
    assert [r["frames"] for r in rows] == [8, 0, 8]
    assert not (output / "ssr_001.gray").exists()
    assert not (tmp_path / "undesired").exists()
    assert "proxy" in (output / "SOURCE.txt").read_text().lower()
    assert "reference" not in (output / "index.json").read_text()
    with pytest.raises(ValueError, match="changed"):
        worker.verify(output, "0"*64)
    leak = output / "labels.json"
    leak.write_text("[]")
    with pytest.raises(ValueError, match="unexpected"):
        worker.verify(output, pin)
    leak.unlink()
    (output / "ssr_000.gray").write_bytes(b"x")
    with pytest.raises(ValueError, match="changed"):
        worker.verify(output, pin)


def video(top, *, static=False):
    """In-memory composite with a changing dark seam only in its lower half."""
    av = pytest.importorskip("av")
    np = pytest.importorskip("numpy")
    buf = BytesIO()
    with av.open(buf, mode="w", format="mp4") as f:
        stream = f.add_stream("libx264", rate=30)
        codec = stream.codec_context
        codec.width = codec.height = 128
        codec.pix_fmt = "yuv420p"
        codec.options = {"crf": "0", "preset": "ultrafast"}
        for i in range(48):
            xy = np.full((128, 128, 3), 155, dtype=np.uint8)
            xy[:64] = top
            xy[94:98+(0 if static else i%4), 38:90] = 30
            f.mux(stream.encode(av.VideoFrame.from_ndarray(xy, format="bgr24")))
        f.mux(stream.encode())
    return buf.getvalue()


def test_proxy_codec_camera_only_timing_and_dropouts():
    pytest.importorskip("cv2")
    first = worker.pixels(video(0))
    assert len(first) == 20 * worker.FRAME
    assert first == worker.pixels(video(255))
    assert worker.pixels(video(60, static=True)) == b""


def test_proxy_rejects_audio_before_decoding(monkeypatch):
    av = pytest.importorskip("av")
    pytest.importorskip("cv2")

    class Container:
        class Streams(list):
            video = [1]
        streams = Streams([1, 2])

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

    monkeypatch.setattr(av, "open", lambda *a, **kw: Container())
    with pytest.raises(ValueError, match="video only"):
        worker.pixels(b"dummy")


def test_proxy_sealed_rollup(protocol, tmp_path):
    sealed = tmp_path / "sealed"
    sealed.mkdir(mode=0o700)
    (sealed / "proxy-key.json").write_bytes(protocol.answers)
    answers = json.loads(protocol.answers)
    rows = []
    guesses = []
    for answer in answers:
        key = answer["id"]
        missing = answer["overlap"] == "pool"
        rows.append(dict(id=key, path=key+".gray", frames=0 if missing else 8,
                         sha256=None if missing else sha(key.encode())))
        guesses.append(dict(id=key, hypothesis="" if missing else answer["reference"]))
    index, packet = tmp_path / "index", tmp_path / "predictions"
    index.write_bytes(worker.encode(rows))
    pin = sha(index.read_bytes())

    def report():
        packet.write_bytes(worker.encode(dict(index_sha256=pin, arms={"control": guesses})))
        return mac.score(tmp_path, index, pin, packet)

    bundle = report()
    assert "proxy" in bundle["study"]
    groups = bundle["arms"]["control"]
    assert groups["all"]["words"] == 8
    assert groups["all"]["exact"] == groups["all"]["deletions"] == 2
    assert groups["all"]["wer"] == .25
    assert groups["all"]["missing"] == groups["tal_pool"]["missing"] == 1
    assert groups["outside_first_5000"]["errors"] == 0
    assert groups["timit_sx"]["clips"] == 2 and groups["timit_si"]["clips"] == 1
    assert groups["timit_sx_tal_outside"]["words"] == 5
    assert groups["timit_si_tal_extra"]["words"] == 1
    assert groups["short_5_to_8"]["words"] == 5
    assert b"Coffee" not in worker.encode(bundle)
    guesses.reverse()
    with pytest.raises(ValueError, match="reordered"):
        report()
    guesses.reverse()
    next(g for g in guesses if not g["hypothesis"])["hypothesis"] = "invented"
    with pytest.raises(ValueError, match="empty"):
        report()
    with pytest.raises(ValueError, match="duplicate"):
        mac.unique([("a", 1), ("a", 2)])


def test_proxy_tokens_and_alignment():
    assert mac.words("We're OUT.") == ["we", "re", "out"]
    assert mac.edits("a dog", "the dog") == (1, 0, 0)
    assert mac.edits("a dog", "a big dog") == (0, 0, 1)
    assert mac.edits("a dog", "") == (0, 2, 0)
    assert mac.edits("Hello!", "hello") == (0, 0, 0)
