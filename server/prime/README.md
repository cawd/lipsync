# Public visual encoder pilot

For the frozen checkpoint list and replay instructions see [model recovery](../../docs/MODELS.md). Open the [archived training dashboard](../../models/results/training.html) locally. The historical public preparation scripts are in [initial sessions](corpus/prime-work/README.md) and [additional sessions](corpus/extra-work/README.md). Evaluation packages for [silent speech](environments/lipsync_silent/README.md) and [TaL](environments/lipsync_tal/README.md) include public scoring references. Keep those references away from fitting and decoding.

Use a dedicated GPU workspace containing only stock Auto-AVSR, the reviewed Python source, tokenizer and independently licensed public clips. Keep the personal projection, correction history and app data on the Mac. The pilot uses [SoniSpeech](https://doi.org/10.7298/xjjr-9m85) and [TaL](https://ultrasuite.github.io/data/tal_corpus/) under CC BY-NC 4.0 for research only. Keep SOURCE.txt with each derived collection and keep research checkpoints out of app releases.

Use Python 3.11+, PyTorch 2.6+, SentencePiece and NumPy. Run from the server directory. Each visual dataset here has a manifest.json array of objects with id and reference, plus one ID.gray file per entry at 88 × 88, 25 fps. Use disjoint normalized reference and frame hashes across training and validation. The paired test uses 650 additional SoniSpeech clips from 13 sessions of that speaker and one clip chosen by hash per 82 TaL speakers.

```sh
python -u prime/finetune.py --public-data-only --base base.pth --data public1248 \
  --output final --device cuda --layers all --train-projection --epochs 5 \
  --batch-size 8 --lr 0.00001 --log-every 2 --max-seconds 600 >final.jsonl
python prime/evaluate.py --public-data-only --base base.pth --data test \
  --run final --device cuda --batch-size 8 --loss >final.ctc
```

For an independent controlled trial, use a new output directory and add `--augment` for mirrored features and temporal masking, or `--word-risk 0.25` to add approximate minimum word error training from epoch two. The latter scores a reference and up to five distinct CTC hypotheses, marginalizes their alignments and minimizes posterior expected word error rate alongside the attention and CTC objectives. Validation loss always uses the original objective. The reference is available only during training and scoring. Training risk can exceed 1. Prime evaluation v0.2 separately rewards each clip with max(0, 1 − word errors / reference words) and records exact match. Corpus WER weights by word count and includes every insertion.

Use the 24 validation clips for checkpoint selection only. The pilot screened each trial by minimum greedy word errors with validation loss as tie-breaker. Export the candidate and check it in a copy of the macOS app with hidden references. The tracker reads aggregate data from runs.txt (one line per trial, for example `final 5 Full encoder · 1,248 clips`), trial.jsonl, trial.ctc, trialN.reader.json and Prime CLI receipts trialN.push. The optional locked.json carries the final GPU report plus a name.

```sh
.venv/bin/python prime/export_tuned.py /path/to/epoch-005.pt --output /tmp/final5.safetensors
.venv/bin/python prime/replay_tuned.py --data /path/to/test --model /tmp/final5.safetensors \
  --json /tmp/final5.reader.json --predictions /tmp/final5.pred
.venv/bin/python prime/eval_bundle.py --data /path/to/test --predictions /tmp/final5.pred \
  --model LipSync-MLX-final5 --output /tmp/final5-eval
.venv/bin/python prime/dashboard.py /path/to/metrics --follow
```

Select the export with the fewest native raw validation errors, breaking ties by exact matches. Run once on the GPU using the matching original checkpoint. Compare GPU stock and trial directly. These are greedy CTC results, separate from the Mac beam search.

```sh
python prime/locked_gpu.py --public-data-only --base base.pth --data locked \
  --checkpoint final/epoch-005.pt
```

For teams with [external run access](https://pypi.org/project/prime-runs/), install prime-runs and authenticate via the environment. The tracker can stream new logs or backfill completed trials. Set PRIME_TEAM_ID to the authorized team. For a new evaluation, pass the resulting run ID to the CLI. Without external access, omit --run-id and use independent evaluations. Select the same team in the CLI before publishing. The pilot's private environment is magical-test/lipsync-silent.

```sh
python prime/track_run.py --team-id "$PRIME_TEAM_ID" --epochs 5 --log final.jsonl --name 'LipSync 1248'
prime eval push /tmp/final5-eval --env magical-test/lipsync-silent --run-id "$RUN_ID"
```

## Multi-speaker study

The second pilot starts again from stock. Reserve the lowest-hash pilot recording per speaker, exclude its normalized transcript throughout, and remove common prompts. The remaining assignments use a deterministic hash of each speaker ID. The three partitions are disjoint by speaker, normalized prompt and clip digest. The original 5,000-clip benchmark used the same source material, so the 101 test clips are held out from this training and selection process, not a new external corpus.

From the server directory, package only the public TaL inputs using the paired inventory. Preserve the accompanying source notice. Transfer the resulting archive, stock model, and reviewed code only. Keep the rest of the paired directory on the Mac.

```sh
.venv/bin/python prime/speaker_split.py data/eval5k/inputs/tal data/eval5k/selection.json /tmp/study.tar
```

In a fresh GPU workspace with the server code, stock file named base.pth and the archive, run the following.

```sh
tar xf study.tar
python -B -u prime/multi_study.py --public-data-only --batch-size 6
```

The worker trains on 555 clips from 58 speakers. It scores stock and five checkpoints per trial on 97 clips from 12 other speakers. The three trials compare ordinary fine-tuning, expected word error training and mirrored features with time masking. Selection minimizes development word errors, breaking ties by validation loss. Only the selected model and stock are scored on the remaining 101 clips from 12 speakers. The paired interval resamples speakers. The GPU uses the same greedy CTC decoder for both models. None of these trials automatically updates a personal reader.

Append trial rows to runs.txt using the keys multibase, multirisk and multiview with five epochs each. Copy multi-test.json next to the per-trial JSONL and CTC logs for the final comparison. For Prime evaluation bundles, use `eval_bundle.py --tal` with the exact development manifest and the generated per-epoch predictions. Publish to the private magical-test/lipsync-tal environment.

The optional follow-up uses a six-candidate attention search followed by CTC rescoring. Compare stock and the locked checkpoint on the same inputs. The best-of-three count uses the reference to select a complete hypothesis for each clip. It is an optimistic bound on reranking those candidates. It does not bound a decoder that generates new text.

```sh
python -B prime/attention_eval.py --public-data-only --base base.pth \
  --checkpoint multiview/epoch-003.pt --data test --batch-size 8
```

Use `prime/average.py --public-data-only --trials multibase multirisk multiview` to evaluate equal-weight parameter averaging on the development set only. The additional transfer trial initializes the same 12 blocks and projection from a reviewed public SoniSpeech checkpoint. Confirm there are no normalized transcript overlaps with the TaL development or test prompts first. Supply the file and its verified digest via `--init-public` and `--init-sha256` to finetune.py. Use the same learning rate and batch size as multibase for four epochs. Evaluate against the TaL development set. Treat any follow-up using the same test speakers as exploratory.

# Offline visual distillation

Run this experiment separately from LipSync calibration. It never contacts Prime, fetches files, loads speaker adapters, or installs a checkpoint in the app. Only use independently licensed, nonpersonal English material. Check permission for training, hosting and the resulting weights separately. Keep phone recordings, exports, credentials and personalized models out of this workflow.

## Local smoke test

From `server/`, use Python 3.11+, the model environment and the original stock visual checkpoint. The tested Auto-AVSR checkout was `182b62837773ab01052d4ac21ef1d2203ea7d267`. The training code needs PyTorch 2.6+, NumPy and SentencePiece. No web service is required.

```sh
.venv/bin/python -B prime/smoke.py
```

This uses a temporary directory, generates pixels, runs two optimizer steps on CPU, evaluates a third clip, reloads a two-block student and checks refusal and split isolation. Synthetic WER says nothing about recognition quality.

## Licensed dataset

Maintain a separate directory outside this repository. Prepare already aligned mouth crops as raw, contiguous 25 fps grayscale bytes, 88 × 88 pixels, 5–375 frames per `.gray` file. Put one JSON object per line in `manifest.jsonl`. Replace these illustrative names and rights references with actual records.

```jsonl
{"path":"a/01.gray","text":"See you later","speaker":"a","split":"train","license":"corpus agreement A"}
{"path":"b/02.gray","text":"Turn the light on","speaker":"b","split":"heldout","license":"corpus agreement A"}
```

Provide enough speakers and utterances to measure generalization. Reserve held-out speakers and source videos before extraction. The loader rejects overlapping speaker IDs, identical clip bytes, paths outside the manifest directory and LipSync's recording directories. It cannot verify ownership, detect relabeled speakers or identify overlapping crops by itself.

```sh
.venv/bin/python -B prime/distill.py \
  --base models/vsr_trlrs2lrs3vox2avsp_base.pth \
  --manifest /path/to/licensed/manifest.jsonl --out /tmp/lipsync-student-01 \
  --device cpu --layers 6 --epochs 1 --seed 42 --confirm-licensed-nonpersonal
```

The student copies evenly spaced blocks from the twelve-block visual Conformer. Its encoder and CTC head learn from transcripts, temperature-scaled teacher logits and hidden states. The visual frontend and projection stay frozen. Each update uses one unpadded clip. One epoch is a pilot. Reserve an additional unseen test set if tuning hyperparameters.

A new output directory contains a standalone FP32 visual CTC checkpoint (`student.pt`, read with `distill.load_student`) and `metrics.json` with model and dataset hashes, layer indices, losses, parameter count, file size and teacher/student greedy word error rates. Compare identical evaluation sets. These scores exclude the attention decoder and cleanup. There is no automatic promotion. The app would need a matching export and variable-depth reader before using this model.

## Optional paid Prime GPU Sandbox

Only proceed after explicit authorization for spend and each file transfer. Review current pricing and GPU availability in [Prime's GPU guide](https://docs.primeintellect.ai/sandboxes/gpus). Spot instances may be interrupted and unsaved progress lost. Use an authenticated Prime CLI 0.34+ with sandbox permissions. See the official [sandbox lifecycle](https://docs.primeintellect.ai/sandboxes/overview), [file transfer](https://docs.primeintellect.ai/sandboxes/files) and [command](https://docs.primeintellect.ai/sandboxes/commands) guides.

Prepare two reviewed tar archives locally. Set `CORPUS_TAR` to a file containing only the authorized manifest and referenced clips, with the manifest at archive root. Set `WHEELS_TAR` to an offline Linux x86-64 CPython 3.11 wheelhouse archive with CUDA-enabled PyTorch, NumPy, SentencePiece and all dependencies at archive root. Use pinned versions in your wheelhouse and record their hashes. The sandbox can keep its default blocked outbound network. From `server/`, stage only the following source files and inspect the list before any transfer.

```sh
STAGE=$(mktemp -d)
tar --exclude='__pycache__' -cf "$STAGE/code.tar" prime/distill.py avsr.py samples.py \
  vendor/auto_avsr/espnet vendor/auto_avsr/spm/unigram vendor/auto_avsr/LICENSE
tar -tf "$STAGE/code.tar"
```

The next commands start a billed, time-limited sandbox. Copy the returned ID to `SB` and wait until it is running. Plan time to retrieve results before the 45-minute lifetime expires.

```sh
prime login
prime sandbox create python:3.11-slim --gpu-count 1 --gpu-type A100_80GB --spot \
  --cpu-cores 4 --memory-gb 24 --disk-size-gb 64 --timeout-minutes 45
prime sandbox list
SB=REPLACE_WITH_SANDBOX_ID
prime sandbox run "$SB" "nvidia-smi"
prime sandbox upload "$SB" "$STAGE/code.tar" /work/code.tar
prime sandbox upload "$SB" "$WHEELS_TAR" /work/wheels.tar
prime sandbox upload "$SB" "$CORPUS_TAR" /work/corpus.tar
prime sandbox upload "$SB" models/vsr_trlrs2lrs3vox2avsp_base.pth /work/base.pth
prime sandbox run "$SB" --working-dir /work --timeout 600 \
  'mkdir wheels corpus && tar -xf code.tar && tar -xf wheels.tar -C wheels && tar -xf corpus.tar -C corpus && python -m pip install --no-index --find-links wheels torch numpy sentencepiece'
prime sandbox run "$SB" --working-dir /work --timeout 1200 \
  'python -B prime/distill.py --base base.pth --manifest corpus/manifest.jsonl --out result --device cuda --layers 6 --epochs 1 --seed 42 --confirm-licensed-nonpersonal'
prime sandbox download "$SB" /work/result/metrics.json "$STAGE/metrics.json"
prime sandbox download "$SB" /work/result/student.pt "$STAGE/student.pt"
prime sandbox delete "$SB"
```

Delete the sandbox promptly even after a failed step. This remote recipe has not been run. The local smoke test covers CPU execution only.

## Public pooled training

Run on a disposable CUDA worker in a directory with stock `base.pth`, the existing TaL `train/`, `dev/` and `test/` splits, `prime/` scripts and the Auto-AVSR dependencies from the earlier pilot. Keep the 1,248 original SoniSpeech training examples under `public1248/`. Never use the 650 evaluation recordings for fitting. The local [speaker split](speaker_split.py) and the [pool validator](pool_schedule.py) enforce distinct people across TaL splits and reject repeated videos or matching normalized prompts across sources.

For the voiced arm only, install rsync, numpy and PyAV, copy the public TaL inventory and manifest to `silent/` and supply all SoniSpeech references as exclusions. All imports are for personal research under the source licenses. No personal feedback archive is needed.

```sh
python scripts/tal_auxiliary.py silent cache auxiliary --workers 4 --limit 5000 --exclude exclude.json
python prime/pooled_study.py --public-data-only control
python prime/pooled_study.py --public-data-only joint
python prime/pooled_study.py --public-data-only shifted
python prime/pooled_study.py --public-data-only voiced
```

Each run starts at stock. The control applies a constant spatial translation per clip to the mirrored view of the 555 silent TaL training clips. Joint adds 278 SoniSpeech clips per epoch with the original mirror and time mask. Shifted adds translations to joint. Voiced adds up to 1,000 ordinary speech clips per epoch to the control. The auxiliary order is deterministic and rotates before reuse. These arms differ in update count as well as source mix. Do not infer a pure data effect from differences between them.

Each study screens five epochs by greedy CTC word errors on 97 validation clips and breaks ties by joint loss. It also reports six-beam attention with CTC rescoring at the selected epoch. Compare with the frozen prior of 473 greedy errors and 463 beam errors over 761 words. Test only a frozen selection. The old TaL test cohort has been reported on before.

The [LipType importer](../../scripts/liptype_eval.py) prepares a separate silent research check using the source README prompt mapping. This is an independent camera and speaker cohort with repeated prompts and possible overlap with pretraining text. Never pass its prompt list to the decoder. Run `python prime/liptype_score.py --public-data-only` for stock and supply `--checkpoint PATH` for a frozen trial. The main result includes failed crops as empty hypotheses. The tracked subset is reported separately.
