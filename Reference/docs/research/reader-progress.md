# Silent dictation on the Mac, 26 December

Two separate questions motivated this round. Can the reader recognize an earlier correction in a new recording without inserting a phrase by mistake? Can the reader improve on a new sentence with only a few examples per person?

## What reached the signed preview

The installed Quick reader remained running throughout this test. The opt-in preview starts with Personal. [The launcher](../../scripts/try-mac.sh) validates the ZIP, signing requirement, entitlements, and privacy descriptions. Preview and installed sessions share saved examples. Reader selection in preview is temporary. Each model below was tested with the same recognition code in an isolated headless process. None of the experimental public checkpoints replaces Quick or Personal.

### Remembered messages

[Native replay](../../server/prime/native_memory.py) exercised the Mac encoder, six-way search, saved motion signatures and insertion policy. Each speaker gets a separate memory. One recording per distinct prompt supplies the label and its visual example. Queries are different recordings. No correct text is passed to the decoder. The phone split has 134 enrollments and 234 queries for development. Its other five users have 189 enrollments and 309 queries. These are repeated prompts based on the [LipType study](https://stfang.me/assets/pdf/LipType_CUI_25.pdf). Prompt labels can disagree with what was actually mouthed.

| Quick with a fixed correction library | Word edits | Complete phrase correct |
| --- | ---: | ---: |
| Phone, raw | 1,070 / 1,736 | 41 / 309 |
| Phone, previous automatic matches | 1,025 / 1,736 | 58 / 309 |
| Phone, first preview | 712 / 1,736 | 138 / 309 |
| Phone, signed preview with the extra word check | 725 / 1,736 | 136 / 309 |
| TaL1, raw | 134 / 510 | 10 / 53 |
| TaL1, previous automatic matches | 130 / 510 | 12 / 53 |
| TaL1, first preview | 120 / 510 | 14 / 53 |

The first preview on phone made 105 correct automatic decisions and no wrong ones. With each true target removed, no false insertion in 309 checks. Another 61 correct manual suggestions were available. These are **excluded** from the 138. Always returning the nearest item would have recovered 296/309 when the intended answer is guaranteed to be in the library. It would force a saved phrase on an unrelated message as well. The [matcher](../../LipSyncApp/Decoding/VisualPhraseMatcher.swift) uses duration, agreement over time, margin over competing corrections, markers for meaning and forced CTC alignment against the current clip. The extra evidence runs only for full correction examples in preview. It reuses the encoder output. The median matching time was 1.435 ms, 95th percentile 2.572 ms after warm-up. TaL1 had 13 repeats and 40 unrelated messages. Seven repeats triggered, up from five. No false match.

Another test held the first 96 public short messages fixed as the correction library and tried 300 different prompts from 26 other sessions of the same person. No insertions or manual suggestions, including the leave-one-item-out controls. Matching took a median of 2.18 ms. Quick on its own made **1,995 errors across 2,426 words, with 2/300 exact** on this unfamiliar speaker. The zero false matches do not validate open-ended accuracy. A looser Python rule triggered on 1/300 unrelated attempts and 8/300 with a deliberately misleading library. That rule was rejected. The simulated Python readers and native Quick have different weights.

### What changed after testing partly filled libraries

[Partial libraries](../../server/prime/memory_safety.py) assign one quarter of known recordings to memory by stable hash, leaving most queries without a saved answer. In development the first preview made five incorrect automatic replacements. Two were wrong repeats and three were for messages absent from memory. On weak alignments with a small lead over another example, require a four-character word shared with at least one of the three visual candidates. Otherwise offer the match for review. This retained all 19 correct automatic choices in 61 repeats and removed all five false insertions. Wrong manual suggestions increased from two to seven. These are the examples used to design the check.

On the other five public users the signed preview recovered 25 of 74 repeats automatically and offered 13 more. No unrelated recording among 235 produced a saved suggestion or replacement. With the complete library the new count was 103 correct automatic decisions and 63 manual suggestions. Two former automatic choices now require review, costing two exact phrases. The library with each true answer removed again triggered zero automatic matches on 309 checks. In [near matches](change-pairs.md), five out of 14 similar messages still got the wrong manual suggestion. A suggestion always requires an explicit choice.

### Private checks

The [chronological replay](../../server/prime/field_replay.py) starts with an empty correction library and adds each label and any derived name span only after predicting. Personal may have already trained on some examples. This exercise measures the behavior of the saved library. It is unsuitable for estimating accuracy on new text.

| Reader | Raw errors and exact | Visual repeats recovered | Guarded errors and exact | Wrong auto | Wrong manual offers |
| --- | ---: | ---: | ---: | ---: | ---: |
| Quick | 35/88, 0/16 | 3/5 | 28/88, 6/16 | 0 | 2 |
| Personal | 27/88, 5/16 | 4/5 | 24/88, 8/16 | 0 | 0 |

Neither reader triggered or suggested a saved message on 12 unrelated holds. In four synthetic conflicting introductions per reader the previous visual name resolver substituted all four. Requiring compatible name evidence in the candidate text rejected all four. The separate four decoy-only name checks also had zero triggers. There were no standalone name queries after a corresponding introduction, so this transfer is unmeasured. The replay now reports wrong replacements and offers for the same guarded path used for scoring.

### Timing, cleanup and empty holds

* [FrameTimeline](../../LipSyncApp/Timeline/FrameTimeline.swift) keeps accepted frames when the Mac strips trailing tracking misses. A second floating-point rounding step previously lost a 40 ms slot on 40 of 290 release positions at one 30 Hz clock origin. The new logic agreed with the timeline in 3,480 synthetic checks. The Mac also rejects stale final frames. Stabilized recognition retains the corresponding native clip for subsequent learning, so changing stabilization will not mix geometries in future fits. Older untagged examples remain unchanged.
* [The audit](native-gap-audit.md) exposed a case where a weak ending stopped a likely continuation. Final joint search now uses the three-completion bound and gives sequences that consume all available frames one more ending call where possible. An unresolved competitive prefix at the 96-call cap is withheld. Synthetic empty decisions require 99.9% agreement from each head, with no accidental CTC fallback. Both cleanup stages protect opposite meanings, negation, dates and quantities.
* [Practice replay](../../server/prime/native_views.py) verified the same 1,443 positions from 16 archived wide takes. A stable crop reconstructed from old landmarks is only an approximation to camera-time stabilization. Personal errors fell from 36 to 31 on the first ten and 14 to 13 on the other six. The exact counts held at one and two respectively. Quick got worse on its first ten fitting clips, from 11 to 16 errors. It improved from 11 to 10 on the other six with three exact. Stabilization remains optional.
* Both real Mac readers returned text on 16/16 single-frame holds and 16/16 with simulated independent luma noise even after the strong empty-evidence check. [FrozenMouth](../../LipSyncApp/Timeline/MouthActivity.swift) compares the 24 central 8×8 block means to the initial frame, subtracting the common brightness change. A single distinct pose keeps the entire hold. A one-level threshold rejected six dim phone recordings, so the preview uses half a luma level. Both readers then returned no text on all 32 controls. All 16 genuine practice recordings in both views kept their original scores. [Swift replay](../../scripts/frozen_mouth.swift) rejected every artificial frozen copy and zero whole recordings across 1,503 TaL, 866 LipType, 224 stabilized support and check clips, and 624 short SoniSpeech clips. This is a regression set, including the clips which informed the change. All the actual [dynamic non-speech controls](no-speech.md) passed the freeze check. General silence detection is a separate problem.

### Quiet holds on real cameras

[QuietHold](../../LipSyncApp/Timeline/MouthActivity.swift) tests for a stable mouth shape despite rigid shifts and changes in exposure. The rule considers 25–375 frames at 25 Hz and bypasses low contrast and invalid geometry. Every tested displacement at offsets of one and four frames must leave less than 0.18 of normalized residual. [CTCSearch](../../LipSyncApp/Decoding/CTCSearch.swift) independently requires that no individual nonblank, non-EOS piece reaches 20% probability anywhere in the hold. Both conditions must hold. The Mac preview returns no words before attention, fallback, correction lookup or cleanup. The installed app and iPhone release paths are unchanged.

[Native activity replay](../../server/prime/native_activity.py) recorded numeric measurements only. Before this check both readers produced words on every control. Each person contributed a single prompted swallow, its first and last one-second window and potentially a visibly closed subset of those windows. The rows overlap. These figures count **unwanted text remaining**, lower is better.

| Set | Number | Previous | Quick preview | Personal preview |
| --- | ---: | ---: | ---: | ---: |
| Development, whole swallow | 12 | 12 | 3 | 5 |
| Development, edge windows | 24 | 24 | 1 | 1 |
| Development, visibly closed | 20 | 20 | 0 | 0 |
| Different people, whole swallow | 12 | 12 | 9 | 9 |
| Different people, edge windows | 24 | 24 | 5 | 5 |
| Different people, visibly closed | 18 | 18 | 2 | 2 |

Each set uses 12 people. Ten people per set contributed to the visibly closed group. One test person's first swallow followed a calibration instead of being take 001. Excluding this person leaves four unwanted insertions out of 22 windows and eight out of 11 full takes on both readers. The visually closed subset is unchanged. No test case determined the thresholds. All 36 controls and three labeled captures per reader per split also ran through the actual preview release path. A weak piece distribution alone cannot reliably distinguish silence from a short message.

* Both readers preserved every labeled comparison message on development (97 TaL and 49 short LipType) and test (101 and 58). Short phone messages are the 12 shortest recordings per user, or all available if fewer.
* The motion screen alone preserved 3,216/3,217 labeled messages across historical sets. Personal suppressed the one additional flagged recording. Quick kept it. Inspection found no visible articulation for that prompt, but it remains a nominal rejection. This was a selected case outside the short-message comparison.
* Swift and the [offline implementation](../../server/prime/quiet_motion.py) agreed on all 3,273 development and historical comparisons. Median optimized Swift motion-check cost was 19 µs and the 95th percentile 79 µs. This excludes encoder time. Neither motion check flagged any of the 59 user recordings. Native and reconstructed Practice scores were unchanged for both readers.
* Closing the preview and reopening the installed app restores the previous reader selection. The preview ZIP was verified again after extraction. The installed executable, its process, reader preference and protected learning artifacts did not change during packaging. The checks do not establish a general false-insertion rate for phone or laptop use.

## How much can a handful of recordings buy?

The following are **research runs**, using only public inputs on Magical-Test. The 24-clip experiments use a six-wide attention search with final CTC rescoring. They do not use the user's words, prompts at inference, saved phrase retrieval or language cleanup. First-choice word edits and exact messages count. A prediction failure counts as a full deletion. The Mac uses quantized weights and joint prefix search. GPU timings and app latency are different quantities.

### Speakers and data

1. [SoniSpeech](https://doi.org/10.7298/xjjr-9m85) supplies silent laptop-camera video of **one speaker**. [Support](../../server/prime/session_reserve.py) includes six examples each from four training sessions. The 200 check messages from sessions 017–020 contain 2,866 words. The nested 42 shorter ones have 286 words. The first 12 support examples repeated twice and all 24 distinct examples have the same update count. On the historical mixed prior, errors went from 2,006 (two exact) to 1,642 (four exact) and 1,474 (six exact). All four sessions improved for 24 vs repeated 12, but the exact two-sided sign-flip p-value is 0.125. Short messages scored 252, 198 and 200 errors with one exact in each condition.
2. A second [short-message sample](../../server/prime/short_report.py) has 300 clips and 2,426 words from 26 other sessions of that person. The nested 163 shorter messages contain 1,117 words. The original check uses stabilized crops and this second check uses MediaPipe. Training and evaluation use disjoint sessions within the short-message experiment. A historical 1,248-clip specialist is contextual and has seen much more material from that speaker.
3. [TaL1](second-speaker.md) supplies a separate person recorded on six days. The 24 support clips come from days 1–2. The remaining 82 different prompts on days 3–6 have 851 words. The historical prior had already seen this speaker and 39 of those prompts. Use stock or the [disjoint prior](clean-prior.md) for this check. Stock gave 520 errors and one exact. After repeating the first 12 support clips twice it gave 390 errors and three exact.
4. The main [TaL](https://ultrasuite.github.io/data/tal_corpus/) comparison still uses 97 development recordings from 12 people, 761 words. Its historical regression set has 101 recordings, 812 words. Many previous experiments have examined these splits. They do not constitute a fresh product test. Bulk work uses material under the sources' noncommercial research terms.

### Which weights should learn?

[Speaker depth](../../server/prime/speaker_depth.py) and [cross-day replication](../../server/prime/day_transfer.py) use a rank-16 update to the 512-to-768 projection at 0.00125. The attention arm also learns rank-four query and value updates in all 12 transformer blocks at 0.00025. This adds 147,456 training parameters. The full encoder arm updates every encoder weight at 0.000004 in addition to the projection adapter. Each run sees the same 24 clips in the same order over four passes. The table shows **word errors (exact messages)** with seed 42.

| Reader and independent check from fitting | Projection | Also adapt attention | Also adapt full encoder |
| --- | ---: | ---: | ---: |
| Stock, SoniSpeech 200 | 1,481 (4) | 1,433 (6) | 1,477 (7) |
| Stock, SoniSpeech 300 | 1,428 (25) | 1,363 (27) | 1,394 (23) |
| Stock, TaL1 82 | 392 (2) | 374 (4) | 363 (4) |
| Mixed, SoniSpeech 200 | 1,474 (6) | 1,411 (7) | 1,418 (5) |
| Mixed, SoniSpeech 300 | 1,460 (20) | 1,401 (21) | 1,419 (23) |

[Seeds 7 and 77](../../server/prime/repeat_depth.py) replicated the direction on stock. Nine out of nine error comparisons favored updating attention, across just **two people** and the same clips. Exact-message counts varied. The [longer fit](../../server/prime/attention_dose.py) overfit. All six 12-pass variants got worse on TaL1. [Training both views together](../../server/prime/paired_attention.py) compared a second mirror view against the same pair with a consistency loss on CTC frames and next-token distributions. Both used 96 updates. The mirror-only arm reduced errors in five of nine comparisons, tied once and increased them three times. Adding consistency gave mixed word counts and lowered exact matches on TaL1 in two seeds. Keep the four-pass recipe. The 300-clip comparison names now identify their actual baseline, including the shorter fit.

### Does it work for Parker?

[Private replay](../../server/prime/private_depth.py) is Mac-only. The fixed 42 fitting examples are 18 original silent clips, 10 early Practice takes and 14 prior corrections. The 17 separate clips are six calibration examples, six other Practice takes and five later messages. All 119 words were repeatedly examined over the course of development. There is no blind estimate of future accuracy. Each overlay was folded into an isolated six-bit encoder and replayed through the signed build's headless decoder in a temporary app copy. The raw and cleaned counts matched.

| Mac reader | Errors / 119 | Exact / 17 |
| --- | ---: | ---: |
| Installed Quick | 38 | 7 |
| Frozen Personal | 32 | 9 |
| Stock plus projection, 42 examples | 36 | 7 |
| Stock plus attention and projection, 42 examples | 33 | 8 |
| Stock plus attention and projection, 32 without Practice | 32 | 7 |

The 42-clip attention fit took 62.8 seconds on three low-priority CPU threads excluding feature preparation, export and verification. The 32-clip run took 49.3 seconds. Neither beat Personal. No private recording, transcript, result-level prediction or model went to Prime in this round. The isolated fit packets and score totals are private files outside the app's training directory.

### Public weights tried in isolation

We repeated the 42-example fit above with two [clean public readers](clean-prior.md), using the [same private protocol](../../server/prime/private_prior.py). Equal weighting of examples between silent and voiced training sources gave 33/119 errors and 7/17 exact. Balancing the two speaking modes gave 32/119 and 8/17. In this trial local cleanup changed one correct sentence into an incorrect one for each reader, giving 34/119 with 6 exact and 33/119 with 7 exact. The local model sometimes finishes after the time limit. A later replay of the same decision varied. Neither model surpassed Personal.

### Can another language model prevent the last change?

[Mac probe](../../scripts/check-cleanup-agreement.swift) and [paired replay](../../server/prime/cleanup_agreement.py) on 5,000 cached public examples per reader, 75,114 words each. Reuse the three original candidates. Count only a supported Apple selection with the same word count as the first candidate. Keep that decision only if the bundled masked model prefers it. Other changes are held at the original first candidate for this test. This isolates a single decision and cannot measure total shipping cleanup.

| Frozen reader | Raw errors (exact) | Apple selection | Also require masked agreement |
| --- | ---: | ---: | ---: |
| Base | 38,720 (179) | 38,710 (181) | 38,717 (180) |
| Archived personal projection | 38,581 (182) | 38,579 (182) | 38,578 (182) |

On Base, requiring agreement cut harmful changes from seven to three and useful changes from 17 to six. On the archived personal projection those counts were six to two and eight to five. Only 332 of the 10,000 cases qualified to run the first stage at all. Median and p95 on those cases were 346 and 421 ms. The second check added 6 and 18 ms on 145 changes. The 450 ms deadline did not alter the measured selections here. No general veto ships based on this result. The December 30 integrity check found that the archived and active Personal projection files were byte-identical. Decoder changes and saved context can still affect output.
