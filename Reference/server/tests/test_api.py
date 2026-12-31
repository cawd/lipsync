import asyncio
import json
import sys
import threading
import time
from types import SimpleNamespace

import httpx
import pytest

import cleanup
import samples
from train import split, word_errors


VIDEO = bytes(samples.FRAME_BYTES * 5)


@pytest.fixture(autouse=True)
def clean_server(monkeypatch, tmp_path):
    for key in ("MODEL", "AUDIO_MODEL", "TOKEN", "LLM_URL", "LLM_KEY", "LLM_MODEL"):
        monkeypatch.delenv("LIPSYNC_" + key, raising=False)
    monkeypatch.setenv("LIPSYNC_DATA", str(tmp_path))
    monkeypatch.setattr("app.CLEANER_PATH", tmp_path / "LipSyncClean")


def client():
    from app import create_app
    app = create_app()

    def request(path="/v1/decode", frames=VIDEO, audio=None, headers=None, **fields):
        async def send():
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://test") as c:
                if path in ("/health", "/v1/calibration"):
                    return await c.get(path, headers=headers)
                if path == "/v1/train":
                    return await c.post(path, headers=headers, content=b"")
                files = {"frames": ("frames.gray", frames)}
                if audio is not None:
                    files["audio"] = ("audio.pcm", audio)
                return await c.post(path, files=files, data=fields, headers=headers)

        return asyncio.run(send())
    return request


def test_mock_never_saves_messages(tmp_path):
    send = client()
    assert send("/health").json()["mock"] is True
    result = send(context="private", audio=bytes(6400)).json()
    assert result["mock"] and result["text"].startswith("[Demo]")
    assert len(result["alternatives"]) == 2
    assert not list(tmp_path.iterdir())


def test_bearer_auth_precedes_upload(monkeypatch):
    monkeypatch.setenv("LIPSYNC_TOKEN", "secret")
    send = client()
    for path in ("/health", "/v1/decode", "/v1/calibrate", "/v1/preview"):
        assert send(path).status_code == 401
    assert send(headers={"Authorization": "Bearer secret"}).status_code == 200


@pytest.mark.parametrize("fields, expected", [
    ({"frames": VIDEO[:-1]}, 422),
    ({"frames": VIDEO + b"a"}, 422),
    ({"frames": VIDEO * 76}, 422),
    ({"audio": b"1"}, 422),
    ({"audio": bytes(480002)}, 422),
    ({"speaker": "../oops"}, 422),
    ({"frames": bytes(3_600_001)}, 413),
])
def test_invalid_inputs(fields, expected):
    assert client()(**fields).status_code == expected


def test_calibration_is_retryable_and_visual_only(tmp_path):
    send = client()
    path = "/v1/calibrate"
    assert send(path, phrase="A", index=24).status_code == 422
    assert send(path, phrase=" ", index=0).status_code == 422
    for i in range(24):
        assert send(path, phrase=f"Sentence {i}", index=i, audio=bytes(6400)).status_code == 200
    assert send(path, phrase="Replacement", index=0).status_code == 200
    clips = samples.load_samples("parker")
    assert clips[0] == ("Replacement", VIDEO)
    assert len(list((tmp_path / "parker").iterdir())) == 24
    assert send(path, phrase="Replacement", index=1).status_code == 200
    with pytest.raises(ValueError, match="unique"):
        samples.load_samples("parker")


def test_no_fake_fallback_on_real_errors(monkeypatch):
    class Broken:
        audio = None

        def decode(self, *_):
            raise RuntimeError("broken")

    monkeypatch.setenv("LIPSYNC_MODEL", "test")
    monkeypatch.setitem(sys.modules, "avsr", SimpleNamespace(Recognizer=Broken))
    send = client()
    assert not send("/health").json()["mock"]
    assert send(audio=bytes(6400)).status_code == 409
    assert send().status_code == 503


def test_cleanup_preserves_words_and_limits_context(monkeypatch):
    beams = ["Meet me", "Beat me", "Meet them"]
    monkeypatch.setenv("LIPSYNC_LLM_URL", "http://local/v1/chat/completions")
    monkeypatch.setenv("LIPSYNC_LLM_MODEL", "test")

    def respond(url, **kwargs):
        body = json.loads(kwargs["json"]["messages"][1]["content"])
        assert body == {"preceding": "x" * 240, "hypotheses": beams}
        content = json.dumps({"text": choice})
        return httpx.Response(200, request=httpx.Request("POST", url),
                              json={"choices": [{"message": {"content": content}}]})

    monkeypatch.setattr(httpx, "post", respond)
    choice = "Beat me!"
    assert cleanup.rank(beams, "x" * 301) == ["Beat me!", "Meet me", "Meet them"]
    choice = "Made up words."
    assert cleanup.rank(beams, "x" * 301) == beams


def test_split_and_wer():
    train, test = split(range(24))
    assert len(train) == 18 and test == [3, 7, 11, 15, 19, 23]
    assert not set(train).intersection(test)
    assert word_errors("Meet me at FIVE.", "meet me at five") == 0
    assert word_errors("Meet me at five", "meet at six") == 2
    assert word_errors("Meet me", "") == 2


def test_training_requires_private_model():
    send = client()
    assert send("/v1/calibration").status_code == 403
    assert send("/v1/train").status_code == 403


def test_training_lifecycle(monkeypatch):
    import calibration

    monkeypatch.setenv("LIPSYNC_MODEL", "test")
    monkeypatch.setenv("LIPSYNC_TOKEN", "secret")
    monkeypatch.setitem(sys.modules, "avsr", SimpleNamespace(Recognizer=lambda: SimpleNamespace(audio=None)))
    entered, finish = threading.Event(), threading.Event()
    result = {"words": 41, "stock": 12, "candidate": 13, "active": 12, "selected": "stock"}

    def trainer(speaker, epochs, progress):
        assert speaker == "parker" and epochs == 4
        progress("Measuring")
        entered.set()
        assert finish.wait(5)
        return result

    monkeypatch.setattr(calibration, "train", trainer)
    send = client()
    headers = {"Authorization": "Bearer secret"}

    def status():
        return send("/v1/calibration", headers=headers).json()

    assert send("/v1/calibration").status_code == 401
    assert send("/v1/train").status_code == 401
    prompts = status()["prompts"]
    assert len(set(prompts)) == 24
    for i, phrase in enumerate(prompts):
        assert send("/v1/calibrate", headers=headers, index=i,
                    phrase=phrase if i else "Wrong phrase").status_code == 200
    assert status()["saved"] == list(range(1, 24))
    assert send("/v1/train", headers=headers).status_code == 409
    assert send("/v1/calibrate", headers=headers, index=0, phrase=prompts[0]).status_code == 200
    try:
        assert send("/v1/train", headers=headers).status_code == 202
        assert entered.wait(2)
        assert status()["running"] and status()["message"] == "Measuring"
        assert send("/v1/train", headers=headers).status_code == 409
        assert send("/v1/calibrate", headers=headers, index=0, phrase=prompts[0]).status_code == 409
    finally:
        finish.set()
    for _ in range(100):
        if not status()["running"]:
            break
        time.sleep(0.01)
    assert status()["result"] == result
    assert send("/v1/calibrate", headers=headers, index=0, phrase=prompts[0]).status_code == 200
    assert status()["result"] is None


def test_feedback_requires_real_private_server(monkeypatch):
    values = dict(original="My name is Marty", phrase="My name is Marc")
    assert client()("/v1/correct", **values).status_code == 403
    monkeypatch.setenv("LIPSYNC_TOKEN", "secret")
    send = client()
    assert send("/v1/correct", **values).status_code == 401
    assert send("/v1/correct", headers={"Authorization":"Bearer secret"}, **values).status_code == 403


def test_feedback_persists_and_preserves_raw_beam(monkeypatch, tmp_path):
    import corrections

    beams = ["Call martin now", "Call bart now", "Call me now"]
    monkeypatch.setenv("LIPSYNC_MODEL", "test")
    monkeypatch.setenv("LIPSYNC_TOKEN", "secret")
    monkeypatch.setitem(sys.modules, "avsr", SimpleNamespace(Recognizer=lambda:
        SimpleNamespace(audio=None, decode=lambda *_: beams)))
    send = client()
    headers = {"Authorization": "Bearer secret"}
    assert send(headers=headers).json()["text"] == beams[0]
    assert not list(tmp_path.iterdir())
    def correct(text, **kwargs):
        return send("/v1/correct", headers=headers, phrase=text, original=beams[0], **kwargs)

    assert correct("  ").status_code == 422
    assert correct("yes", frames=VIDEO[:-1]).status_code == 422
    assert correct("yes", speaker="other").status_code == 422
    assert not list(tmp_path.iterdir())
    for _ in range(2):
        assert correct("Call Parker now").json() == {"saved": True, "training": "saved"}
    assert corrections.training_samples("parker") == [("Call Parker now", VIDEO)]
    assert client()(headers=headers).json() == {
        "text":"Call Parker now", "original":beams[0], "alternatives":beams[:2], "mock":False}
    assert send(headers=headers, speaker="other").json()["text"] == beams[0]
    assert corrections.personalize("parker", ["Answer Martin"])[0] == "Answer Martin"
    assert corrections.personalize("parker", ["New phrase", "Call Martin now!"]) == [
        "New phrase", "Call Parker now", "Call Martin now!"]
    assert correct("Call Mark now").status_code == 200
    assert corrections.training_samples("parker") == [("Call Mark now", VIDEO)]
    assert correct(beams[0]).status_code == 200
    assert send(headers=headers).json()["text"] == beams[0]
    corrections.remember("parker", "My name is Marty", "My name is Marc")
    assert corrections.personalize("parker", ["MY NAME IS MARTY."])[0] == "My name is Marc"
    assert corrections.training_samples("parker") == [(beams[0], VIDEO)]


def test_preview_auth_limits_and_busy_skip(monkeypatch, tmp_path):
    assert client()("/v1/preview").status_code == 403
    calls = []
    started, release = threading.Event(), threading.Event()

    def slow_decode(*_):
        started.set()
        assert release.wait(5)
        return ["Done"]

    def preview(video, speaker):
        calls.append((len(video), speaker))
        return "Still typing"

    monkeypatch.setenv("LIPSYNC_MODEL", "test")
    monkeypatch.setenv("LIPSYNC_TOKEN", "secret")
    monkeypatch.setitem(sys.modules, "avsr", SimpleNamespace(Recognizer=lambda:
        SimpleNamespace(audio=None, decode=slow_decode, preview=preview)))
    send = client()
    headers = {"Authorization": "Bearer secret"}
    assert send("/v1/preview").status_code == 401
    assert send("/v1/preview", frames=VIDEO[:-1], headers=headers).status_code == 422
    assert send("/v1/preview", frames=bytes(samples.FRAME_BYTES * 101), headers=headers).status_code == 413
    assert send("/v1/preview", frames=bytes(900000), headers=headers).status_code == 413
    assert send("/v1/preview", frames=VIDEO * 20, headers=headers).json() == {"text": "Still typing"}
    worker = threading.Thread(target=send, kwargs={"headers": headers})
    worker.start()
    try:
        assert started.wait(2)
        assert send("/v1/preview", headers=headers).json() == {"text": ""}
    finally:
        release.set()
        worker.join()
    assert calls == [(samples.FRAME_BYTES * 100, "parker")]
    assert not list(tmp_path.iterdir())


def _stub_cleaner(tmp_path):
    path = tmp_path / "LipSyncClean"
    path.write_text(f"#!{sys.executable}\n" + """
import json, os, sys, time
if '--available' in sys.argv:
    sys.exit(0)
for line in sys.stdin:
    request = json.loads(line)
    raw = request['text']
    if raw == 'stall':
        time.sleep(5)
    if raw == 'exit':
        sys.exit(1)
    if raw == 'invalid':
        print('bad json', flush=True)
        continue
    if raw == 'oversize':
        print('x' * 100000, flush=True)
        continue
    print(json.dumps(dict(request, text=raw + '.', original='different' if raw == 'wrong' else raw,
                          alternatives=[raw])), flush=True)
""")
    path.chmod(0o700)
    return path


def test_reusable_cleaner_timeout_cancellation_and_recovery(tmp_path):
    from app import AppleCleaner

    def item(text):
        return {"text": text, "alternatives": [], "mock": False}

    async def run():
        cleaner = AppleCleaner(_stub_cleaner(tmp_path), timeout=0.5)
        assert cleaner.process is None
        try:
            assert (await cleaner.clean(item("first")))["text"] == "first."
            initial = cleaner.process
            assert (await cleaner.clean(item("second")))["text"] == "second."
            assert cleaner.process is initial
            for value in ("stall", "exit", "invalid", "wrong", "oversize"):
                assert await cleaner.clean(item(value)) == item(value)
                assert cleaner.process is None
            assert (await cleaner.clean(item("after")))["text"] == "after."
            pending = asyncio.create_task(cleaner.clean(item("stall")))
            await asyncio.sleep(0.01)
            assert await cleaner.clean(item("busy")) == item("busy")
            pending.cancel()
            with pytest.raises(asyncio.CancelledError):
                await pending
            assert cleaner.process is None
            assert (await cleaner.clean(item("new")))["text"] == "new."
        finally:
            await cleaner.close()

    asyncio.run(run())


def test_local_cleanup_only_for_unpersonalized_final_decodes(monkeypatch, tmp_path):
    import app
    import corrections

    monkeypatch.setenv("LIPSYNC_MODEL", "test")
    monkeypatch.setenv("LIPSYNC_TOKEN", "secret")
    monkeypatch.setitem(sys.modules, "avsr", SimpleNamespace(Recognizer=lambda:
        SimpleNamespace(audio=None, decode=lambda *_: ["Meet now"], preview=lambda *_: "Draft")))
    _stub_cleaner(tmp_path)
    backend = app.create_app()
    auth = {"Authorization": "Bearer secret"}

    async def run():
        async with backend.router.lifespan_context(backend):
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=backend),
                                         base_url="http://test", headers=auth) as c:
                status = (await c.get("/health")).json()
                assert status["cleanup"] and status["cleanup_backend"] == "apple"
                files = {"frames": ("frames.gray", VIDEO)}
                assert (await c.post("/v1/preview", files=files)).json() == {"text": "Draft"}
                out = (await c.post("/v1/decode", files=files)).json()
                assert out == {"text": "Meet now.", "alternatives": ["Meet now"],
                               "original": "Meet now", "mock": False}
                corrections.remember("parker", "Meet now", "Meet tomorrow")
                out = (await c.post("/v1/decode", files=files)).json()
                assert out["text"] == "Meet tomorrow"
                assert out["original"] == "Meet now"
                corrections.remember("parker", "Meet now", "Meet now")
                out = (await c.post("/v1/decode", files=files)).json()
                assert out["text"] == "Meet now"

    asyncio.run(run())
    monkeypatch.setenv("LIPSYNC_LLM_URL", "http://unused")
    monkeypatch.setenv("LIPSYNC_LLM_MODEL", "stub")
    monkeypatch.setattr(app, "rank", lambda beams, context: ["External"])
    send = client()
    assert send("/health", headers=auth).json()["cleanup_backend"] == "external"
    assert send(headers=auth).json()["text"] == "External"
