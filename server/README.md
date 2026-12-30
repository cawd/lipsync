# LipSync server

The iPhone sends a completed utterance to this single-user FastAPI service. The Mac runs the model. The keyboard receives only the final text and up to two alternatives. The service accepts one utterance at a time for inference. Use one Uvicorn worker to keep the model warm.

## Test the connection without weights

From the repository root, install [uv](https://docs.astral.sh/uv/getting-started/installation/) if necessary (`brew install uv`). Then run these commands in one shell.

```sh
cd server
uv venv --python 3.12
uv pip install -r requirements.txt pytest
export LIPSYNC_TOKEN="$(openssl rand -hex 24)"
printf '%s' "$LIPSYNC_TOKEN" | pbcopy
.venv/bin/uvicorn app:app --host 127.0.0.1 --port 8765
```

The token is in your Mac clipboard. Paste it into the app using Universal Clipboard or transfer it privately. Keep this shell open so the token stays the same. The loopback address supports local tests. To connect from an iPhone, stop Uvicorn with Control-C and replace `127.0.0.1` with the Mac's Tailscale IPv4 address, available in Tailscale or via `tailscale ip -4`. In LipSync, use `http://<Mac-Tailscale-IP>:8765`. Both devices must have access to the same tailnet. For a local network instead, use the Mac’s Wi-Fi address on both sides. Plain HTTP on Wi-Fi exposes clips, text, and the token to the network. Keep the server off the public internet.

Without `LIPSYNC_MODEL`, decoding returns fixed **[Demo]** text with `mock: true`. Calibration still records real clips. Setting an invalid model path fails startup. The app never substitutes demo text for a failed model inference.

## Install the English visual model

Run the following from `server/`, leaving `LIPSYNC_TOKEN` set. The setup helper installs the pinned upstream source and fetches the visual checkpoint (about 1 GB). See [Auto-AVSR's model zoo](https://github.com/mpc001/auto_avsr#model-zoo) for pretrained model terms and dataset restrictions. No checkpoints are bundled in Git.

```sh
uv pip install -r requirements-model.txt
../scripts/setup-model.sh
export LIPSYNC_MODEL="$PWD/models/vsr_trlrs2lrs3vox2avsp_base.pth"
.venv/bin/uvicorn app:app --host "$(tailscale ip -4)" --port 8765
```

If the Tailscale CLI is unavailable, type the Mac’s Tailscale IPv4 address in place of `"$(tailscale ip -4)"`. Use the same address for **Test connection**. With the visual checkpoint loaded, `GET /health` should report `"mock": false`. A model load can take a few seconds before requests succeed.

### Manual model setup

For a fresh checkout, run these commands from `server/` instead of the setup helper.

```sh
mkdir -p vendor models
git clone https://github.com/mpc001/auto_avsr.git vendor/auto_avsr
git -C vendor/auto_avsr checkout 182b62837773ab01052d4ac21ef1d2203ea7d267
```

Download [vsr_trlrs2lrs3vox2avsp_base.pth](https://drive.google.com/file/d/1r1kx7l9sWnDOCnaFHIGvOtzuhFyFA88_/view) to `server/models/`. Check that `md5 -q models/vsr_trlrs2lrs3vox2avsp_base.pth` gives `49f770f2c0d8b8d769347ee47ed1648f` on macOS. Then use the same `export LIPSYNC_MODEL` and Uvicorn commands above. Set `AUTO_AVSR_ROOT` to use another location for that pinned source. The model path must point to an upstream state dictionary. A Drive HTML quota page saved with a .pth suffix will fail to load.

### Optional whisper fusion

Run `../scripts/setup-model.sh --audio` or download [asr_trlrs3vox2_base.pth](https://drive.google.com/file/d/1YN9lwZN6iWn2qNQRpfpGpnf2r6ZTQqVT/view) to `models/` (upstream MD5 prefix `f0c5c`). If unavailable, [asr_trlrs3_base.pth](https://drive.google.com/file/d/1IBMkI7XyZo8mF3rz109rXrMH7MyxRuiY/view) also works (prefix `8af72`). Drive may temporarily limit either download. Use whichever file downloaded successfully.

```sh
export LIPSYNC_AUDIO_MODEL="$PWD/models/asr_trlrs3vox2_base.pth"
# If you downloaded the other checkpoint, use models/asr_trlrs3_base.pth above.
```

Restart Uvicorn with both model variables set. Confirm `"audio": true` in `/health`, then enable Whisper on the phone. A real video-only server rejects uploaded whisper audio with an actionable error. Silence or too little audio leaves the visual ranking unchanged.

The visual path normalizes 88×88 crops using the [upstream test transform](https://github.com/mpc001/auto_avsr/blob/182b62837773ab01052d4ac21ef1d2203ea7d267/datamodule/transforms.py). It searches six beams using the upstream ESPnet decoder and CTC scorer, then keeps up to three distinct hypotheses. Whisper mode scores those token sequences against audio CTC probabilities and combines the scores with the visual beam scores. This is late fusion. It cannot supply a word missing from all visual hypotheses. The audio model was trained for speech and may struggle with faint whispers.

## Optional language model

For local Apple Intelligence on macOS 26 or later, run `../scripts/build-cleaner.sh` from this directory before starting the server. Run `models/LipSyncClean --available` to check availability. The server uses this executable automatically when supported. It reuses the process with a fresh local model session per final decode. Preview requests and explicit corrections bypass cleanup. To disable it, move the executable out of `models/` and restart. Configuring both external variables takes precedence.

Set both variables below to enable a chat-completions endpoint. Here is an example for an already running local model. Choose a model installed on your Mac.

```sh
export LIPSYNC_LLM_URL=http://127.0.0.1:11434/v1/chat/completions
export LIPSYNC_LLM_MODEL=qwen3:4b
```

Restart Uvicorn. Set `LIPSYNC_LLM_KEY` only if that service requires a bearer token. The LLM receives the candidate strings and, if enabled on iPhone, up to 240 preceding characters. A nonlocal URL sends these to that provider. LipSync sends neither audio nor crops to the LLM. It accepts a candidate selection with capitalization and punctuation changes, rejecting invented words. Timeout, invalid output, or a missing configuration keeps the beam ranking.

## Calibrate and evaluate

In LipSync, read the 24 prompts silently in three groups of eight, changing lighting at the prompts. Allow about 5–8 minutes. Hold each sentence until you finish mouthing it, then release. A failed upload retries the same slot. Safari and the native app check saved clips on the authenticated Mac. A retake replaces the selected slot.

When all 24 are saved, tap **Train on Mac** and view the progress and word error totals in Calibration. To run the trainer manually, use these commands from `server/` while the server is stopped so two trainers cannot run at once.

```sh
export LIPSYNC_MODEL="$PWD/models/vsr_trlrs2lrs3vox2avsp_base.pth"
.venv/bin/python train.py --speaker parker
```

Use the same `LIPSYNC_DATA` setting as Uvicorn if customized. The trainer freezes the stock network, caches visual features, and fits a rank-8 LoRA update to the visual projection using joint CTC and teacher-forced attention loss. Sentences 4, 8, 12, 16, 20 and 24 are held out. The script compares word errors on those six clips with the same visual beam search, excluding the LLM and microphone. It activates the candidate only if it strictly beats stock and any better existing adapter. Otherwise it keeps the best qualifying prior adapter or uses stock. The server picks up the selected adapter on the next request. Six test phrases provide a small personal check. They cannot establish accuracy for general conversation.

### Learn from corrections

During ordinary decoding the server does not keep the uploaded message. Large uploads can temporarily spool to disk. **Correct → Save & learn** explicitly saves the latest visual clip, normalized source phrase and edited text in `data/parker/corrections.sqlite3`. It never saves whisper audio or preceding text. Submitting the same recording again replaces its label. Whole-phrase preferences apply immediately after beam ranking. An exact match to an alternate can suggest a correction without replacing the top guess. Text-only preferences do not enter training.

With complete calibration, every save starts training or queues a single follow-up if another job is running. Each job considers the most recent 48 corrected clips alongside the original 18. The trainer skips clips that cannot fit their labels, duplicates of held-out video, and phrases matching held-out text. The six evaluation clips are unchanged and the evaluator bypasses personal text preferences. Retraining can take longer as examples accumulate. You can continue decoding during training.

### Native Mac learning archive

The native Mac app keeps explicitly saved recordings under `~/Library/Application Support/LipSync/Learning/parker`. An unchanged transcript marked correct contributes a **confirmed** example. Only **corrected** examples enter correction replay, phrase preferences, and name alignment. Each video has one current label. A later correction supersedes a confirmation and preserves the original capture metadata. A delayed confirmation cannot undo a correction.

The archive keeps older clips beyond the rolling training window. On the Mac, each pass considers the newest 48 videos of each kind. It uses up to 24 valid confirmations alongside corrections, with a combined cap of 48 extra examples. Corrections fill unused slots. Calibration videos and normalized matches to the six validation phrases are excluded from the extra examples. The same word-error gate controls adapter replacement.

To export an offline snapshot explicitly, wait for the native app to finish saving and run this command from `server/`. Choose a new folder on a private local volume outside the archive. The command does not upload anything, delete any clips, or replace an existing destination.

```sh
.venv/bin/python export_dataset.py "$HOME/LipSync-training-set" --seed 42
```

Use `--source PATH` to read a different speaker directory. The export includes the calibration clips and all saved labeled videos, excluding text-only preferences and unsaved recordings. Treat the output as sensitive. Each `clips/<sha256>.gray` stores consecutive row-major 88×88 byte frames at 25 fps. The UTF-8 `manifest.jsonl` records the phrase, kind, split, path, digest, frame count and duration per unique video. Feedback includes original text, capture time, session ID and mode when available. Legacy metadata may be null. Duplicate calibration and feedback clips share a file with additional labels in `otherLabels`. The `dataset.json` summary lists totals and the seed.

The exporter holds together all clips linked by a shared session or normalized phrase, even through other clips. Groups touching a reserved calibration prompt go to validation. Other groups with missing session IDs stay in training. For the remaining independent groups it aims for an 80/10/10 train, validation and test split by group count. A small or highly connected archive may have no independent test group. Identical inputs and seed reproduce the split. Keep the exported manifest fixed for comparisons across models. Evaluate a model trained from scratch or from stock weights to avoid exposure to examples via a previously trained personal adapter.

### Offline adaptation study

From `server/`, run `.venv/bin/python transfer_study.py` to compare rank-8 projection adapters using the native Mac archive, current personal adapter and installed stock checkpoint. It runs locally with three PyTorch threads and does not change the app or archive. Each trial starts from stock with seed 42. The study compares two and four passes at learning rates 0.0005, 0.001 and 0.0015 on the 18 training prompts.

The script selects by mean word error rate over distinct correction phrases, averaging repetitions within each phrase. It excludes calibration video and phrase matches. Those corrections are a small set of known failures. The active adapter may already have seen them. The selected setting refits from stock with the eligible corrections, writes a private temporary adapter and projection, then compares the challenger, active and stock readers on the six reserved clips. The study never promotes weights. Keep the temporary folder private.

The private output folder includes `report.json` with the trial scores, selected settings, validation results and SHA-256 digests of the two candidate files. To check a chosen setting on the original three training-only folds, run `.venv/bin/python transfer_study.py --folds 0.0015 --epochs 4` with its learning rate and pass count. Each fold fits 12 of the 18 training prompts and scores six others. Both studies use the raw PyTorch reader without text preferences, vocabulary hints or cleanup.

### Back up or recover calibration

The 24 labeled visual clips are `data/parker/00.clip` through `23.clip`. The active adapter, if any, is `adapter.pt`. Set `LIPSYNC_DATA` to the same absolute parent directory for serving, training, and recovery. To create a separate snapshot, run this from `server/` when no clips are being replaced.

```sh
.venv/bin/python archive.py save
```

The command prints a dated directory under `~/Library/Application Support/LipSync/Calibration/`. Snapshots contain the 24 clips and SHA-256 checksums. They exclude credentials, later corrections, and model weights. Both copies are on this Mac. For protection against disk loss use a private encrypted backup. On a fresh checkout with the server stopped, substitute the printed folder name below.

```sh
snapshot="$HOME/Library/Application Support/LipSync/Calibration/YYYY-MM-DD_HHMMSS"
.venv/bin/python archive.py verify "$snapshot"
.venv/bin/python archive.py restore "$snapshot"
```

Restore verifies the clips and labels before copying them. It refuses to replace an existing speaker directory. To erase all local training data, stop the server and remove the speaker folder and any snapshots separately.

## Tests and wire format

```sh
.venv/bin/python -m pytest -q
# With requirements-model.txt and the pinned upstream checkout installed:
LIPSYNC_TEST_MODEL=1 .venv/bin/python -m pytest -q
```

The second run also exercises the full video and audio architectures using random weights, backpropagation, and the activation gate. It requires no checkpoint download. Run `../scripts/test-integration.sh` on a Mac to exercise the Swift client against an authenticated throwaway server.

All requests use `Authorization: Bearer <LIPSYNC_TOKEN>` when configured. Leaving the variable empty disables authentication. Uploads use `multipart/form-data` with Content-Length and a 3,600,000-byte request limit. Calibration status, training and corrections require a configured token. Training and corrections require a real model.

| Endpoint | Input | Output |
|---|---|---|
| GET /health | None | status, mock, audio, cleanup, cleanup_backend |
| POST /v1/preview | frames, optional speaker | Authenticated draft from at most 100 frames. Returns empty text if busy. |
| POST /v1/decode | frames, optional audio, context and speaker | text, alternatives, mock, optional original |
| POST /v1/calibrate | frames, index (0–23), phrase, optional speaker | saved index |
| GET /v1/calibration | None | prompts, saved indices, running, message, result, adapter |
| POST /v1/train | Empty body | running |
| POST /v1/correct | frames, phrase, original (both 1–240 characters) | saved, training (started, queued, saved) |

The frames part is a binary file of 5–375 consecutive grayscale frames at 25 fps, 88×88 unsigned bytes each, row-major. Optional audio is mono little-endian PCM16 at 16 kHz, maximum 15 seconds. Speaker defaults to `parker`.
