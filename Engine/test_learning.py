import io
import json
import subprocess
import sys
from types import SimpleNamespace
import weakref

import numpy as np
import pytest

import confidence
import corrections
import runner
from rerank import Reranker
from runner import Learning, LiveReader, Reading, serve, split_correction
from test_runner import clip, unpack

DATA = clip().tobytes()


class FakeMemory:
    def __init__(self, path=None, fixes=None, amount=1.0):
        self.path, self.fixes, self.amount = path, dict(fixes or {}), amount
        self.calls = []

    def record(self, heard, corrected, features):
        self.calls.append(("record", heard, corrected, features))
        self.fixes[heard] = corrected
        return 1

    def confirm(self, heard, features):
        self.calls.append(("confirm", heard, features))

    def propose(self, text, features):
        self.calls.append(("propose", text))
        return [self.fixes[text]] if text in self.fixes else []

    def bias(self, text, features):
        return self.amount if text in self.fixes.values() else 0.0

    def entries(self):
        return [dict(id=str(i), heard=h, corrected=c, count=1) for i, (h, c) in enumerate(self.fixes.items())]

    def remove(self, entry_id):
        return self.fixes.pop({str(i): h for i, h in enumerate(self.fixes)}.get(entry_id), None) is not None

    def clear(self):
        self.fixes.clear()


def live(first, second=(), forced=None, language=None):
    reader = LiveReader.__new__(LiveReader)
    reader.scored, reader.ranked = [], []
    reader.visual = SimpleNamespace(encode=lambda lips, face: np.full((len(lips), 768), len(lips), np.float32))
    forced, language = forced or {}, language or {}

    def score(features, texts):
        reader.scored.append((len(features), list(texts)))
        return [(t, forced[t]) for t in texts if t in forced]

    def scores(texts):
        reader.ranked.append(list(texts))
        return [language.get(t, -3.0) for t in texts]

    reader.decoder = SimpleNamespace(
        candidates=lambda x, beam: list(first if len(x) == 25 else second), score=score)
    reader.reranker = Reranker.__new__(Reranker)
    reader.reranker._scores = scores
    return reader


def views():
    return unpack(DATA)


def test_empty_memory_matches_plain_selection():
    reader = live([("call me", -.5), ("call maya", -.55)], [("call maya", -.52)],
                  language={"call me": -3.0, "call maya": -2.0})
    memory = FakeMemory()
    reading = reader.read(*views(), memory)
    assert reading.text == reader.transcribe(*views()) == "call maya"
    assert 0 <= reading.confidence <= 1 and reading.low == confidence.is_low(reading.confidence)
    assert reading.features.shape == (25, 768) and reading.features.dtype == np.float32
    assert not memory.calls and not reader.scored


def test_abstention_has_no_confidence_and_no_prompt():
    reader = live([])
    still = reader.read(np.zeros((25, 88, 88), np.uint8), None)
    assert (still.text, still.confidence, still.low, still.features) == ("", 0.0, False, None)
    empty = reader.read(*views())
    assert (empty.text, empty.low) == ("", False) and empty.features.shape == (25, 768)


def test_proposal_outside_beam_is_force_scored_and_reranked():
    reader = live([("call may", -.5), ("call me", -.9)], [("call may", -.6)], forced={"call maya": -.8})
    reading = reader.read(*views(), FakeMemory(fixes={"call may": "Call Maya."}))
    assert reading.text == "call maya"
    assert reader.scored == [(25, ["call maya"]), (31, ["call maya"])]
    assert reader.ranked == [["call may", "call me"], ["call maya"]]


def test_implausible_or_unscorable_proposal_loses():
    memory = FakeMemory(fixes={"call may": "purple elephants"})
    reader = live([("call may", -.5), ("call me", -.9)], forced={"purple elephants": -6.0})
    assert reader.read(*views(), memory).text == "call may"
    reader = live([("call may", -.5), ("call me", -.9)])
    assert reader.read(*views(), memory).text == "call may"
    assert reader.ranked == [["call may", "call me"]]


def test_reranker_can_veto_proposal():
    reader = live([("call may", -.5), ("call me", -.9)], forced={"call maya": -1.0},
                  language={"call maya": -9.0})
    assert reader.read(*views(), FakeMemory(fixes={"call may": "call maya"})).text == "call may"


def test_bias_reorders_beam_and_keeps_known_proposal_score():
    reader = live([("call may", -.5), ("call me", -.9)])
    assert reader.read(*views(), FakeMemory(fixes={"call may": "call me"})).text == "call me"
    assert not reader.scored


def test_proposal_below_shortlist_still_reaches_reranker():
    beam = [(f"phrase {chr(97 + i)}", -.5 - i / 100) for i in range(12)]
    reader = live(beam, forced={"other": -4.0})
    reader.read(*views(), FakeMemory(fixes={"phrase a": "other"}, amount=.1))
    assert len(reader.ranked[0]) == 10 and reader.ranked[1] == ["other"]


@pytest.mark.parametrize("amount", [float("nan"), float("inf")])
def test_invalid_bias_is_ignored(amount):
    reader = live([("one", -.5), ("two", -.9)])
    assert reader.read(*views(), FakeMemory(fixes={"x": "two"}, amount=amount)).text == "one"


def test_bias_is_bounded():
    reader = live([("one", -.5), ("two", -9.0)])
    assert reader.read(*views(), FakeMemory(fixes={"x": "two"}, amount=1e9)).text == "one"


def test_broken_memory_falls_back_without_logging_text(capsys):
    memory = FakeMemory(fixes={"one": "two"})

    def fail(text, features):
        raise RuntimeError("private content")
    memory.propose = fail
    assert live([("one", -.5), ("two", -.9)]).read(*views(), memory).text == "one"
    err = capsys.readouterr().err
    assert "RuntimeError" in err and "private content" not in err


def line(**fields):
    return json.dumps(fields).encode() + b"\n"


LEARN = line(frames=25, preview=False, learn=True) + DATA


def feedback(kind, ids, text=b""):
    return line(feedback=kind, readings=ids, bytes=len(text)) + text


class Script:
    """Feed packets one at a time so later ones can use earlier replies."""

    def __init__(self, reader, learning, script):
        self.sink, self.buffer, self.script = io.BytesIO(), b"", script(self)
        serve(reader, self, self.sink, learning)

    def replies(self):
        return [json.loads(row) for row in self.sink.getvalue().splitlines()]

    def last(self):
        return self.replies()[-1]

    def readline(self, size):
        packet = next(self.script, b"")
        head, _, self.buffer = packet.partition(b"\n")
        return head + b"\n" if packet else b""

    def read(self, size):
        return self.buffer[:size]


def canned(*texts):
    queue = iter(texts)
    return SimpleNamespace(read=lambda lips, face, memory: Reading(next(queue), .2, True, np.ones((25, 768))),
                           transcribe=lambda lips, face, refine: "plain")


def test_protocol_round_trip():
    memory = FakeMemory()

    def script(s):
        yield line(frames=25) + DATA
        assert set(s.last()) == {"text", "ms"}
        yield line(frames=25, learn=False) + DATA
        assert set(s.last()) == {"text", "ms"}
        yield LEARN
        first = s.last()
        assert set(first) == {"text", "ms", "confidence", "low", "reading"}
        assert (first["text"], first["confidence"], first["low"]) == ("helo", .2, True)
        assert 0 < len(first["reading"]) <= 16
        yield feedback("correct", [first["reading"]], "héllo".encode())
        assert s.last() == {"ok": True, "learned": 1}
        yield feedback("correct", [first["reading"]], b"again")
        assert s.last() == {"ok": False, "learned": 0}
        yield feedback("confirm", ["unknown"])
        assert s.last() == {"ok": False, "learned": 0}
        yield LEARN
        yield feedback("confirm", [s.last()["reading"]])
        assert s.last() == {"ok": True, "learned": 0}
        yield line(memory="list")
        assert s.last() == {"entries": [dict(id="0", heard="helo", corrected="héllo", count=1)], "total": 1}
        yield line(memory="remove", id="9")
        assert s.last() == {"ok": False}
        yield line(memory="remove", id="0")
        assert s.last() == {"ok": True}
        yield line(memory="clear")
        assert s.last() == {"ok": True}
        yield b""

    s = Script(canned("helo", "world"), Learning(memory=memory), script)
    assert len(s.replies()) == 13
    assert [c[:2] for c in memory.calls] == [("record", "helo"), ("confirm", "world")]
    assert memory.calls[0][2] == "héllo" and memory.calls[0][3].shape == (25, 768)


def test_multi_window_feedback_and_bad_payloads():
    memory = FakeMemory()

    def script(s):
        yield LEARN
        a = s.last()["reading"]
        yield LEARN
        b = s.last()["reading"]
        for bad in (b"\xff\xfe", b"   ", b""):
            yield feedback("correct", [a, b], bad)
            assert s.last() == {"ok": False, "learned": 0}
        yield feedback("correct", [a, b], b"see you at noon")
        assert s.last() == {"ok": True, "learned": 2}

    Script(canned("sea you", "at moon"), Learning(memory=memory), script)
    assert [c[1:3] for c in memory.calls] == [("sea you", "see you"), ("at moon", "at noon")]


def test_split_correction():
    assert split_correction(["a b"], "x") == ["x"]
    assert split_correction(["one two", "three four"], "so one two three four five") == [
        "so one two", "three four five"]
    assert split_correction(["", "one two", ""], "one too") == ["", "one too", ""]
    assert split_correction(["one two", "three"], "one two") == ["one two", ""]
    assert split_correction(["", ""], "hello") == ["hello", ""]
    for parts in (["a b c", "d", "e f"], ["x", "y z"]):
        text = "completely different words here now"
        assert " ".join(p for p in split_correction(parts, text) if p) == text


def test_old_readings_expire():
    learning = Learning(memory=FakeMemory())
    reader = SimpleNamespace(read=lambda *a: Reading("hi", .5, False, None))
    ids = [learning.read(reader, None, None)[1]["reading"] for _ in range(runner.RECENT_READINGS + 1)]
    assert len(set(ids)) == len(ids)
    assert learning.handle(dict(feedback="confirm", readings=ids[:1])) == {"ok": False, "learned": 0}
    assert learning.handle(dict(feedback="confirm", readings=ids[1:]))["ok"]


def test_list_pages_reach_every_entry():
    memory = FakeMemory(fixes={f"heard phrase number {i} " * 3: "corrected" for i in range(500)})
    seen, pages = [], []

    def script(s):
        yield line(memory="list")
        while True:
            pages.append(len(s.sink.getvalue().splitlines(keepends=True)[-1]))
            reply = s.last()
            assert reply["total"] == 500 and reply["entries"]
            seen.extend(reply["entries"])
            if "next" not in reply:
                break
            assert reply["next"] == len(seen)
            yield line(memory="list", offset=reply["next"])
        yield line(memory="list", offset=500)
        assert s.last() == {"entries": [], "total": 500}

    Script(None, Learning(memory=memory), script)
    assert len(pages) > 1 and max(pages) < 12_000
    assert seen == memory.entries()


def full_store(path):
    """The largest store corrections.py accepts."""
    wide = "w" * corrections.MAX_WORD
    rows = [dict(id=f"{i:016x}", heard=f"{wide} {wide} w{i}", corrected=f"{wide} {wide} {wide}",
                 count=10**9, weight=1.0, order=i, examples=[dict(left="", right="")], rejects=[],
                 context=[" ".join([wide] * corrections.MAX_CONTEXT)] * 2 + [True, True])
            for i in range(corrections.MAX_ENTRIES)]
    path.write_text(json.dumps(dict(version=corrections.VERSION, entries=rows)))
    return [row["id"] for row in reversed(rows)]


def test_full_store_is_listed_without_models(tmp_path):
    path = tmp_path / "Corrections.json"
    expected = full_store(path)
    with subprocess.Popen([sys.executable, "-E", "-s", "-u", runner.__file__, "--memory-only",
                           "--models", str(tmp_path / "none"), "--corrections", str(path)],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as worker:
        def ask(**fields):
            worker.stdin.write(line(**fields))
            worker.stdin.flush()
            raw = worker.stdout.readline()
            assert len(raw) < 12_000
            return json.loads(raw)

        assert json.loads(worker.stdout.readline()) == {"ready": True}
        seen, offset = [], 0
        while offset is not None:
            reply = ask(memory="list", offset=offset)
            seen += [row["id"] for row in reply["entries"]]
            offset = reply.get("next")
        assert seen == expected and len(seen) == 300
        assert ask(memory="remove", id=expected[-1]) == {"ok": True}
        assert ask(memory="list")["total"] == 299
        assert ask(memory="clear") == {"ok": True}
        worker.stdin.close()
    assert worker.returncode == 0 and not path.exists()


def test_saved_sentence_omits_dropped_edges(tmp_path):
    memory = corrections.CorrectionMemory(tmp_path / "c.json")
    learning = Learning(memory=memory)
    reader = canned("garbled please call parker tomorrow morning")
    key = learning.read(reader, None, None)[1]["reading"]
    request = dict(feedback="correct", readings=[key], kept=[[1, 5]])
    assert learning.handle(request, b"please call parker tonight")["ok"]
    rows = {row["corrected"]: row for row in memory.listing()}
    assert (rows["tonight"]["before"], rows["tonight"]["cut_before"]) == ("please call parker", True)
    assert (rows["tonight"]["after"], rows["tonight"]["cut_after"]) == ("", True)


@pytest.mark.parametrize("packet", [line(frames=25) + DATA, feedback("confirm", ["a"])])
def test_memory_only_refuses_reading(packet):
    sink = io.BytesIO()
    serve(None, io.BytesIO(packet), sink, Learning(memory=FakeMemory()), memory_only=True)
    assert json.loads(sink.getvalue().splitlines()[-1]) == {"error": "Invalid or interrupted capture."}


@pytest.mark.parametrize("header", [
    dict(frames=25, preview=True, learn=True), dict(frames=25, learn=1), dict(frames=25, learn="true"),
    dict(feedback="other", readings=["a"], bytes=0), dict(feedback="confirm", readings=[], bytes=0),
    dict(feedback="confirm", readings=["a"], bytes=3), dict(feedback="correct", readings=["a"], bytes=4097),
    dict(feedback="correct", readings=["a"], bytes=-1), dict(feedback="correct", readings=["a"], bytes=True),
    dict(feedback="correct", readings=[str(i) for i in range(9)], bytes=1),
    dict(feedback="correct", readings=["x" * 17], bytes=1), dict(feedback="correct", readings=["a", "a"], bytes=1),
    dict(feedback="correct", readings="a", bytes=1), dict(feedback="confirm", readings=["a"], frames=25),
    dict(memory="drop"), dict(memory="remove"), dict(memory="remove", id=3), dict(memory="list", id="a"),
    dict(memory=["list"]), dict(memory="list", offset=-1), dict(memory="list", offset=True),
    dict(memory="list", offset="1"), dict(memory="list", offset=10_001), dict(memory="clear", offset=0),
])
def test_invalid_learning_headers_stop(header):
    head = line(**header)
    source, sink = io.BytesIO(head + DATA), io.BytesIO()
    serve(None, source, sink, Learning(memory=FakeMemory()))
    assert source.tell() == len(head)
    assert json.loads(sink.getvalue().splitlines()[-1]) == {"error": "Invalid or interrupted capture."}


def test_truncated_feedback_stops():
    sink = io.BytesIO()
    serve(None, io.BytesIO(feedback("correct", ["a"], b"hello")[:-2]), sink, Learning(memory=FakeMemory()))
    assert "error" in json.loads(sink.getvalue().splitlines()[-1])


def test_memory_is_imported_lazily(tmp_path, monkeypatch):
    made = []
    monkeypatch.setitem(sys.modules, "corrections", SimpleNamespace(
        CorrectionMemory=lambda path: made.append(path) or FakeMemory(path)))
    path = tmp_path / "store" / "Corrections.json"
    serve(canned(), io.BytesIO(line(frames=25) + DATA), io.BytesIO(), Learning(path))
    assert not made and not path.parent.exists()
    serve(None, io.BytesIO(line(memory="list") * 2), io.BytesIO(), Learning(path))
    assert made == [path]


def test_missing_memory_module_keeps_serving(tmp_path, monkeypatch, capsys):
    monkeypatch.setitem(sys.modules, "corrections", None)

    def script(s):
        yield LEARN
        assert s.last()["text"] == "hi"
        yield feedback("confirm", [s.last()["reading"]])
        assert s.last() == {"ok": False, "learned": 0}
        yield line(memory="list")
        assert s.last() == {"entries": [], "total": 0}
        yield line(memory="clear")
        assert s.last() == {"ok": False}
        yield b""

    assert len(Script(canned("hi"), Learning(tmp_path / "c.json"), script).replies()) == 5


def test_learning_releases_pixels():
    refs = []

    class Payload(bytearray):
        pass

    class Source(io.BytesIO):
        def read(self, size=-1):
            payload = Payload(super().read(size))
            refs.append(weakref.ref(payload))
            return payload

        def readline(self, size=-1):
            assert all(r() is None for r in refs)
            return super().readline(size)

    serve(live([("one", -.5), ("two", -.9)]), Source(LEARN * 2), io.BytesIO(), Learning(memory=FakeMemory()))
    assert len(refs) == 2


def test_cli_accepts_corrections_path(monkeypatch, tmp_path):
    seen = []
    monkeypatch.setattr(sys, "argv", ["runner.py", "--corrections", str(tmp_path / "c.json")])
    monkeypatch.setattr(runner, "LiveReader", lambda root: SimpleNamespace(idle=lambda: None))
    monkeypatch.setattr(runner, "serve", lambda reader, source, sink, learning: seen.append(learning.path))
    monkeypatch.setattr(sys, "stdin", SimpleNamespace(fileno=lambda: 0))
    monkeypatch.setattr(sys, "stdout", SimpleNamespace(buffer=None))
    runner.main()
    assert seen == [tmp_path / "c.json"]


def test_proposals_start_from_the_likely_winner():
    beam = [("one", -.50), ("two", -.51), ("three", -.52), ("four", -.53)]
    reader = live(beam, forced={"fixed": -.6}, language={"four": -1.0})
    memory = FakeMemory(fixes={"four": "fixed"})
    assert reader.read(*views(), memory).text == "fixed"
    assert memory.calls[0] == ("propose", "four")


def test_weaker_candidates_are_only_a_fallback():
    beam = [("one", -.5), ("two", -.6)]
    reader = live(beam)
    reader.read(*views(), FakeMemory(fixes={"one": "uno", "two": "dos"}))
    assert reader.scored[0][1] == ["uno"]
    reader = live(beam)
    reader.read(*views(), FakeMemory(fixes={"two": "dos"}))
    assert reader.scored[0][1] == ["dos"]
    memory = FakeMemory(fixes={"x": "y"})
    memory.propose = lambda text, features: [f"{text} {i}" for i in range(9)] + [None]
    reader = live(beam)
    reader.read(*views(), memory)
    assert len(reader.scored[0][1]) == runner.MAX_PROPOSALS
