# How much does each new example add?

**Compare new recordings with repetitions of the first 48 examples.** At 1,248 presentations the two schedules differ by 45 frames, just 1.8 seconds. They cover 2,035 versus 295 distinct training words. Hold the reader, optimizer, number of updates and raw decoder fixed. This controls exposure time closely while measuring the joint value of new phrases, recordings and sessions.

The [offline packer](../../server/prime/chronological_dose.py) prepares the inputs. This is a single-person research design. No learning curve has been measured here. The prompts are read English from [SoniSpeech](https://doi.org/10.7298/xjjr-9m85), with ordinary function words shared across prompts. They do not represent the distribution of a person's spontaneous corrections.

## What changes at each dose

Sort the exact historical training pool by silent training session number and then transcript start time. The source records cue times within each session. Session numbers provide a reproducible proxy for chronology. They do not establish elapsed time or calendar order across sessions. The earliest eligible session is 004. Both 24 and 48 come entirely from that session.

All rows are cumulative. Minutes use the actual 25 Hz crop count. Short means five through eight scoring words. Vocabulary counts case-folded word types under the existing [word scorer](../../server/prime/evaluate.py). The final three columns also count distinct words, measured at the same number of presentations.

| Clips | Sessions | Words | Minutes | Short | Vocabulary | Repeat 24 | Repeat 48 | Spread across sessions |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 24 | 1 | 399 | 2.23 | 4 | 183 | 183 | 183 | 173 |
| 48 | 1 | 771 | 4.42 | 8 | 295 | 183 | 295 | 281 |
| 96 | 2 | 1,525 | 8.79 | 15 | 448 | 183 | 295 | 442 |
| 192 | 4 | 2,872 | 16.69 | 32 | 678 | 183 | 295 | 682 |
| 384 | 10 | 5,948 | 34.58 | 48 | 1,041 | 183 | 295 | 993 |
| 768 | 17 | 11,881 | 69.87 | 91 | 1,521 | 183 | 295 | 1,531 |
| 1,248 | 28 | 19,508 | 114.91 | 142 | 2,035 | 183 | 295 | 2,035 |

The 48-example control contributes 20,046 words and 172,406 frames at the endpoint. The distinct pool contributes 19,508 words and 172,361 frames. The 24-example control contributes 20,748 words and 173,576 frames. Word volume, sequence length, content and camera variation remain potential explanations. Individual dose points have different time ratios.

## Frozen inputs and controls

* `chronological` is the nested primary sequence. It uses exactly the 1,248 native Vision recordings from the [original specialist](prime-pilot.md). `repeat24` and `repeat48` cycle the first 24 or 48 in the same order. They match presentation count at every dose. At 24 all three agree. At 48 the first and third still agree.
* `diverse` takes one recording per session per round in ascending session order, keeping chronological order inside each session. This retrospective control sees 24 sessions by 24 clips and all 28 by 48 clips. It has the same endpoint recordings and uses recordings from later sessions early.
* `enrolled` begins with the [24 historical stabilized examples](../../server/prime/session_reserve.py) from four separate training sessions, then adds chronological native examples. `enrolled_native` uses the exact same support cues rendered by the native Vision cropper. The two views have the same frame counts. The 24 enrollment clips total 162 words and 1,720 frames, substantially shorter than the first 24 specialist clips.
* `short_first` begins with those 24 stabilized examples, then the [initial 300 MediaPipe training clips](../../server/prime/conversation_pack.py) in session and timestamp order, then native examples. Its 1,248 presentations include 924 native clips, span 46 sessions and contain 288 short clips. It changes crop method, duration and content together. This is a separate sensitivity comparison.
* `specialist` at 1,248 reconstructs the historical order and dataset digest. The old run started from stock, trained the projection and all 12 encoder blocks for five passes with batch size eight at 0.00001 and seed 42. That is a reference for the attainable error on these recordings under a different training budget.

For a continual-learning run, initialize each arm from the same independent base. Process consecutive blocks of 24. Preserve the optimizer and adapter state along each arm, with the same updates per block and the same seeds for each comparison. Construct features in identical block-sized groups without future examples. Evaluate immutable snapshots after blocks 1, 2, 4, 8, 16, 32 and 52. Include zero-shot. A fresh fit from each prefix answers a separate question. Freeze all choices before scoring. A change in performance on the held sessions should never decide which training messages to admit.

### Fixed checks

The primary regression is the [300 later short checks](../../server/prime/short_report.py), 2,426 words from 26 sessions. The historical specialist made **655 errors, 27.00% WER, with 87 exact phrases**. Adding a separate 24-example projection fit to that reader gave 720 errors and 83 exact phrases. On its 163 shorter checks over 1,117 words the corresponding figures are 347 errors with 45 exact and 391 with 43 exact. These are archived aggregate controls. There was no new scoring during preparation.

Keep the [200 stabilized checks in evaluation sessions 017–020](../../server/prime/session_transfer.py) separate, covering 2,866 words. Retain their 42 short checks over 286 words as another diagnostic. Use raw width six for both sets. Report corpus WER, first-choice exact, top-three exact, paired changes and per-session directions. Preserve empty predictions as deletions. The repeated snapshots share outcomes and must not be pooled as independent replications. These are previously evaluated public checks from the same person. The original specialist regressed on other people. Use a frozen TaL comparison for transfer if shared-model changes are proposed.

## Reproduce without opening answers

The ready bank is `/tmp/ls5k/chronological-dose/dose/`. To rebuild in a fresh directory on the same filesystem, run from the repository root.

```sh
server/.venv/bin/python -B server/prime/chronological_dose.py --public-data-only prepare \
    --output /tmp/ls5k/chronological-dose-rebuilt
server/.venv/bin/python -B server/prime/chronological_dose.py --public-data-only verify \
    --root /tmp/ls5k/chronological-dose/dose
```

The packer reads the original 48, 800 and 400 training crops, the separate 24 support cues, and only the first 300 approved conversational training clips. It verifies all 53 training-session cue files, original transcript text and time boundaries. Every stored clip is within one 25 Hz frame of its rounded cue duration. Each grayscale file is read individually. Hard links reuse 1,555,808,320 existing video bytes. Treat them as read-only. The bank contains 1,572 distinct recordings and 24 extra views. The old `public1248.tar.gz` is incremental and contains only the last 400 new clips.

Every training ID, normalized full prompt and crop digest is unique across source pools. The second support view is an alternative for the same ID. The packer checks the frozen [reserve exclusion audit](../../server/prime/session_reserve.py), the [training selection plan](../../server/prime/conversation_pack.py) and the two blinded evaluation indexes. The training plan established normalized uniqueness over 8,000 train prompts and excluded the single train/eval text collision. Training and comparison sessions are disjoint within the release partition. A training session numbered 017 is distinct from evaluation session 017. No sealed label, full continued manifest, held vocabulary or prediction text is opened.

Transfer only `dose/` as training data. The adjacent `coverage.json` contains exposure summaries and control totals. From the worker root with `prime/` on the Python path, use the following API.

```python
import chronological_dose as dose

rows = dose.load()
presentations = dose.select(rows, 192, "chronological")
for block in dose.blocks(rows, 192, "repeat48"):
    crops = dose.unique(block)
    # Extract features for crops and train in the order of block.
```

Each record carries its ID, reference, path, SHA-256, frame count, session, source, view and original millisecond timestamps. Use [fewshot_study.features](../../server/prime/fewshot_study.py) on distinct records while preserving presentations in the fit. The root `manifest.json` has the original 1,248 rows in historical order. It deliberately excludes the other training cohorts. To use [finetune.dataset](../../server/prime/finetune.py) on one distinct prefix, create a hard-linked subset.

```sh
python -B prime/chronological_dose.py --public-data-only subset \
    --root dose --arm chronological --count 192 --output prefix192
```

Use [lowshot_advance.reserve and blind_extra](../../server/prime/lowshot_advance.py) to load the two check lists separately. The reserve's 24 labeled examples are already represented in the optional enrollment arm. Never append them to the main curve. Call `dose.verify_separation(rows, checks + later)` before a combined experiment. Score only on the existing local scoring machine after predictions are frozen.

Index SHA-256 `157a1ad1367d502a7e1d6c7b880dd422a3cd83cfe3477ed105b731aa1d3fdc86`. Historical dataset SHA-256 `13da927d619d8eceeb23c8676bb18072e66afca01278346e977963e4146de479`. The coverage checksum also pins the ordered presentations for every arm and dose.

Ruidong Zhang, Jiacheng Liu, François Guimbretière and Cheng Zhang, Cornell University Library eCommons, 2026. [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/). Retain the attribution, source link and processing notice. Keep all derivatives in noncommercial research.
