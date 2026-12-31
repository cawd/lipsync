"""One private training job per Mac. Inference continues on the current weights."""

import json
import logging
import threading
from pathlib import Path

from samples import atomic_writer, save_sample, speaker_dir
from train import train

PROMPTS = json.loads(Path(__file__).with_name("prompts.json").read_text())
SPEAKER = "parker"


class Calibration:
    def __init__(self):
        self.lock = threading.Lock()
        self.running = False
        self._corrections_pending = False
        self.message = ""
        self.result = None
        self.report = speaker_dir(SPEAKER) / "training-result.json"
        if self.report.is_file() and len(self._saved()) == len(PROMPTS):
            try:
                last = json.loads(self.report.read_text())
                self.message, self.result = last["message"], last["result"]
            except (OSError, ValueError, KeyError, TypeError):
                logging.warning("Could not load the previous calibration report.")

    def _saved(self):
        saved = []
        folder = speaker_dir(SPEAKER)
        for index, expected in enumerate(PROMPTS):
            path = folder / f"{index:02}.clip"
            if path.exists():
                with path.open("rb") as f:
                    if f.readline(1024).strip() == expected.encode():
                        saved.append(index)
        return saved

    def status(self):
        with self.lock:
            folder = speaker_dir(SPEAKER)
            saved = self._saved()
            return {"prompts": PROMPTS, "saved": saved, "running": self.running,
                    "message": self.message, "result": self.result,
                    "adapter": (folder / "adapter.pt").is_file()}

    def save(self, speaker, index, phrase, video):
        with self.lock:
            if speaker == SPEAKER and self.running:
                raise RuntimeError("Training is in progress. Wait before recording again.")
            save_sample(speaker, index, phrase, video)
            if speaker == SPEAKER:
                self.message, self.result = "", None
                self.report.unlink(missing_ok=True)

    def start(self):
        with self.lock:
            if self.running:
                raise RuntimeError("Training is already running.")
            if len(self._saved()) != len(PROMPTS):
                raise ValueError("Finish recording all 24 sentences first.")
            self._start_locked()

    def correction_saved(self):
        """Schedule training only after a correction is on disk and calibration is complete."""
        with self.lock:
            if self.running:
                # The next pass reads every saved correction, so a single flag
                # covers any number of edits since the current pass began.
                self._corrections_pending = True
                return "queued"
            if len(self._saved()) != len(PROMPTS):
                return "saved"
            self._start_locked()
            return "started"

    def _start_locked(self):
        self.running, self.message, self.result = True, "Starting training on your Mac", None
        try:
            threading.Thread(target=self._run, name="speaker-training", daemon=True).start()
        except RuntimeError:
            self.running, self.message = False, "Could not start training. Please retry."
            raise

    def _progress(self, message):
        with self.lock:
            self.message = message

    def _run(self):
        while True:
            message, result = self._train_once()
            with self.lock:
                if not self._corrections_pending:
                    self.running, self.message, self.result = False, message, result
                    return
                self._corrections_pending = False
                self.message = "Updating with your latest corrections"

    def _train_once(self):
        result = None
        try:
            result = train(SPEAKER, 4, self._progress)
            message = {"new": "New personal model active", "previous": "Previous personal model retained",
                       "stock": "Stock model retained"}[result["selected"]]
        except ValueError as exc:
            message = str(exc)
        except Exception:
            logging.exception("Speaker training failed")
            message = "Training failed. Check the Mac server log and retry."
        if result is not None:
            try:
                with atomic_writer(self.report) as out:
                    out.write(json.dumps({"message": message, "result": result}).encode())
            except OSError:
                logging.warning("Could not save calibration report.")
        return message, result
