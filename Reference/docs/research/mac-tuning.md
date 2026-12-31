# Mac reader tuning · 25 December 2026

The goal was to improve live drafts and final recognition while keeping the camera off between holds and retaining existing corrections. All experiments ran locally on the M1 Pro. No raw text, images or model weights appear here.

## What changed

The [live reader](../../LipSyncApp/Decoding/CoreMLDecoder.swift) starts with a fast CTC alignment at 11 frames. From 17 frames it uses sentence decoding with personal hints. It can stop as soon as the end token wins, and revises a maximum of 160 frames. [Session](../../LipSyncMac/Session.swift) allows only one pending draft and cancels it at release. Final decoding still uses the complete hold and scores alternatives. Strong, unambiguous whole-recording matches take priority over an alias. The [cleanup pass](../../LipSyncApp/Decoding/LocalCleanup.swift) now skips generation for one safe choice and gives ambiguous decisions 450 ms. This removes automatic LLM punctuation on otherwise unambiguous text.

The detector warms up once with a synthetic gray frame. The Mac follows the overlapping face during each hold and omits trailing copies of a lost mouth pose. No camera access is required for warmup. Capture tests used synthetic data.

## What we kept and rejected

The [decoder study](../../LipSyncMac/ReaderStudy.swift) swept 11 configurations on the original 18 fitting prompts and 13 older corrected recordings with hints disabled. The existing personal adapter had already seen some of this material. These were tuning examples. Changing CTC weight from 0.10 to 0.02 reduced edits from 35 to 32 on 173 words. Mirroring, combining both views, increasing exposure and changing crop scale did not beat that score. On the six reserved prompts the lower weight increased edits from 4 to 6. We kept 0.10 for release. The early, revisable draft uses 0.02.

The [training study](../../server/transfer_study.py) compared rates 0.0005, 0.001 and 0.0015 after two and four passes. Each fit used only the 18 training prompts. Each distinct correction phrase had equal weight in selection. The winner used 0.0015 for four passes. Across three additional folds of the 18 training prompts, errors fell from 41/116 with the prior projection training recipe to 35/116. All six fewer errors came from one fold.

The selected recipe then fit 18 prompts and 14 full correction clips without extra name fragments. The regular worker reproduced the same exported projection byte for byte using its **Optimize** option. It retained the six reserved prompts for selection.

| Reader on six selection phrases | Stock | Prior personal | New personal |
| --- | ---: | ---: | ---: |
| Training worker, word errors out of 38 | 6 | 4 | 2 |
| Quantized Mac, word errors out of 38 | — | 4 | 3 |
| Quantized Mac, exact phrases out of 6 | — | 4 | 5 |

Reusing six phrases to select updates makes them a validation set. These results cannot predict accuracy on a new day or in another room. The quantized app can differ from the training worker. The newest corrected clip became training data during refitting.

## Replay of the release build

The draft comparison uses the final available window from each saved recording, without visual replay. It does not measure all intermediate drafts during a hold. The previous system used a 100-frame greedy window. The new system uses a 160-frame ranked window and the new adapter.

| Word errors | 24 calibration clips, 154 words | 14 corrected clips, 72 words |
| --- | ---: | ---: |
| Previous adapter and previous draft | 33 | 32 |
| New adapter and previous draft | 24 | 27 |
| New adapter and ranked draft | 9 | 9 |
| New final reader with hints, before visual memory | 9 | 9 |
| Full pipeline including visual memory and cleanup | 9 | 0 |

The corrected clips were already in the private replay index. A perfect replay score measures recovery of those examples. For ordinary use the better test is a new set of recordings, including near matches, other names, numbers, negations and longer phrases.

Median release processing measured 156 ms on calibration and 152 ms on corrections. This covers decoding through cleanup in a warm process, excluding camera shutdown and insertion into the destination. The public sample took 428 ms from release to cleaned text in the final smoke run. Earlier measurements with the original cleanup varied with system load. No live camera-to-editor timing was measured.

### Similar names and false positives

With each recording and its derived segment excluded from its own visual lookup, all five eligible full-name introductions and five isolated name segments matched. None of 72 unrelated calibration windows triggered the separate repeated-name detector. The learned projection had seen the full recordings, so the exercise isolates the lookup behavior.

The first similar-name test deliberately supplied a single incorrect full name as the only spelling hint. This forced one wrong insertion across 38 clips. The final policy gives unconfirmed multiword entries a maximum bonus of 5.5, while full phrases supported by a saved correction retain a maximum of 8. Selecting a name for import does not create a visual training example. The final control run inserted the wrong name zero times. With seven saved hints the intended name ranked first in all six relevant recordings and was absent from the other 32. This is a regression check on one supplied name and one control, not an estimate across a contact list.

## Reproduce on a local Mac

These checks read the current local archive and output only aggregate results. The first sweep uses the 13 oldest available corrections within the replay window as its historical cohort. Replacing or deleting examples changes that split.

```sh
reader="$HOME/Applications/LipSync.app/Contents/MacOS/LipSync"
"$reader" --study-reader
"$reader" --study-reader --test-split
"$reader" --study-reader --report
"$reader" --check-repeats
"$reader" --smoke-test
server/.venv/bin/python server/transfer_study.py
```

The training study writes a temporary private candidate and report. To evaluate the candidate, set `LIPSYNC_STUDY_PROJECTION` to its projection file for the study command. The study never installs its candidate. **Learning → Recordings → Optimize** runs the fixed whole-phrase recipe and promotes it only if its validation word errors beat both stock and active. Routine saves still train with aligned name segments. Keep the original checkout for local training.
