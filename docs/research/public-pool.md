# More speakers and a separate silent test

This experiment asks whether ordinary speech video and additional genuine silent recordings help the same compact reader recognize people it has never trained on. It uses only public material. The private [Quick trial](silent-practice.md) is separate.

## Evidence behind the data choices

- [TaL](https://arxiv.org/abs/2011.09804) contains silent and ordinary spoken material. The original [speaker split](../../server/prime/speaker_split.py) provides 555 silent training videos, 97 development videos and 101 test videos. The pools contain 58, 12 and 12 people respectively. The [voiced importer](../../scripts/tal_auxiliary.py) restricts ordinary videos to those 58 training speakers and rejects existing silent prompts. Its first 5,000 selected clips passed processing. Audio and ultrasound never enter the model.
- [SoniSpeech](https://doi.org/10.7298/xjjr-9m85) adds 1,248 genuinely silent training clips from a single person. Limit that source to 278 examples per pass, rotating until all examples have appeared. Both TaL and SoniSpeech are used here under CC BY-NC 4.0. Preserve source notices and review terms before any distribution.
- The [LipType study](https://www.asarif.com/pub/Pandey_CHI2021_LipType.pdf) supplies an external research check. The [importer](../../scripts/liptype_eval.py) examined 4,320 entries from the public ZIP. It rejected ambiguous GRID versions, repeated or empty video files, and groups with too many recordings. The 867 eligible recordings cover 10 speakers, 342 LRS prompts and 525 everyday phrase recordings. There are only 60 distinct nominal prompts, repeated across participants and lighting. The ZIP's zero-based phrase numbers map to the one-based README labels. They describe intended prompts, not independent transcriptions of actual performance. The [scorer](../../server/prime/liptype_score.py) counts tracking failures as empty predictions and reports a second score conditional on successful tracking. Inference sees only frames.
- The [MELDER study](https://theiilab.com/pub/Pandey_CHI2024_MELDER.pdf) includes walking recordings. A SHA-256 audit of the full public ZIP found 346 distinct nonempty video payloads among 783 entries. There are 59 empty files, 490 entries with conflicting duplicate identifiers and three extras. All 180 walking files belong to duplicate groups. None were used for scoring. The [audit](../../scripts/melder_eval.py) requires an independently verified key before admitting any clip.
- The [SSR7000 proxy archive](https://zenodo.org/records/16934924) has placeholder labels in its text indexes. We excluded it. An LLM guessing an unknown sentence from a visual prediction would reinforce the same mistakes we need to measure. No outside model was used to label this study.

## Evaluation plan

All four trials start from identical stock weights. See the [worker instructions](../../server/prime/README.md) for the training commands. Stock and Research are frozen comparison points. The fixed projection and encoder architecture keep deployment cost comparable. Trainable weights include all 12 encoder blocks and the projection. The frontend, CTC head and attention decoder are fixed.

The cheap greedy CTC pass selects an epoch within each arm. A six-beam attention search with CTC rescoring chooses between the four finalists on the same development set. [Freeze](../../server/prime/pooled_gate.py) records the winner and the SHA-256 of the weight packet before opening the test sets. A change in training loss alone can never install a reader. The 101-clip TaL test has been reported on in a prior round. LipType is new to this study but shares some phrase domains with upstream training. The GPU model, quantized Mac reader, personal vocabulary and cleanup must be measured separately.

## December 25 results

The four five-pass runs covered 6,803 distinct public training clips in total. Each pass included the same 555 silent TaL clips. The two SoniSpeech runs added 278 rotating silent clips per pass from a pool of 1,248. The voiced run added 1,000 different ordinary speech videos per pass. The selected fourth pass had therefore used 4,000 of those 5,000 videos. The number of optimizer updates also varied between runs.

| Training variant | Selected pass | Greedy word errors | Six-beam word errors | Exact out of 97 |
| --- | ---: | ---: | ---: | ---: |
| TaL with crop shifts | 3 | 473 | 450 | 6 |
| TaL and SoniSpeech | 3 | 469 | 451 | 6 |
| TaL and SoniSpeech with shifts | 3 | 470 | 473 | 5 |
| TaL with shifts and ordinary speech video | 4 | 462 | 435 | 5 |

The [Prime evaluation](https://app.primeintellect.ai/dashboard/evaluations/rt3kdn3lz0934utcswq05161) reports the greedy validation step. The primary selection criterion was fewest six-beam errors across 761 development words. Stock made 681 errors and the prior Research reader made 463. The selected packet has SHA-256 `26f08f49900e0b7ed4ea247e6876a7fdcdb53ce2eaa5d6893c1e4dfc29db96ce`.

| Public test | Stock | Research | Selected |
| --- | ---: | ---: | ---: |
| TaL word errors out of 812 | 765 | 608 | 560 |
| TaL exact phrases out of 101 | 0 | 1 | 0 |
| LipType word errors out of 4,877 | 3,795 | 3,517 | 3,390 |
| LipType exact phrases out of 867 | 81 | 98 | 109 |

One LipType tracking failure counted as nine deletions for every model. Of the 11 additional exact LipType phrases relative to Research, the everyday subset gained 13 and the LRS subset lost two. Even a selector that knew the expected answer and picked the best of the three guesses would still make 3,029 word errors on LipType. Better visual candidates are necessary.

## Larger reader and language cleanup

[FLARE Large](https://huggingface.co/Anony94/FLARE-checkpoints) scored 695 word errors on the 761 development words using our [visual-only port](../../server/prime/usr2_eval.py) with a five-way search. This is specific to this preprocessing and implementation. The [USR 2.0](https://github.com/ahaliassos/usr2) weight download hit a quota limit, so we have no score for it.

We gave [Qwen2.5-1.5B-Instruct](https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct) only the decoder's three guesses, without a prompt list, references or personal context. Its [rewrites](../../server/prime/cleanup_trial.py) reduced errors on 10 clips and increased them on 29, taking the total from 435 to 643. A wider visual search alone reduced errors to 418. Restricting Qwen to [scoring the visual candidates](../../server/prime/beam_rank.py) with weight 0.3 reduced this to 415. On the separate 812-word TaL test, wider search took errors from 560 to 550 and Qwen raised them to 551. The best possible choice among all 40 still leaves 437 word errors. These experiments did not change the app's cleanup.

## Mac decision

We adapted the selected encoder separately using the same 28 authorized examples as [Quick](silent-practice.md). The 12 evaluation clips stayed on the Mac. The new candidate made 7 errors on the original 38 words and 15 on the 41 newer words. Quick made 4 and 11. Quick remains selected for testing. The same checks have been used repeatedly, so they provide a regression check with limited evidence about future use.

In a separate replay of Quick, increasing the search width from 6 to 12, 24 and 40 gave 11, 12, 13 and 13 raw errors on the newer words. Median elapsed times across the 12 clips were 188, 295, 448 and 696 ms respectively. The timings include file reads and cleanup and exclude capture, insertion and app startup. GPU rescoring and the Mac's joint search use different algorithms. Width six remains the default. To reproduce the width study on public clips, run the release executable with `--study-reader`, set `LIPSYNC_BENCHMARK` to the directory containing the manifest and grayscale frames, and set `LIPSYNC_POLICIES=original,beam12,beam24,beam40`.
