# Changed messages in saved-phrase retrieval

**Fourteen recorded pairs** test whether a saved message can replace a similar but different one. Each query has a wrong near-match in memory. Automatic insertions and manual suggestions both count as errors, reported separately. This is a small development probe of memory safety. It cannot measure repeat recall or a population error rate.

| Contrast | Pairs |
|---|---:|
| One given name replaced by another | 4 |
| Address term changed, including an impersonal greeting becoming a name | 2 |
| Addressee name omitted | 2 |
| Emotion word changed | 1 |
| Longer insertion or omission | 5 |

The nine one-word changes are primary. The five longer changes are a separate diagnostic, including an added follow-up question and an omitted verb phrase. No qualifying one-word negation or number change was found. Neither the prompts nor the recordings were edited to create an example.

## Evidence and limits

The [offline builder](../../server/prime/change_pairs.py) checks 2,222 public [SoniSpeech](https://doi.org/10.7298/xjjr-9m85) prompts against their original timed annotations from 66 sessions. These comprise 1,248 historical training examples, the initial 300 short training examples, 24 support prompts and 650 [previously evaluated recordings](../../scripts/soni_scale.py) from 13 public evaluation sessions numbered 001–016. The later 300 short checks and the separate 017–020 reserve are outside the search. No reader outputs enter preparation.

Exclude two prompts ending in a cut-off dash. Compare the remaining 2,220 distinct prompts case-insensitively, preserving internal apostrophes. Require four or more unchanged words in order, with either one substitution or one uninterrupted insertion or deletion. An exhaustive comparison of all 2,463,090 unordered pairs reproduced the 14 matches. The 97 TaL development prompts and the four active LipType development correction libraries also yielded no qualifying pairs. Those cohorts are outside this packet.

All 28 selected recordings have distinct pixels and normalized texts. The 2,206 grayscale mouth frames use existing 25 Hz crops. Five enrollments use MediaPipe from the short training pool. The other nine and all 14 queries use Vision. The fixed orientation keeps 12 enrollment sessions separate from eight query sessions. Nine pairs go from training to historical evaluation, two stay within training and three stay within historical evaluation. No reversed pairs expose the query as a label elsewhere.

**Only one person contributed these clips.** The labels are original prompts, with no independent verification of exact delivery. Earlier readers may have trained on these recordings. These probes are independent of the matcher’s outputs, and they reuse familiar public data. There are 66 reference words in the primary group and 39 in the longer group under the [native scorer](../../server/prime/native_memory.py), which splits contractions. A poor raw transcript can already contain the wrong word. Report wrong memory decisions separately from increases in word errors.

## Reproduce

From the repository root, use the local public caches. Preparation needs only Python, creates a new folder and never launches a reader. For an existing packet, run only verification.

```sh
server/.venv/bin/python -B server/prime/change_pairs.py --public-data-only prepare
server/.venv/bin/python -B server/prime/change_pairs.py --public-data-only verify
```

The default root is `/tmp/ls5k/change-pairs/packet`. Each numbered directory under `blind/` holds a single pair for the [Mac study interface](../../LipSyncMac/ReaderStudy.swift). The `saturated` folder contains the same 14 queries with all 14 saved examples, ordered independently by crop digest. There are no additional distractors. The two runs overlap completely. Only the saved entries in `repeat.json` have text. Query labels and pair correspondences stay in `sealed/key.json`, outside all replay directories.

For a separately authorized replay, call `change_pairs.packets(root, saturated=False)` or `saturated=True`. Pass each returned `(folder, n, count)` to `native_memory.run(folder, "Quick", n, count)`. Concatenate records in the returned folder order. Separate one-pair calls all use query index 1, so reordering those results cannot be detected from the index. Call `change_pairs.score(root, records, saturated=...)` only after recognition. Compare `automatic_wrong` and `manual_wrong` against each group's `queries`. The `automatic_pair` and `manual_pair` counts distinguish the paired distractor from another wrong choice in the combined library.

Ruidong Zhang, Jiacheng Liu, François Guimbretière and Cheng Zhang, Cornell University Library eCommons, 2026. [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/). Preserve each source and processing notice. Keep the recordings and answer key local, outside Git and releases.

## Signed Quick replay, 26 December

The single-pair libraries returned no automatic or manual matches on the 14 changed messages. The combined library made zero automatic replacements but suggested the similar saved phrase on **5 of 14**. This included one of four name swaps, both address changes, the emotion change and one of five longer spans. Neither omitted name generated a suggestion. The same 14 recordings underlie both trials. The raw reader made 89 word errors on 105 words with zero sentences exact. In particular, declining to substitute a saved phrase leaves the raw reading as uncertain as before. No evidence here establishes the safety of changes to amounts, dates or negations.
