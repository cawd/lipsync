# Similar messages and true repeats

The [offline selector](../../server/prime/contrast_pairs.py) prepares **59 new same-speaker SoniSpeech negatives** and a separate LipType comparison with **14 real repeat queries and 20 changed-message queries**. These are query counts. Recognition outcomes are outside the selection process. No recording from the [original 14 SoniSpeech pairs](change-pairs.md) enters the new library or queries.

## SoniSpeech

| Query source | Sessions | Pairs | Share at least half of both messages | Exactly one changed word | Different first names | Negation marker changed |
|---|---:|---:|---:|---:|---:|---:|
| Historical pool | 18 | 31 | 22 | 0 | 1 | 4 |
| Later short messages | 21 | 28 | 22 | 4 | 7 | 4 |
| Total | 39 | 59 | 44 | 4 | 8 | 8 |

The columns overlap. Four pairs change one token each, including two name substitutions. The remaining changes span at most two tokens per side for 12 pairs, three for 14, and four for 29. The eight name contrasts were identified by reading the prompts after selection. Changes to a negative word or contraction include idioms such as “no problem”. A change from not wanting to go to feeling a need to go is a useful stress case, but these labels establish **no clean logical reversals or quantity changes**. The quantity screen covers digits and common English number words. Some changes preserve the broad meaning while changing the exact dictated text.

1. Start with the 2,222 previously verified public prompts in the [first study](change-pairs.md) and the [300 previously evaluated short checks](../../server/prime/timing_audit.py). Exclude all 28 prior pair recordings and two dash-truncated prompts. Verify against original timed transcripts. Leave the separate evaluation sessions 017–020 out.
2. Compare the 2,492 remaining distinct recordings across sessions. Case-fold, keep internal apostrophes, and require one contiguous change of up to four words per side with at least three unchanged words in the same prefix and suffix combined. There are 120 candidate pairs, including 15 between two later checks. Later checks can only be queries.
3. Prefer changed negation or quantity markers, then pairs sharing at least half of each message, narrower changes, more shared words and finally sorted IDs. Greedily retain pairs without reusing any clip. Assign sessions to two sides so that each pair crosses sides. Reject an edge if it makes the assignment impossible. This selects a deterministic subset, with no claim of maximum coverage.
4. Enroll one side of each pair in one 59-phrase memory from 34 sessions. Its 59 queries from 39 other sessions have 476 reference words under the [native scorer](../../server/prime/native_memory.py). No query belongs to the library. Report the 44 closer pairs separately from the other 15. Both groups use the same library.

These data are one person's prompted silent speech. Earlier readers may have trained on some recordings. Distinct sessions do not give an independent-speaker estimate. All references describe intended messages, without separate verification of performance. The same data contain no true repeats.

## LipType

Only the [development speakers](../../server/prime/open_memory.py) enter selection. No same-speaker contrast kept three unchanged words, so this separate, weaker probe keeps two and changes up to three words per side. It includes distinct commands beginning with “do not”. That shared prefix is not a negation change.

Each speaker has a separate library. Within each group of mutually similar prompts, the lowest SHA-256 of the historical saved takes chooses one enrollment. Use the two other recorded takes per prompt as queries. The selected phrase supplies true repeats. The competing prompts supply nearby unsaved messages. Seven groups cover 17 speaker-prompt combinations. No clip appears in both roles.

| Packet | Saved | True repeats | Nearby unsaved |
|---|---:|---:|---:|
| 01 | 2 | 4 | 6 |
| 02 | 3 | 6 | 8 |
| 03 | 2 | 4 | 6 |

The recordings are genuine distinct files with nominal prompt labels. They were previously used for development. Speaker identity separates libraries. The release does not support a new-session claim. Keep counts by person and by repeat status. Compare correct automatic matches on repeats with wrong insertions and manual offers on changed messages. A policy that always abstains would miss every repeat.

## Voiced inventory

No eligible voiced pair was available for local replay. Of 8,320 [TaL80 training-speaker prompts](clean-prior.md), 65 candidate pairs span 35 speakers. None have both source videos in the local TaL cache. These are text leads only. The 200 [CREMA-D clips](paired-5000.md) contained no matching same-actor contrasts. The 2,830 WildVSR prompts had no qualifying contrast even across the complete pool, and the source lacks reliable speaker IDs. Voiced clips should stay separate from silent articulation in any later study.

## Reproduction

Run from the repository root against local public caches. Use `prepare` once for a new folder. The default packet at `/tmp/ls5k/contrast-pairs/packet` is already prepared. Verification checks the manifests, exact file sets, notices, crop bytes and separate answer key.

```sh
server/.venv/bin/python -B server/prime/contrast_pairs.py --public-data-only inventory
server/.venv/bin/python -B server/prime/contrast_pairs.py --public-data-only prepare
server/.venv/bin/python -B server/prime/contrast_pairs.py --public-data-only verify
```

The blind packet SHA-256 is `95908c018c6c87c5fa37cacf77063281218f2415a1c0a816844ea9724252cac4`. Only the four numbered folders under `blind/` enter replay. Their query records have empty phrase and beam fields. Keep `sealed/key.json` separate. For authorized replay, iterate over `contrast_pairs.packets(root)` in order, passing each `(folder, n, count)` to `native_memory.run(folder, "Quick", n, count)`. Concatenate records without sorting, then call `contrast_pairs.score(root, records)`. Panels 01 and 03 have identical index ranges. Their order cannot be recovered from those indices alone.

Use [Zhang et al., SoniSpeech](https://doi.org/10.7298/xjjr-9m85) under [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/) and [Pandey and Arif, LipType](https://www.theiilab.com/pub/Pandey_CHI2021_LipType.pdf) for research evaluation only. Preserve the attribution and crop notices. Keep recordings, labels and results local and out of releases.

## Mac result on the selected pairs

Using Quick and the same comparisons, the [previous matcher](../../models/results/anchor-changes.json) automatically substituted the wrong saved message twice on the 59 SoniSpeech changes and made three other wrong manual offers. The [updated matcher](../../models/results/vocative-changes.json) made zero wrong automatic substitutions and five wrong manual offers. [PersonalNames](../../LipSyncApp/Decoding/PersonalNames.swift) requires supporting words for a saved name before [automatic reuse](../../LipSyncApp/Decoding/VisualPhraseMatcher.swift). The user can reject the suggestion. These two mistakes informed the rule, so this is a regression check.

Both versions left all 20 changed phone messages alone and recognized one of 14 phone repeats automatically, with four additional correct suggestions. The full and quarter-library phone tests retained their totals. The source includes this change. The earlier preview package predates it. The repository stores aggregate counts only. Keep the blind inputs, answers, recordings and individual predictions out of model bundles.
