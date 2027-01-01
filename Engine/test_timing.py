import io
import json
from types import SimpleNamespace

import mlx.core as mx
import numpy as np
import pytest

import runner
import timing
from runner import Learning, Reading, serve
from test_learning import DATA, FakeMemory, Script, line, live, views
from test_plain import FEATURES, tiny


def diagonal(centers, frames=100):
    t = np.arange(frames)
    rows = np.exp(-0.5 * ((t[None] - np.array(centers)[:, None]) / 4.0) ** 2) + 1e-3
    return rows / rows.sum(1, keepdims=True)


def test_centers_follow_attention():
    truth = [12, 30, 34, 70, 90]
    spans = [(0, 1), (1, 3), (3, 4), (4, 5)]
    found = timing.centers(diagonal(truth), spans)
    assert found == pytest.approx([12, 32, 70, 90], abs=2.5)


def test_centers_stay_in_order():
    rng = np.random.default_rng(0)
    for n, frames in ((1, 10), (10, 10), (30, 200), (20, 12)):
        weights = rng.random((n, frames))
        found = timing.centers(weights, [(i, i + 1) for i in range(n)])
        assert found == sorted(found) and 0 <= found[0] and found[-1] <= frames


def test_attention_matches_stepwise_decoding():
    model = tiny()
    ids = model.tokenize("the cat sat")
    found = timing.attention(model, FEATURES, ids)
    assert found.shape == (len(ids), len(FEATURES))
    # Rebuild the same layer one token at a time.
    context = [model._kv(FEATURES[None], f"layers.{i}.encoder_attn") for i in range(timing.LAYER + 1)]
    cache, steps = [None] * len(context), []
    original = mx.softmax

    def spy(x, **kwargs):
        steps.append(original(x, **kwargs))
        return steps[-1]
    mx.softmax = spy
    try:
        for step, token in enumerate([2] + ids):
            model._step([token], step, context, cache)
    finally:
        mx.softmax = original
    cross = np.stack([np.array(s[0, :, 0]) for s in steps[2 * timing.LAYER + 1::2 * (timing.LAYER + 1)]], axis=1)
    expected = np.mean([cross[h, shift:shift + len(ids)] for h, shift in timing.HEADS], axis=0)
    np.testing.assert_allclose(found, expected, atol=1e-4)


def test_word_times():
    model = tiny()
    found = timing.word_times(model, FEATURES, "the cats sat")
    assert len(found) == 3 and found == sorted(found)
    assert timing.word_times(model, FEATURES, "the zebra") is None
    assert timing.word_times(model, FEATURES, "cat " * 200) is None


def test_timed_reading_equals_ordinary_reading(monkeypatch):
    seen = []
    monkeypatch.setattr(timing, "word_times", lambda d, f, t: seen.append((len(f), t)) or [3.0, 9.5])
    beam = [("call me", -.5), ("call maya", -.55)]
    reader = live(beam, [("call maya", -.52)], language={"call maya": -2.0})
    reading, times = reader.timed(*views())
    assert reading.text == reader.transcribe(*views()) == "call maya"
    assert times == [3.0, 9.5] and seen == [(25, "call maya")]
    memory = FakeMemory(fixes={"x": "call me"})
    reading, _ = reader.timed(*views(), memory, learn=True)
    assert reading.text == "call me" and reading.features.shape == (25, 768)
    still = np.zeros((25, 88, 88), np.uint8)
    assert reader.timed(still, still)[1] == []
    assert live([]).timed(*views())[1] == []


def test_failed_timing_keeps_the_text(capsys):
    # The stand-in decoder has no attention to read.
    reading, times = live([("private words", -.5)]).timed(*views())
    assert reading.text == "private words" and times is None
    assert "private" not in capsys.readouterr().err


def canned(*texts, times=(1.0, 2.0, 3.0, 4.0)):
    queue = iter(texts)

    def timed(lips, face, memory=None, learn=False):
        text = next(queue)
        return Reading(text, .2, True, np.ones((25, 768))), None if times is None else list(times[:len(text.split())])
    return SimpleNamespace(timed=timed)


def test_timed_protocol():
    def script(s):
        yield line(frames=25, timed=True) + DATA
        assert set(s.last()) == {"text", "ms", "times"} and s.last()["times"] == [1.0, 2.0]
        yield line(frames=25, timed=True, learn=True) + DATA
        assert set(s.last()) == {"text", "ms", "times", "confidence", "low", "reading"}
    assert len(Script(canned("one two", "three"), Learning(memory=FakeMemory()), script).replies()) == 3
    sink = io.BytesIO()
    serve(canned("one", times=None), io.BytesIO(line(frames=25, timed=True) + DATA), sink)
    assert set(json.loads(sink.getvalue().splitlines()[-1])) == {"text", "ms"}


def test_feedback_covers_only_kept_words():
    memory = FakeMemory()
    learning = Learning(memory=memory)
    reader = canned("sea you at moon", "at noon tomorrow", "at noon tomorrow", "x y")
    a, b, c, d = (learning.read(reader, None, None, timed=True)[1]["reading"] for _ in range(4))
    request = dict(feedback="correct", readings=[a, b], kept=[[0, 3], [1, 9]])
    assert not learning.handle(request, b"see you at noon today")["ok"]
    request["kept"] = [[0, 3], [1, 3]]
    assert learning.handle(request, b"see you at noon today") == {"ok": True, "learned": 2}
    assert [call[1:3] for call in memory.calls] == [
        ("sea you at moon", "see you at moon"), ("at noon tomorrow", "at noon today")]
    assert learning.handle(dict(feedback="confirm", readings=[c, d], kept=[[1, 3], [2, 2]]))["ok"]
    assert [call[:2] for call in memory.calls[2:]] == [("confirm", "at noon tomorrow")]


@pytest.mark.parametrize("header", [
    dict(frames=25, timed=True, preview=True), dict(frames=25, timed=1),
    dict(feedback="confirm", readings=["a"], kept=[]),
    dict(feedback="confirm", readings=["a"], kept=[[3, 2]]),
    dict(feedback="confirm", readings=["a"], kept=[[-1, 2]]),
    dict(feedback="confirm", readings=["a"], kept=[[0, True]]),
    dict(feedback="confirm", readings=["a"], kept=[[0]]),
    dict(feedback="confirm", readings=["a"], kept=None),
])
def test_invalid_window_headers(header):
    sink = io.BytesIO()
    serve(None, io.BytesIO(line(**header) + DATA), sink, Learning(memory=FakeMemory()))
    assert json.loads(sink.getvalue().splitlines()[-1]) == {"error": "Invalid or interrupted capture."}


def test_long_windows_are_accepted():
    from plain import max_steps
    from test_runner import clip
    lips, _ = runner.unpack(clip(320).tobytes())
    assert runner.motion_gate(lips)
    # Clips of up to 200 frames, padded or not, keep their old limit.
    assert [max_steps(n) for n in (10, 100, 200, 206)] == [15, 105, 128, 128]
    assert max_steps(300) == 150


def test_timed_window_reuses_draft_features():
    from test_runner import clip
    from test_speedups import FakeVisual, reader_with
    lips, face = runner.unpack(clip(60).tobytes())
    reader = reader_with(FakeVisual())
    reader.transcribe(lips[:30], face[:30], refine=False)
    assert reader.timed(lips, face)[0].text == "60"
    assert reader.visual.calls[:2] == [30, 34] and reader.streams._saved is None


def test_idle_input_forgets_drafts():
    import os
    import threading
    from test_runner import clip
    from test_speedups import FakeVisual, reader_with
    reader = reader_with(FakeVisual())
    forgotten = threading.Event()

    def idle():
        reader.idle()
        forgotten.set()
    read_end, write_end = os.pipe()
    source = runner.IdleInput(read_end, idle, seconds=0.05)
    sink = io.BytesIO()
    worker = threading.Thread(target=serve, args=(reader, source, sink), daemon=True)
    worker.start()
    with open(write_end, "wb", buffering=0) as pipe:
        # Two requests in one write must both be served.
        pipe.write(line(frames=20, preview=True) + clip(20).tobytes()
                   + line(frames=30, preview=True) + clip(30).tobytes())
        assert forgotten.wait(5)
        assert reader.streams._saved is None and reader.visual.calls == [20, 14]
    worker.join(5)
    source.raw.close()
    os.close(read_end)
    assert not worker.is_alive()
    assert [json.loads(row).get("text") for row in sink.getvalue().splitlines()] == [None, "draft", "draft"]


def test_idle_input_framing():
    import os
    read_end, write_end = os.pipe()
    os.write(write_end, b"abc\n" + b"x" * 20 + b"\ntail")
    os.close(write_end)
    source = runner.IdleInput(read_end, lambda: None)
    assert source.readline(10) == b"abc\n"
    assert source.readline(10) == b"x" * 10
    assert source.read(11) == b"x" * 10 + b"\n"
    assert source.read(0) == b""
    assert source.readline(10) == b"tail" and source.readline(10) == b""
    source.raw.close()
    os.close(read_end)
