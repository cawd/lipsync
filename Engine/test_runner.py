import io
import json
import sys
from types import SimpleNamespace
import weakref

import numpy as np
import pytest

from runner import MIN_FRAMES, Reader, alternate_view, main, motion_gate, unpack, serve


def clip(n=25):
    frames = np.full((n, 2, 88, 88), 140, dtype=np.uint8)
    frames[:, 0] = 60
    for i in range(n):
        height = i % 7 + 2
        frames[i, 1, 44-height:44+height, 25:63] = 45
    return frames


def test_motion():
    lips, _ = unpack(clip().tobytes())
    assert motion_gate(lips)
    still = np.repeat(lips[0:1], len(lips), axis=0)
    assert not motion_gate(still)
    assert not motion_gate(still + np.arange(len(lips), dtype=np.uint8)[:, None, None])
    assert not motion_gate(still + np.random.default_rng(20).integers(0, 6, still.shape, dtype=np.uint8))
    assert not motion_gate(np.zeros_like(lips))
    noise = np.random.default_rng(2026).integers(0, 256, (75, 88, 88), dtype=np.uint8)
    assert not motion_gate(noise)
    noise[:, :25] = noise[:, 63:] = 110
    assert not motion_gate(noise)


def test_pairs_and_clip_bounds():
    frames = clip()
    lips, face = unpack(frames.tobytes())
    np.testing.assert_array_equal(lips, frames[:, 1])
    np.testing.assert_array_equal(face, frames[:, 0])
    for raw in (frames.tobytes()[:-1], clip(201).tobytes(), clip(MIN_FRAMES-1).tobytes()):
        with pytest.raises(ValueError):
            unpack(raw)


def test_preview_final_and_short_read(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    calls = []
    views = []

    class FakeReader:
        def transcribe(self, lips, face, *, refine):
            calls.append(refine)
            views.extend(map(weakref.ref, (lips, face)))
            assert motion_gate(lips) and np.all(face == 60)
            return "first line\nsecond"

    class Payload(bytearray):
        """A weak-referenceable buffer with the same layout as a pipe read."""

    class Source(io.BytesIO):
        def read(self, size=-1):
            payload = Payload(super().read(size))
            views.append(weakref.ref(payload))
            return payload

        def readline(self, size=-1):
            # The worker may wait indefinitely for its next request.
            assert all(view() is None for view in views)
            return super().readline(size)

    data = clip().tobytes()
    preview = b'{"frames":25,"preview":true}\n' + data
    final = b'{"frames":25,"preview":false}\n' + data
    original = b'{"frames":25}\n' + data
    sink = io.BytesIO()
    serve(FakeReader(), Source(preview + final + original + preview[:-1]), sink)
    messages = [json.loads(line) for line in sink.getvalue().splitlines()]
    assert len(messages) == 5 and messages[0] == {"ready": True}
    assert calls == [False, True, True]
    for result in messages[1:4]:
        assert set(result) == {"text", "ms"}
        assert result["text"] == "first line\nsecond" and result["ms"] >= 0
    assert "error" in messages[-1]
    assert not list(tmp_path.iterdir())


def test_failed_inference_does_not_log_input_or_continue(capsys):
    def fail(lips, face, *, refine):
        raise RuntimeError("private content")

    packet = b'{"frames":25}\n' + clip().tobytes()
    sink = io.BytesIO()
    serve(SimpleNamespace(transcribe=fail), io.BytesIO(packet * 2), sink)
    assert len(sink.getvalue().splitlines()) == 2
    assert "error" in json.loads(sink.getvalue().splitlines()[-1])
    assert b"private content" not in sink.getvalue()
    assert "private content" not in capsys.readouterr().err


@pytest.mark.parametrize("header", [
    b'{"frames":10,"alignment":true}',
    b'{"frames":10,"study":"s01"}', b'{"frames":10,"dual":true}',
    b'{"frames":10,"dual":false}', b'{"frames":10,"comparison":false}',
    b'{"frames":10,"comparison":true}', b'{"frames":10,"other":null}',
    b'{"frames":10,"preview":"true"}', b'{"frames":10,"preview":null}',
    b'{"frames":10,"preview":0}', b'{"frames":10,"preview":1}',
    b'{"frames":10,"preview":false,"preview":true}', b'{"frames":10,"frames":12}',
    b'{"frames":"10"}', b'{"frames":true}', b'{"frames":10.0}', b'{"frames":9}',
    b'{"frames":201}', b'{"preview":true}', b'{}', b'null', b'[]', b'\xff',
    b'{"frames":10}' + b' ' * 500,
])
def test_invalid_header_stops_before_reading_pixels(header):
    source = io.BytesIO(header + b'\n' + clip(10).tobytes())
    sink = io.BytesIO()
    serve(None, source, sink)
    assert source.tell() <= len(header) + 1
    assert json.loads(sink.getvalue().splitlines()[-1]) == {"error": "Invalid or interrupted capture."}


@pytest.mark.parametrize("args", [
    ["--study", "example"], ["--dual"], ["--single-pass"], ["--comparison"],
    ["--precision", "8"], ["--beam", "6"],
])
def test_live_cli_rejects_other_modes(monkeypatch, args):
    monkeypatch.setattr(sys, "argv", ["runner.py", *args])
    with pytest.raises(SystemExit) as exit:
        main()
    assert exit.value.code == 2


def test_refinement_selects_one_whole_candidate_and_respects_abstention():
    lips, face = unpack(clip().tobytes())
    alternate = alternate_view(lips)
    assert alternate.shape == (len(lips)+6, 88, 88)
    assert np.all(alternate[:3] == alternate[3]) and np.all(alternate[-3:] == alternate[-4])
    reader = Reader.__new__(Reader)
    reader.beam = 3
    reader.visual = SimpleNamespace(encode=lambda l, face: len(l))
    for first, second, pick in [(('before', -.2), ('after', -.1), 'after'),
                                (('before', -.2), ('after', -.2), 'before'),
                                (('before', -.2), ('', -.1), 'before'),
                                (('', -np.inf), ('after', -.1), '')]:
        reader.decoder = SimpleNamespace(scored=lambda n, beam: first if n == len(lips) else second)
        assert reader.transcribe(lips, face, refine=True) == pick
    assert reader.transcribe(np.zeros_like(lips), face, refine=True) == ''


def test_preview_is_one_greedy_pass_final_is_two_passes_both_gated():
    reader = Reader.__new__(Reader)
    reader.beam = 3
    calls = []

    def encode(lips, face):
        assert lips.shape == face.shape
        calls.append(("encode", len(lips)))
        return len(lips)

    def scored(length, beam):
        calls.append(("decode", beam))
        return (" next\n word ", -.1) if length == 31 else ("next", -.2)

    reader.visual = SimpleNamespace(encode=encode)
    reader.decoder = SimpleNamespace(scored=scored)
    packets = []
    for frames in (clip(), np.zeros_like(clip())):
        for preview in (True, False):
            header = json.dumps({"frames": 25, "preview": preview}).encode()
            packets.append(header + b'\n' + frames.tobytes())
    sink = io.BytesIO()
    serve(reader, io.BytesIO(b"".join(packets)), sink)
    assert [json.loads(row)["text"] for row in sink.getvalue().splitlines()[1:]] == [
        "next", "next word", "", ""
    ]
    assert calls == [("encode", 25), ("decode", 1),
                     ("encode", 25), ("decode", 3), ("encode", 31), ("decode", 3)]
