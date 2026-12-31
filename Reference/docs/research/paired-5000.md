# Paired 5,000-clip Mac evaluation

Each clip is one distinct grayscale video scored by **both** readers. The same clip played twice is one comparison. Prompts may repeat, speakers recur, and the sources are very different. Do not interpret a pooled result as a forecast for one person silently typing at a desk.

## Reading the results

Open the [local dashboard](../../README.md#offline-progress-dashboard) and expand **Dataset details**, or run `./scripts/evaluate-5k.sh status`. The counter moves after both passes in a batch have completed. Before cleanup shows visual decoding alone. After cleanup includes the local constrained chooser. The speaker-specific projection is frozen at launch, so later personal corrections do not change the experiment. Neither reader uses the correction index, names, keyboard context or microphone.

The worker sends the same ordered crops, anonymous sequence numbers and the constant dummy label “hidden” to each reader. Only the scorer sees the real references. Word errors count insertions, deletions and substitutions after lowercasing and splitting punctuation. An empty transcript loses all reference words. The best-of-three figure in the raw records is an optimistic bound calculated with the answer key. Some errors are shared by all three candidates.

Scores exclude missing or malformed inputs, exact duplicates and videos outside the app’s 5–375 frame range. The input inventory records the limits, separately from recognition failures. The order is fixed within each collection. Input cohorts comprise the following sources, in priority order.

- [WildVSR](https://github.com/YasserdahouML/VSR_test_set) provides spoken video without audio in the reader. 2,830 eligible, 24 overlength. The first 2,615 are new to this local evaluation and 215 appeared in earlier tests. Selection follows a deterministic hash order in each group.
- [TaL1 and TaL80](https://ultrasuite.github.io/data/tal_corpus/) provide 1,503 eligible genuinely silent clips from 82 speakers. Five were overlength. The dedicated lip camera has a different perspective from a laptop webcam. 34 clips were used previously.
- [SoniSpeech](https://doi.org/10.7298/xjjr-9m85) provides silent evaluation sessions from one speaker, excluding the earlier training, test and smoke cohorts. This source uses native Vision alignment from full-face video.
- [CREMA-D](https://github.com/CheyneyComputerScience/CREMA-D) supplies the remaining acted speech controls in fixed order. They cover 12 scripted sentences. The benchmark stops at exactly 5,000 eligible pairs.

All clips are evaluated locally. Retain each importer’s source notice with its derivatives. TaL and SoniSpeech are for noncommercial research under CC BY-NC 4.0. CREMA-D uses ODbL and DbCL. Do not redistribute the data or include the research models in app releases.

## Reproduce the inputs

Run from the repository root in a logged-in account on an Apple silicon Mac with macOS 15 or later. Use full Xcode with Swift 6, `uv`, `curl` and `rsync`. Follow [model setup](../../README.md#1-prepare-the-iphone-models) and [Mac installation](../../README.md#mac-menu-bar-app) first. They prepare the Python 3.12 environment with NumPy, the visual checkpoint and the signed reader. Apple Intelligence must be available for the optional language model cleanup. Otherwise the app uses its local filtering fallback.

The personal comparison requires the projection saved by the Mac trainer. If it is missing, complete or reuse the [24 calibration clips](../../README.md#personalize-recognition-on-the-mac) and run [Learning → Recordings → Optimize](../../README.md#training-and-feedback) in the Mac app. Check that the trainer selected a personal model, since a retained stock projection would compare base against itself.

Allow roughly 3 GB of downloads and 16 GB of free space beyond the model setup for the crop files, cache and private snapshot. TaL requires outbound anonymous rsync access to Edinburgh. Cornell must accept HTTP range requests. Follow the [SoniSpeech release README](https://ecommons.cornell.edu/server/api/core/bitstreams/2a42bd4c-dfc8-4326-88a5-a2242052d8b1/content) for its noncommercial terms.

Use the following once for a fresh run. If `server/data/eval5k/inputs` already exists, the archiver reuses it. Skip the downloads and use the resume instructions below.

```bash
set -euo pipefail
umask 077
py="$PWD/server/.venv/bin/python"
test -x "$HOME/Applications/LipSync.app/Contents/MacOS/LipSync"
test -s "$HOME/Library/Application Support/LipSync/Learning/projection.bin"
test -s server/models/vsr_trlrs2lrs3vox2avsp_base.pth
work=$(mktemp -d)
uv pip install --python "$py" --target "$work/packages" av==19.1.0
export PYTHONPATH="$work/packages"
"$py" -c 'import av, numpy; av.codec.Codec("libx264", "w")'
mkdir -p "$work/sources"
curl -fL 'https://drive.usercontent.google.com/download?id=1EUx-KffQSLQE5uc5MZaeHKQEZNeHdBwP&export=download&confirm=t' -o "$work/wild.zip"
"$py" scripts/wild_scale.py "$work/wild.zip" "$work/sources/wild"
"$py" scripts/tal_scale.py "$work/tal-cache" "$work/sources/tal"
"$py" scripts/soni_scale.py "$work/sources/soni" --workers 2
"$py" scripts/crema_scale.py "$work/sources/acted" --count 200
"$py" server/archive_benchmark.py --source "$work/sources"
./scripts/evaluate-5k.sh start
```

The SoniSpeech importer pins 13 evaluation sessions and skips sessions 005, 008 and 011. To recheck the transcripts against your own earlier cohorts, append one `--exclude /path/to/manifest.json` per existing manifest to the SoniSpeech command. See [the smaller benchmark](silent-benchmarks.md) for the training and test importers. Calling `scripts/import-sonispeech.py` with just a fresh output directory generates the two-clip smoke cohort.

The reference snapshot selected 2,830 WildVSR, 1,503 TaL, 650 SoniSpeech and the first 17 eligible CREMA-D clips, totaling 75,114 words. The extra acted clips provide a reserve if Vision tracking differs on another system. Check `server/data/eval5k/selection.json` for the actual mix. After all pairs finish, run `./scripts/evaluate-5k.sh verify` to check the archived inputs, projection hashes and scores.

`server/data/eval5k` is local, private and excluded from version control. Its input snapshot, model digests, two projection files, paired score batches and attribution support a restart without downloading video again. A different signed reader or changed weights abort a resume. Keep the app build in place until the evaluation finishes. The launch job prevents idle sleep during inference and ends when the worker exits. Use `./scripts/evaluate-5k.sh stop` to interrupt and `./scripts/evaluate-5k.sh start` to resume from completed batches. A stopped job loses at most one uncommitted batch. Check `error.log` if progress stalls. Neither public clips nor predictions enter personal training.

## Independent experiments

`./scripts/evaluate-5k.sh analyze` compares a two-reader consensus with both readers. It fits the mixture and switch penalty on the first 100 newly evaluated WildVSR clips, saves the chosen policy, and evaluates only later clips outside earlier cohorts. It never changes the primary scores or installed app. A gain on outside speakers is insufficient to replace the personal model.

The staged search optimization avoids building CTC alignment vectors for losing extensions and prunes only when a conservative upper bound misses the beam cutoff. It preserves scalar arithmetic. Its CPU benchmark excludes visual encoding and Core ML decoder prediction. Do not treat search-only speedups as end-to-end latency.

### Check the cleanup passes

The original paired run uses the existing Mac cleanup. For a frozen comparison, two additional language models score the personal model’s existing alternatives after that step. The rules reject edits around likely names, dates, quantities and negations. They require at least five words, a small local edit and more than eight natural log units of improvement after adding four units per word. The margin was fixed on a separate development set. Even a fluent alternate can misrepresent the speaker.

The commands below download pinned public checkpoints for [SmolLM2 135M](https://huggingface.co/HuggingFaceTB/SmolLM2-135M) and [BERT Mini](https://huggingface.co/google/bert_uncased_L-4_H-256_A-4), verify them and keep them outside the app. The [standard uncased vocabulary](https://huggingface.co/google/bert_uncased_L-4_H-512_A-8) comes from the same Google model family. Use the model environment from setup. Run from the checkout on macOS.

```bash
export CLEANUP_STUDY_DIR=$(mktemp -d)
bash scripts/cleanup-study.sh --prepare-only
bash scripts/cleanup-study.sh --masked --prepare-only
export PYTHONPATH="$CLEANUP_STUDY_DIR/lib"
export VECLIB_MAXIMUM_THREADS=1 OMP_NUM_THREADS=1 TOKENIZERS_PARALLELISM=false
py="$PWD/server/.venv/bin/python"
"$py" server/eval_cleanup.py --cache "$CLEANUP_STUDY_DIR"
"$py" server/progress.py
"$py" server/paired_uncertainty.py
```

For the optional native experiment, export the masked scorer into a separate private folder. It uses a more restrictive Swift eligibility check. Its time measurements cover model calls only. App insertion has an additional time limit, so offline scoring can overstate the number of edits the live app makes.

```bash
trial=$(mktemp -d)
"$py" scripts/export-masked.py --source "$CLEANUP_STUDY_DIR" --output "$trial"
xcrun coremlcompiler compile "$trial/LipMasked.mlpackage" "$trial"
xcrun swiftc -O -parse-as-library -swift-version 5 -target arm64-apple-macos15.0 \
    LipSyncApp/Decoding/{LipDecoder,FluencyGuard,MaskedFluency,FluencySelection}.swift \
    scripts/check-masked.swift -o "$trial/check"
"$py" server/native_cleanup_study.py "$trial"
```

Each cleanup run can follow the paired worker with `--follow`. For a completed session, `server/data/eval5k/verified.json` contains the independently rescored primary results. The secondary results are stored separately as `cleanup-results.json`, `swift-results.json` and `ensemble-results.json`. The separate timing fix for 30 fps half-slot rounding applies to new captures. Reuse the archived crops for an exact input comparison.
