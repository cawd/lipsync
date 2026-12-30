# Training a separate TaL80 prior

**Update, 26 December.** The new prior helped on TaL video but changed direction between two different SoniSpeech session sets. Test one fixed midpoint between stock and the equal-example prior before personalization. Average three separate 24-shot fits (seeds 42, 7 and 77) for each of stock, midpoint and clean after personalization. No seed selection. The midpoint average must reduce error counts and preserve or increase exact phrases against averaged stock on all three sets to advance. Also report each same-backbone average against its three starts. All three sets have already been examined. A win earns a new test, with no production change.

Start from stock Auto-AVSR. The [historical mixed reader](public-pool.md) trained on the TaL1 person. Its original pool contained 68 silent and 71 voiced recordings of this speaker. A second conversion of the voiced videos has a different pixel digest. Its first four passes contain 56 voiced examples of this person. The precise count for the historical fourth pass is unknown.

The [new selection](../../server/prime/clean_prior.py) removes the person, all 106 normalized TaL1 prompts, previous pilot exclusions and the original 24 TaL80 development and test speakers. This removes 32 additional silent recordings from other people. It retains 455 silent examples from 54 speakers and 8,320 voiced examples from 57 training speakers. Three contribute only voiced video. All 8,775 training prompts are distinct. None matches the TaL1 support or checks, SoniSpeech's 24 support or 200 or 300 checks, or the 867 LipType entries. No SoniSpeech or phone data enters the prior. Source and transformations follow the [TaL release](https://ultrasuite.github.io/data/tal_corpus/). Retain the credits and [noncommercial terms](https://creativecommons.org/licenses/by-nc/4.0/).

## Prepare

The ready local directory is `/tmp/ls5k/clean-prior`. To reproduce it at a new path, run from the repository root.

```sh
server/.venv/bin/python -B server/prime/clean_prior.py --public-data-only plan --link \
    --output /tmp/ls5k/clean-prior-rebuilt
```

**Send only `stage/` and `silent/` as prior data.** The other directories contain separate panels and the local scoring key. The hard links share the archived crops. Treat them as read-only. The local build took 1.41 seconds and 54 MB maximum resident memory. No new video bytes were allocated. Prior transfer from the Mac is about 526 MB.

Start in a fresh Linux `/work` with the two directories, `prime/clean_prior.py`, `scripts/tal_scale.py`, rsync, NumPy, PyAV 16.0.1, and the existing stock training dependencies including `base.pth`, `vendor/auto_avsr`, `avsr.py`, `samples.py`, `prime/finetune.py` and `prime/pool_schedule.py`. The full list requests exactly 16,640 MP4 and TXT paths, 5,223,152,332 bytes by the public rsync listing. Each of four conversion processes uses one video thread. The packer checks source sizes and first-line prompts, checks 4,929 previous crop hashes, rejects duplicate and reserved crops, and records a new corpus digest including the remaining 3,391 clips.

```sh
mkdir -p cache/TaL80
rsync -rt --timeout=180 --chmod=Du+rwx,Fu+rw --files-from=stage/all.txt \
    rsync://ultrasuite-rsync.inf.ed.ac.uk/tal-corpus/TaL80/core/ cache/TaL80/
python -Bu prime/clean_prior.py --public-data-only prepare --tier all --workers 4
python -B prime/clean_prior.py --public-data-only verify --tier all
```

If the exact 4,929 approved refreshed crops are cached, use `stage/extra.txt` and add `--voiced auxiliary` to prepare. This saves 3,115,721,530 transfer bytes. Exclude old labels and unselected files from any transferred cache. A smaller control uses `stage/first.txt` and `--tier first` with the fixed combined digest `e6868c4b927d667a594f79ac0fabe53fec7c77d7b499b9a49652f1b457dbc833`. Only the full prior sees every eligible voiced clip.

## Train, then freeze

Record the verified full `dataset_sha256` before training. Supply it to this fresh-process wrapper as `CLEAN_SHA`. The original [pool validator](../../server/prime/pool_schedule.py) requires 555 silent clips plus labeled dev and test sets. The wrapper temporarily replaces that validation with the stricter pinned training-only check and keeps the same rotating sampler. No validation labels are required in this workspace.

```sh
PYTHONPATH=prime python -Bu - "$CLEAN_SHA" <<'PY'
from pathlib import Path
import sys
import clean_prior, finetune
with clean_prior.training_sources(Path.cwd(), "all", sys.argv[1]):
    finetune.main()
PY
```

Use only `clean-fit/epoch-004.pt` after checking its digest, complete flag, stock base, corpus digest, null initialization, four passes and 2,535 processed examples on pass four. Every pass visits the 455 silent recordings and 2,080 distinct voiced clips. This gives 1,692 updates. The smaller control follows the original quota of 1,000 for 972 updates. The two quotas change the training proportions and compute budget. A historical 1,040-update fit with another base took 242 seconds. Simple scaling suggests about 6.6 minutes for the full fit, excluding source acquisition and conversion. This estimate is unmeasured on the new worker.

## Keep the checks independent

The shared loader `clean_panel.load_clean(checkpoint_sha256, dataset_sha256, checkpoint=Path("clean-fit/epoch-004.pt"))` calls [day_transfer.stock](../../server/prime/day_transfer.py) and verifies the exact full-prior metadata and visual parameter set. Use `clean_panel.prior_spec(checkpoint_sha256, dataset_sha256)` to bind that provenance to a comparison. Keep [speaker_depth.suite](../../server/prime/speaker_depth.py) for the 24-example studies. Its enrollment count differs from this four-example panel.

### Four silent examples per person

After freezing the prior, transfer only `panel-dev/` for the first [four-shot comparison](../../server/prime/clean_panel.py). Development has 10 people with 39 later checks covering 294 words, including 31 short checks over 222 words. Freeze the protocol before transferring `panel-test/`. Its nine different people have 41 later checks covering 335 words, including 28 short checks over 208 words. All eight previously shared calibration phrases also occur in TaL1 and are excluded.

From the public worker root with the [day-transfer dependencies](../../server/prime/day_transfer.py), the two clean scripts and the fourth-pass packet, set `CHECKPOINT_SHA` to that packet's SHA-256 and `CLEAN_SHA` to the full training dataset SHA-256.

```sh
python -Bu prime/clean_panel.py --public-data-only predict --split dev \
    --checkpoint-sha256 "$CHECKPOINT_SHA" --dataset-sha256 "$CLEAN_SHA" \
    --output panel-dev-predictions.json
```

Return only the prediction file. On the local scoring machine, from the repository root, run the following with the same pins. Use `--root` if the original local pack was built outside `/tmp/ls5k/clean-prior`. Replace `dev` with `test` in both commands for the frozen comparison.

```sh
server/.venv/bin/python -B server/prime/clean_panel.py --public-data-only score --split dev \
    --checkpoint-sha256 "$CHECKPOINT_SHA" --dataset-sha256 "$CLEAN_SHA" \
    --predictions panel-dev-predictions.json --output panel-dev-scores.json
```

Both stock and clean start with frozen visual weights. For each person, cache only their first four eligible chronological recordings. Fit a rank-16 projection at 0.00125, then independently fit that projection plus rank-4 query and value updates across all 12 visual encoder blocks at 0.00025. Each fit uses the [existing optimizer](../../server/prime/personal_study.py), seed 42, four shuffled passes, batch size one and 16 updates. Both readers complete every fit before extracting query features. Decode identical later inputs at raw beam width six under five conditions.

| Arm | Applied weights |
| --- | --- |
| `zero` | Frozen starting reader |
| `projection` | Own projection |
| `other_projection` | Next person's projection |
| `attention` | Own projection plus query and value weights |
| `other_attention` | Next person's projection plus that same person's query and value weights |

The next person follows a fixed cyclic rotation of sorted anonymous IDs within the split. Both speaker and support text change together. This control cannot isolate speaker identity alone. Keep every person's starting weights fixed between arms. No study adapter is exported.

The primary comparison is `all.clean.comparisons.attention_vs_projection`. The [standard scorer](../../server/prime/paired_report.py) reports corpus WER, first-choice and top-three exact counts, paired changes, per-person directions and speaker-bootstrap intervals. Negative changes favor the first named arm. The driver adds a two-sided exact sign-flip check over people. Short results use five to eight reference words. Blank predictions count as deletions. Missing, extra or reordered IDs fail validation before the local key is opened. Earlier research decoded these public clips. This split tests independence from this fit, with no claim about prior stock pretraining or fresh benchmark exposure.

## Results with sealed query text

The four passes finished on a single H100 in roughly eight minutes per model with both fits running together. The 455 silent clips repeated each pass. The 8,320 voiced clips appeared once each, 2,080 per pass. Both training jobs made 1,692 updates. One gave each clip equal weight. The second balanced the total contributions of the silent and voiced sources. Their final losses, 0.8120 and 0.8297, use different objectives. Compare common transcripts instead.

* Full crop and label digest `f687cb264fa2cea4dfd9c0dc7fc53702ecb899606c562ba6e0187373aad467b5`.
* Equal weight per example, pass four, `e23e115d7d2b6b91d08ca0125a8f0c987300a546560f26a763db257c901ef976`.
* Balanced sources, pass four, `d60a99ffbb58a5d540539e36a56d2a2f0d1ae1add9102ef08b7f73ccb0033efe`.

Both files were recovered, checked and loaded on a separate A100. A GPU memory error interrupted the earlier evaluation. Those partial jobs were discarded. All tables below use a matching A100 control. Starting from the same seed on different GPU types changed results, including 88 of 200 first choices in a 24-clip stock replay. On the same A100 both control fits exactly reproduced their first choices across all 582 session checks. Never pool repeated queries as new data.

### New TaL80 speakers

Counts are word errors (whole phrases correct). Each person contributes four distinct labeled setup clips. No query answers or lists of phrases go to the decoder. These public comparisons have been examined in earlier studies.

| Split | Initial reader | Before fit | Projection | Projection and attention | Another person's attention fit |
| --- | --- | ---: | ---: | ---: | ---: |
| Development, 39 clips, 294 words | Stock | 268 (1) | 253 (1) | 250 (1) | 260 (1) |
| | Equal | 203 (3) | 197 (1) | 191 (1) | 187 (3) |
| | Balanced | 200 (1) | 194 (1) | 198 (1) | 210 (1) |
| Comparison, 41 clips, 335 words | Stock | 325 (0) | 296 (0) | 300 (0) | 309 (0) |
| | Equal | 257 (0) | 222 (0) | 222 (0) | 247 (0) |
| | Balanced | 241 (0) | 232 (0) | 232 (0) | 246 (0) |

The primary attention-versus-projection comparison on the equal model gained six edits on development but tied on the other nine people. The larger effect was changing the initial reader. Comparing like-for-like attention fits, all nine comparison speakers had fewer errors on the equal model, from 89.55% to 66.27% WER. The paired speaker bootstrap interval for the change is −31.27 to −15.79 points. Of 41 recordings, 29 improved, five regressed and seven tied. There was **no correct whole sentence among even the top three** on this split. Perfect selection from the three would still leave 210 errors. See the separate [learned adaptation gains](meta-adaptation.md).

### Other recording sessions

[The transfer study](../../server/prime/clean_transfer.py) uses the same 24 labeled clips per person as [the depth study](reader-progress.md). The stock column includes the same attention fit. The other columns show results for the equal model except the final column. The 200 and 300 checks involve the same person in different sessions. TaL1 is one other person. The “other” donor uses the other person's enrollment and camera.

| Source | Stock 24 | Equal frozen | Four | Four repeated to 96 updates | Other 24 | Own 24 projection | Own 24 attention | Balanced 24 attention |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| SoniSpeech, 200 / 2,866 words | 1,435 (6) | 2,030 (2) | 1,864 (2) | 1,858 (2) | 2,062 (2) | 1,505 (6) | 1,397 (9) | 1,465 (5) |
| SoniSpeech, 300 / 2,426 | 1,367 (27) | 1,918 (3) | 1,800 (6) | 1,646 (12) | 1,952 (3) | 1,489 (18) | 1,399 (22) | 1,424 (22) |
| TaL1, 82 / 851 | 353 (4) | 324 (5) | 313 (5) | 311 (5) | 321 (5) | 275 (6) | 268 (4) | 282 (3) |

The 95% paired session intervals for equal versus stock after 24 attention examples were −4.12 to +1.41, −1.06 to +3.65 and −14.78 to −7.13 percentage points, respectively. The main gain came on the recording setup most similar to the training data. Neither prior earned a general switch.

### One reader at inference after three fits

[Training and averaging](../../server/prime/reader_average.py) starts each fit from the prescribed starting weights. It averages the fully folded query, value and projection matrices, never the independently rotated low-rank factors. The midpoint interpolates between stock and equal *before* those three independent fits. [Local scoring](../../server/prime/average_scores.py) checked seed 42 against the prior predictions. Each entry shows errors (exact).

| Set | Initial reader | Seed 42 | Seed 7 | Seed 77 | Three-way mean |
| --- | --- | ---: | ---: | ---: | ---: |
| 200 | Stock | 1,435 (6) | 1,421 (6) | 1,541 (6) | 1,470 (5) |
| | Midpoint | 1,440 (6) | 1,427 (7) | 1,436 (6) | 1,459 (6) |
| | Equal | 1,397 (9) | 1,407 (8) | 1,461 (7) | 1,411 (8) |
| 300 | Stock | 1,367 (27) | 1,399 (27) | 1,408 (19) | 1,367 (26) |
| | Midpoint | 1,376 (27) | 1,405 (23) | 1,403 (23) | 1,392 (25) |
| | Equal | 1,399 (22) | 1,415 (23) | 1,435 (21) | 1,417 (20) |
| 82 | Stock | 353 (4) | 389 (4) | 359 (4) | 371 (4) |
| | Midpoint | 311 (5) | 317 (4) | 303 (5) | 306 (4) |
| | Equal | 268 (4) | 276 (5) | 260 (5) | 262 (5) |

Each seed replicated the direction of the equal-versus-stock change on each set. The middle blend lost 25 edits and one exact sentence on the 300 shorter messages against averaged stock. Averaging does not fix the domain shift. [Combining the transcripts](consensus.md) also missed the goal. The [camera study](domain-transfer.md) tests the input geometry directly.
