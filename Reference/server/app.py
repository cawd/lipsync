"""LipSync's single-user Mac inference service. Run with uvicorn app:app."""

import asyncio
from contextlib import asynccontextmanager
import json
import logging
import os
from pathlib import Path
import secrets
import subprocess
import threading
from time import monotonic
from typing import Annotated

from fastapi import FastAPI, Form, HTTPException, Request, UploadFile
from fastapi.concurrency import run_in_threadpool
from fastapi.responses import JSONResponse

from calibration import Calibration, SPEAKER
from corrections import remember, personalize
from cleanup import rank
from samples import FRAME_BYTES, SAMPLE_COUNT, SPEAKER_PATTERN, validate_frames

Speaker = Annotated[str, Form(pattern=SPEAKER_PATTERN)]
MAX_REQUEST = 3_600_000  # 375 frames + 15 s of PCM with room for multipart headers
MAX_PREVIEW = 100 * FRAME_BYTES
CLEANER_PATH = Path(__file__).resolve().parent / "models/LipSyncClean"


class AppleCleaner:
    """One newline-delimited JSON exchange at a time, on the server event loop."""

    def __init__(self, path: Path, timeout=1.8):
        self.path = path
        self.timeout = timeout
        self.process = None
        self.busy = asyncio.Lock()
        self.probe_until = 0
        self.available = False

    def installed(self):
        return self.path.is_file() and os.access(self.path, os.X_OK)

    def probe(self):
        if not self.installed():
            return False
        if monotonic() >= self.probe_until:
            try:
                status = subprocess.run(
                    [self.path, "--available"], timeout=self.timeout, stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
                self.available = status.returncode == 0
            except (OSError, subprocess.TimeoutExpired):
                self.available = False
            self.probe_until = monotonic() + 30
        return self.available

    async def close(self):
        child, self.process = self.process, None
        if child is not None:
            if child.returncode is None:
                try:
                    child.kill()
                except ProcessLookupError:
                    pass
            # Drain even oversized output so a paused pipe cannot hold up reaping.
            await child.communicate()

    async def clean(self, result):
        if result["mock"] or result.get("original") is not None or self.busy.locked() or not self.installed():
            return result
        async with self.busy:
            try:
                async with asyncio.timeout(self.timeout):
                    if self.process is None or self.process.returncode is not None:
                        self.process = await asyncio.create_subprocess_exec(
                            self.path, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                            stderr=asyncio.subprocess.DEVNULL, limit=16384,
                        )
                    child = self.process
                    child.stdin.write(json.dumps(result).encode() + b"\n")
                    await child.stdin.drain()
                    reply = json.loads(await child.stdout.readline())
                    if not isinstance(reply, dict) or reply.get("mock") is not False:
                        raise ValueError
                    if reply.get("text") == result["text"]:
                        return result
                    # A changed answer must identify the exact unmodified guess.
                    if reply.get("original") != result["text"] or not isinstance(reply.get("text"), str):
                        raise ValueError
                    text = reply["text"].strip()
                    if not text or not text.isprintable() or len(text) > 1024:
                        raise ValueError
                    choices = reply.get("alternatives")
                    if not isinstance(choices, list) or any(
                        c not in [result["text"], *result["alternatives"]] for c in choices
                    ):
                        raise ValueError
                    return {**result, "text": text, "original": result["text"],
                            "alternatives": [c for c in choices if c != text][:2]}
            except asyncio.CancelledError:
                await self.close()
                raise
            except (OSError, ValueError, RecursionError):
                # Discard the entire channel. Late bytes must never reach the next request.
                await self.close()
                return result


def read_clip(frames: UploadFile, audio: UploadFile | None):
    video = frames.file.read()
    sound = audio.file.read() if audio else b""
    try:
        validate_frames(video)
    except ValueError as exc:
        raise HTTPException(422, str(exc)) from exc
    if len(sound) % 2 or len(sound) > 16_000 * 2 * 15:
        raise HTTPException(422, "Send at most 15 seconds of mono PCM16 at 16 kHz.")
    return video, sound


def create_app():
    cleaner = AppleCleaner(CLEANER_PATH)
    external = bool(os.getenv("LIPSYNC_LLM_URL") and os.getenv("LIPSYNC_LLM_MODEL"))

    @asynccontextmanager
    async def lifespan(_app):
        try:
            yield
        finally:
            await cleaner.close()

    app = FastAPI(title="LipSync", docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan)
    token = os.getenv("LIPSYNC_TOKEN", "")
    recognizer = None
    if os.getenv("LIPSYNC_MODEL"):
        from avsr import Recognizer
        recognizer = Recognizer()
    elif os.getenv("LIPSYNC_AUDIO_MODEL"):
        raise RuntimeError("Set LIPSYNC_MODEL before adding audio.")
    model_lock = threading.Lock()
    calibration = Calibration()

    @app.middleware("http")
    async def authorize(request: Request, call_next):
        if token and not secrets.compare_digest(
            request.headers.get("authorization", "").encode(), f"Bearer {token}".encode()
        ):
            return JSONResponse({"detail": "Invalid LipSync token."}, 401)
        if request.method == "POST":
            size = request.headers.get("content-length", "")
            if not size.isdecimal() or "transfer-encoding" in request.headers:
                return JSONResponse({"detail": "Content-Length required."}, 411)
            limit = MAX_PREVIEW + 16384 if request.url.path == "/v1/preview" else MAX_REQUEST
            if len(size) > 8 or int(size) > limit:
                return JSONResponse({"detail": "Clip too large."}, 413)
        return await call_next(request)

    @app.get("/health")
    def health():
        backend = None
        if recognizer is not None:
            if external:
                backend = "external"
            elif cleaner.probe():
                backend = "apple"
        return {
            "status": "ok", "mock": recognizer is None,
            "audio": recognizer is not None and recognizer.audio is not None,
            "cleanup": backend is not None, "cleanup_backend": backend,
        }

    @app.post("/v1/preview")
    def preview(frames: UploadFile, speaker: Speaker = SPEAKER):
        if not token:
            raise HTTPException(403, "Set LIPSYNC_TOKEN to use live previews.")
        if frames.size is not None and frames.size > MAX_PREVIEW:
            raise HTTPException(413, "Send at most the last 100 frames.")
        video, _ = read_clip(frames, None)
        if recognizer is None or not model_lock.acquire(blocking=False):
            return {"text": ""}
        try:
            return {"text": recognizer.preview(video, speaker)}
        except Exception as exc:
            raise HTTPException(503, "Preview unavailable.") from exc
        finally:
            model_lock.release()

    def decode_clip(frames, audio, context, speaker):
        video, sound = read_clip(frames, audio)
        if recognizer is None:
            beams = ["[Demo] See you soon.", "[Demo] See you later.", "[Demo] See you there."]
        else:
            if sound and recognizer.audio is None:
                raise HTTPException(409, "Turn off whisper mode or configure LIPSYNC_AUDIO_MODEL on the Mac.")
            try:
                # ESPnet's prefix scorer carries mutable state for the current utterance.
                with model_lock:
                    beams = recognizer.decode(video, sound, speaker)
            except Exception as exc:
                logging.exception("Auto-AVSR decode failed")
                raise HTTPException(503, "Auto-AVSR failed. Check the Mac log.") from exc
            if not beams:
                raise HTTPException(422, "No words detected. Try again facing the camera.")
            if external:
                beams = rank(beams, context)
        unpersonalized = beams
        original = beams[0]
        if recognizer is not None and token:
            beams = personalize(speaker, beams)
        result = {"text": beams[0], "alternatives": beams[1:3], "mock": recognizer is None}
        if beams[0] != original:
            result["original"] = original
        # personalize returns the original list only when there is no match.
        # Even a user-confirmed unchanged phrase takes priority over cleanup.
        return result, beams is not unpersonalized

    @app.post("/v1/decode")
    async def decode(
        frames: UploadFile, audio: UploadFile | None = None,
        context: Annotated[str, Form(max_length=2048)] = "", speaker: Speaker = "parker",
    ):
        result, personal = await run_in_threadpool(decode_clip, frames, audio, context, speaker)
        return result if external or personal else await cleaner.clean(result)

    @app.post("/v1/correct")
    def correct(
        frames: UploadFile,
        phrase: Annotated[str, Form(min_length=1, max_length=240)],
        original: Annotated[str, Form(min_length=1, max_length=240)],
        speaker: Speaker = SPEAKER,
    ):
        if not token or recognizer is None:
            raise HTTPException(403, "Corrections require authentication and a loaded visual model.")
        if speaker != SPEAKER:
            raise HTTPException(422, "Use the configured speaker for corrections.")
        video, _ = read_clip(frames, None)
        try:
            remember(speaker, original, phrase, video)
        except ValueError as exc:
            raise HTTPException(422, str(exc)) from exc
        return {"saved": True, "training": calibration.correction_saved()}

    @app.post("/v1/calibrate")
    def calibrate(
        frames: UploadFile, index: Annotated[int, Form(ge=0, lt=SAMPLE_COUNT)],
        phrase: Annotated[str, Form(min_length=1, max_length=240)],
        audio: UploadFile | None = None, speaker: Speaker = "parker",
    ):
        video, _ = read_clip(frames, audio)
        try:
            calibration.save(speaker, index, phrase, video)
        except RuntimeError as exc:
            raise HTTPException(409, str(exc)) from exc
        except ValueError as exc:
            raise HTTPException(422, str(exc)) from exc
        return {"saved": index}

    @app.get("/v1/calibration")
    def calibration_status():
        if not token:
            raise HTTPException(403, "Set LIPSYNC_TOKEN to access personal calibration.")
        return calibration.status()

    @app.post("/v1/train", status_code=202)
    def start_training():
        if not token or recognizer is None:
            raise HTTPException(403, "Training requires authentication and a loaded visual model.")
        try:
            calibration.start()
        except (RuntimeError, ValueError) as exc:
            raise HTTPException(409, str(exc)) from exc
        return {"running": True}

    return app


app = create_app()
