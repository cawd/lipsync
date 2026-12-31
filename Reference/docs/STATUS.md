# LipSync as of December 30, 2026

LipSync turns silently mouthed English into editable text. The Mac menu bar app is the primary prototype. The iPhone app and keyboard, local inference server, Safari test page and training tools share this repository.

**The most useful improvement so far is remembering a corrected phrase. New sentences are still unreliable.** On the Mac, Quick was selected when this snapshot was made. Personal had the best overall result on Parker's small replay set. The archive preserves both. No model was switched and no installed app was replaced while making this snapshot.

[Restore the models](MODELS.md) · [Build and use LipSync](../README.md) · [Training dashboard](../models/results/training.html) · [Experiment index](research/README.md)

## What works today

| Area | How to try it | Implementation |
| --- | --- | --- |
| Mac dictation | Focus a text field, hold Right Option, mouth a message and release. The shortcut is customizable. The pill shows tracking and revisable drafts. Turn off Insert on Release to review first. | [Menu bar app](../LipSyncMac/), [decoding](../LipSyncApp/Decoding/) |
| Corrections | Use **Save & learn** to keep the corrected phrase and visual example. **Learning** shows corrections, names, recordings, practice and training progress. | [Local worker](../server/mac_learn.py), [phrase matching](../LipSyncApp/Decoding/VisualPhraseMatcher.swift) |
| iPhone | Start with foreground capture. The custom keyboard handles the hold gesture, status, insertion and alternatives. Camera continuation across apps depends on device and OS support. | [iPhone app](../LipSyncApp/), [keyboard](../LipSyncKeyboard/), [shared contract](../CONTRACT.md) |
| Training and testing | The local server supports calibration, a Safari capture page and real or demo inference. The research tools compare public models, personal overlays and held-out results. | [Server setup](../server/README.md), [public experiments](../server/prime/README.md) |

The native path samples 88 × 88 grayscale mouth crops at 25 fps using AVFoundation and Vision. MLX or Core ML produces visual features. CTC and an attention decoder generate candidates. Optional cleanup chooses among supported readings and protects sensitive changes such as negations and numbers. Mac dictation runs locally with the microphone off. Native inference does not require a cloud training account.

An explicit correction can affect retrieval immediately. Training a new Personal projection runs separately and must clear held-out checks. Quick and Research stay frozen. The original 24-phrase calibration uses 18 fitting examples and six checks. The larger Practice sequence is optional.

## What the measurements say

Word error rate (WER) counts substitutions, insertions and deletions divided by reference words. Lower is better. An exact message has zero word edits after normalization. Read each section as a separate comparison.

### Parker's Mac

[Isolated Mac replay](research/reader-progress.md#does-it-work-for-parker) used six calibration holds, six practice holds and five later messages. These 17 clips have been examined repeatedly. They cannot predict accuracy on new conversations.

| Reader | Word errors / 119 | WER | Exact / 17 |
| --- | ---: | ---: | ---: |
| Quick, selected at snapshot | 38 | 31.9% | 7 |
| Personal, saved projection | 32 | 26.9% | 9 |
| New attention and projection fit, 42 examples | 33 | 27.7% | 8 |
| Balanced public starting model, then 42 examples | 32 | 26.9% | 8 |

Personal still missed 15 of 40 words on the five later messages. In the [timed replay](research/overnight.md#native-replay), median time through cleanup was 136 ms for Personal and 149 ms for Quick on the optimized path. These are warm, headless measurements. They exclude camera startup and delivery into another app.

In a separate chronological simulation, each correction entered memory after it was scored. Quick went from 0 to 6 exact messages out of 16, Personal from 5 to 8. Neither triggered a saved message on 12 unrelated checks. Some examples may have influenced the underlying Personal weights.

### Public clips

- **Broad benchmark.** On [5,000 paired clips](research/paired-5000.md), the base reader made 38,720 errors in 75,114 words, with 179 exact messages. The frozen personal projection made 38,581 errors, with 182 exact. This mix includes silent, voiced and acted footage. The small aggregate difference offers little evidence for general transfer. [Counts by source](../models/results/paired-5000.json)
- **Repeat recognition.** On [309 repeated phone prompts](research/reader-progress.md#remembered-messages) from five people, the guarded reader improved from 41 to 136 exact messages. Word errors fell from 1,070 to 725 in 1,736 words. Removing the correct entry yielded zero incorrect automatic matches in 309 trials. A complete correction library is a favorable case. The [partial-library test](research/reader-progress.md#what-changed-after-testing-partly-filled-libraries) recovered 25 of 74 repeats automatically.
- **Changed names.** On [59 similar but different messages](research/contrast-pairs.md), the latest source moved two wrong automatic substitutions to manual review. The cases informed the rule. The pre-existing preview predates this change.
- **More verified examples.** In the [streaming adaptation study](research/stream-adaptation.md), moving from 24 to 192 distinct prompts for one public speaker reduced errors from 1,492 to 1,020 on 300 later messages. Exact messages rose from 18 to 40. Repeating just the first 24 did not help. This was a research simulation. The app does not run that training schedule.
- **Cleanup.** On the [paired language-model check](research/reader-progress.md#can-another-language-model-prevent-the-last-change), constrained selection recovered only a handful of words. When the visual candidates all miss the intended phrase, a chooser cannot recover it reliably.

## Where to pick up

1. Keep the selected reader available. Compare Personal using **Model → Personal** on the original Mac. Record independent, later-session scores separately from these development checks.
2. Prioritize distinct, verified examples from ordinary corrections. Compare incremental replay against a fresh fit at the same step budget on additional speakers. Keep camera framing and session splits fixed.
3. Check new names, amounts, quiet holds and changed instructions before increasing automatic replacements. Report wrong insertions and manual offers alongside word errors, exact messages and latency.
4. Verify any improvement through the actual quantized Mac path. Recheck camera handoff on physical iPhones separately.

The [overnight notes](research/overnight.md) and [research reports](research/) preserve negative results and earlier decisions. The [archived dashboard](../models/results/training.html) opens locally after cloning. No account credentials, active jobs or personal recording archives are required to inspect it.
