# A second English speaker for the 24-clip transfer check

**Start each arm from stock Auto-AVSR.** The archived TaL1 videos support a comparison of 24 distinct silent examples against 12 repeated twice, plus zero-shot recognition. There are 82 later recordings with different prompts, including 46 short messages. This tests adaptation across sessions for one more person. It does not estimate accuracy for a population or for spontaneous phone use.

The [TaL release](https://ultrasuite.github.io/data/tal_corpus/) by Ribeiro and colleagues has one professional English voice talent recorded across six sessions in TaL1. TaL80 has 81 people recorded once each. The public archive has 1,371 eligible TaL80 silent recordings after the [original duration screen](../../scripts/tal_scale.py). Of those speakers, 78 have 17 usable takes each and the others have 14, 15 and 16. None supports even 18 silent examples plus independent checks. TaL1 has 132 eligible silent recordings. Use only `sil` and `xsil` lip videos. The [corpus paper](https://ultrasuite.github.io/papers/tal_corpus_SLT2021.pdf#page=3) describes the recording apparatus. Keep the source credit, transformation notice and [CC BY-NC 4.0 terms](https://creativecommons.org/licenses/by-nc/4.0/) with the package.

## Prior exposure

The [5,000-clip comparison](paired-5000.md) already decoded all 132 TaL1 recordings. The [earlier repeat study](overnight.md) used day one as a library, day six as repeats and days two through five as unrelated checks. The one-per-speaker pilot also used day five, take 021. The [earlier four-example study](../../server/prime/fewshot_pack.py) has no TaL1 rows. **Every query here has previous benchmark exposure.** Its text is unseen by this adaptation fit. No previous outputs, saved phrases, user data or cleanup rules enter this comparison.

The [original speaker split](../../server/prime/speaker_split.py) included 68 silent TaL1 takes in its 555 training videos. The first 5,000 auxiliary voiced clips include 71 more from this person. Of the 82 new checks, 39 appeared in the 555. Report the other 43 (400 words) as a separate sensitivity check. Even this subset would share the speaker with a mixed checkpoint. No stock pretraining exclusion is claimed.

Across TaL1's 106 normalized prompts, 88 also appear in TaL80. The pinned indexes for 8,921 voiced TaL training candidates, 867 LipType items and 1,922 previously catalogued SoniSpeech rows have no normalized match. The check ignores case, whitespace, underscores and punctuation. It compares whole prompts and allows individual words to recur.

For a future prior trained only on other people, first exclude all 68 silent TaL1 examples and the 32 other training recordings with matching prompt text. This leaves 455 of 555. Also exclude the 71 TaL1 voiced examples, leaving 4,929 of 5,000. The same prompt purge leaves 79 of 97 development and 77 of 101 test examples. Freeze those new splits and retrain from stock before using them for selection.

## Frozen split

Day one and day six pair exactly on shared prompt numbers 004–029. Days two through five each have 20 distinct prompts numbered 004–023. Keep all of day two and add day-one takes 006, 007, 009 and 022. They are the first day-one examples of lengths 3, 11, 15 and 9 in the old training set. Selecting previously used prompts here preserves the other prompts for independent checks against that set. Drop the 22 unused day-one takes and the four corresponding day-six repeats of support prompts. The resulting 106 clips have 106 distinct normalized references and 106 distinct crop hashes.

| Session | Use | Clips | Words | 5–8 words | Words in short clips | Frames at 25 Hz |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 1 and 2 | Fit | 24 | 192 | 16 | 117 | 3,226 |
| 3 | Check | 20 | 151 | 15 | 106 | 2,894 |
| 4 | Check | 20 | 167 | 12 | 92 | 2,807 |
| 5 | Check | 20 | 147 | 18 | 129 | 3,004 |
| 6 | Check | 22 | 386 | 1 | 8 | 4,943 |
| **All checks** | **Primary** | **82** | **851** | **46** | **335** | **13,648** |
| Checks outside the 555 | Subset | 43 | 400 | 24 | 178 | 6,635 |

The first half uses day-one takes 006 and 009 and day-two takes 006, 008, 009, 010, 012, 015, 017, 019, 022 and 023. The remaining support recordings form the second half. Both halves have 12 clips, 96 words, 74 distinct words, eight short clips, 1,613 frames and the same session mix. Of 233 balanced ways to select ten day-two clips given those day-one pairs, maximize the smaller vocabulary size, then the sum of vocabulary sizes, then the sorted ID tuple. This selection uses only support text and duration. The complete set has 133 distinct words.

The [packer](../../server/prime/tal_sessions.py) checks the original prompt lines and the presentation times of all 52,109 source video frames from the MP4 timing, composition and edit tables. All 132 clips agree with their archived frame counts. The visual track remains usable in `day1_no_vid_sync` despite the missing cross-modal sync. The archived importer picks the nearest image at each 40 ms step before the last source timestamp, breaking ties toward the earlier frame. It scales grayscale to 88 × 66 and extends the edges by 11 rows above and below. Fit material spans 129.04 seconds and checks span 545.92 seconds. No audio or ultrasound is used.

## Run and score

From the repository root, with the pinned public files present, choose a fresh output directory. This command only prepares the packet.

```sh
server/.venv/bin/python -B server/prime/tal_sessions.py --public-data-only pack \
    --public /tmp/ls5k --output /tmp/ls5k/tal-sessions
```

Send only `tal-sessions.tar` (130,785,280 bytes, SHA-256 `bf5d69f0f674be31148dca4bf33db62b0497a9ab0fcacf11308055d2d7840cb9`) as data. Keep `sealed/manifest.json` local. The archive holds 106 numbered crops, credits and a pinned index with references only for the 24 training clips. Extract in the worker's current directory. Call `support, checks = tal_sessions.reserve()`. The loader checks the inventory, lengths and index digest. The existing [feature loader](../../server/prime/fewshot_study.py) verifies each crop's hash.

For the projection controls, use `support[:12] * 2` and `support` in the pinned order. Four passes at rank 16 and learning rate 0.00125 give each fit 96 updates, 768 reference words and 12,904 video frames. Keep all checks out of fitting. Restore stock before each arm. Use raw width-six decoding for every arm. Score other recipes separately against the same controls.

Return one ordered list per arm containing 82 lists of one to three hypotheses in check order. Locally call `tal_sessions.metrics(root, predictions, keys=arm_names, contrasts=[(after, before)])` with the original local output directory. A blank first choice counts as a full deletion. Missing rows fail validation. The [standard scorer](../../server/prime/paired_report.py) computes total substitutions, deletions and insertions divided by total reference words. Report first-choice exact counts separately from exact matches available among three choices. No text or original filenames appear in the aggregate.

Report all 851 words first, then the short and outside-555 subsets. Day six contributes 386 words but just one short clip. Inspect session counts alongside the aggregate. Negative percentage-point changes favor the candidate. The paired bootstrap resamples complete sessions. With only four sessions, the smallest possible two-sided exact sign-flip probability is 0.125. Treat the intervals as descriptive.

## Additional public leads

The [Silent Speech Challenge](https://www.interspeech2020.org/uploadfile/pdf/Mon-S%26T-2-8.pdf#page=1) describes 2,342 silently articulated English training utterances and 100 test utterances with 60 Hz lip video from one person. The [historical download directory](https://ftp.espci.fr/pub/sigma/) listed only its parent during this audit. [SSR7000](https://github.com/supernaiter/ssr7000) describes 7,384 training utterances plus 100 test utterances from one person. Its [original folder](https://drive.google.com/drive/folders/1DqI2WVa1S8CRIsrDQvUYbTKJVxHE_rfn?usp=sharing) still returned HTTP 404. The current [proxy release](https://zenodo.org/records/16934924) has [previously audited placeholder labels](public-pool.md). Neither supplies a verified additional scoring set here.
