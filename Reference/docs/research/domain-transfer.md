# Does the silent reader depend on its training camera?

**Test the image borders first.** The [clean prior](clean-prior.md) transferred unevenly across SoniSpeech sessions. One measurable difference between the cameras occupies exactly one quarter of every input image. Whether this affects recognition is still unknown.

## Training pixels checked

I checked SHA-256 against each public training inventory, then viewed each byte array as `uint8[T,88,88]`. A top match requires **every** pixel in rows 0–10 to equal the corresponding pixel in row 11. Bottom compares rows 77–87 with row 76. Left and right use the same rule on columns. Counts below are frames. No evaluation footage or answers entered this audit.

| Public input | Clips | Frames | Top | Bottom | Left | Right |
|---|---:|---:|---:|---:|---:|---:|
| [TaL80 silent](../../server/prime/clean_prior.py), approved `plan["silent"]` | 455 | 67,633 | 67,633 | 67,633 | 0 | 0 |
| [SoniSpeech smoothed enrollment](../../server/prime/session_reserve.py), `support/index.json` | 24 | 1,720 | 0 | 0 | 0 | 0 |
| [SoniSpeech conversation training](../../server/prime/conversation_pack.py), `conversation.tar` | 300 | 25,104 | 0 | 0 | 0 | 0 |

[TaL preprocessing](../../scripts/tal_scale.py) scales to 88 × 66 and extends the top and bottom rows. The [voiced converter](../../scripts/tal_auxiliary.py) and clean prior use that same routine. The 8,320 voiced crops were on the worker, so their layout is inferred from the code. Padding is a **corpus cue** shared by both speaking modes. It cannot alone explain the silent versus voiced gap within TaL.

## First experiment · keep the mouth pixels fixed

Use the [24-shot protocol](../../server/prime/clean_transfer.py) on stock and the frozen equal-example clean prior. Compare the unchanged SoniSpeech view with `np.pad(x[:,11:77,:], ((0,0),(11,11),(0,0)), mode="edge")`. Assert middle pixels and frame counts are identical and that the operation is a byte-exact identity on TaL. Apply before normalization and temporal padding. Earlier [crop replication](crop-replication.md) changed smoothing, centering and geometry together. The [camera augmentation](../../server/prime/frontend_study.py) changed scale and lighting. This intervention changes none of those.

Fit each backbone and view separately on identical support, then decode only its matching view. Use the existing projection plus Q/V fit, four passes, seed 42, raw width six. Four fits cost 384 updates. On the 300 shorter checks, report clean edge minus clean original in first-choice word errors, exact gains and losses, and the same change on stock. A more negative change on clean supports a training-camera interaction. Require fewer errors than both unchanged models and no exact losses in aggregate before advancing.

If promising, repeat with `mode="reflect"` to remove the same context without flat strips. A similar benefit weakens the replication-specific explanation. Confirm fixed arms on the other 200 checks, resampling by session. Both cohorts have prior exposure and one speaker. Count failures as deletions. Keep answers local. No extra encoder pass or future frame is needed. [Zhang et al.](https://arxiv.org/abs/2003.03206) found useful signals beyond the mouth, and [GLip](https://arxiv.org/abs/2509.16031) combines local and global information under degraded viewing. Both studies give a reason to check for harm when removing context. Neither establishes a benefit on unvoiced speech.

## Independent fallback · change temporal sensitivity at the first convolution

[Ribeiro et al.](https://www.isca-archive.org/interspeech_2021/ribeiro21_interspeech.pdf#page=4) found duration and articulation differences between modes with no direct correlation to WER. [Kashiwagi et al.](https://www.isca-archive.org/interspeech_2023/kashiwagi23_interspeech.pdf#page=4) improved silent recognition with cross-mode viseme supervision on ten phrases. Open sentences require their own test. [Lip Slow-Fast](https://www.mdpi.com/1424-8220/22/10/3732) separated static and dynamic cues in spoken word recognition. The following low-cost adaptation is a hypothesis derived from that distinction.

On untouched crops, split each of the [64 first-layer kernels](https://github.com/mpc001/auto_avsr/blob/182b62837773ab01052d4ac21ef1d2203ea7d267/espnet/nets/pytorch_backend/frontend/resnet.py#L195-L223) into its five-frame mean and residual `R = W − mean_time(W)`. Fit `W′ = W + 0.15 tanh(a) R` with one zero-initialized scalar per output channel alongside the same Q/V fit. The residual sums to zero at every spatial position, preserving responses to static input except within two frames of temporal padding. The [training module](../../server/prime/temporal_gain.py) compares four arms. Identity keeps the original kernel. Dynamic scales its temporal residual. Static scales the five-frame mean alone. Whole scales the entire kernel. Every arm fits the same projection and query/value adapters, with gradient clipping separate from the 64 optional gains. Use [the existing grouped frontend replay](../../server/prime/lowshot_advance.py), scalar learning rate 0.0025, and frozen normalization. Fold the new kernel once before decoding. Verify static interior equivalence, inspect quiet-hold false emissions and reject a gain confined to padded boundaries.

This changes sensitivity to local motion directly. [Paired alignment](../../server/prime/align_transfer.py) matches block-six trajectories, [phone and viseme CTC](../../server/prime/phone_aux.py) supervises transcripts, and [activation calibration](../../server/prime/session_normalization.py) changes population statistics. None separately controls the static and varying parts of the first filter. Require improvement over all three controls on separate sessions before combining any interventions. Retain the [public research credits and terms](silent-transfer-sources.md).

### Frozen comparison

[Worker](../../server/prime/camera_study.py) arms use the order enrollment view followed by query view. A forward pre-hook applies the same row indices to the normalized tensor, preserving all padding zeros. The tests compare it byte-for-byte with the transform before normalization. For each reader we run three frozen views, three matching fits, and the four crossed fits where only enrollment or only testing changes. This design measures the inference-only intervention separately. Primary on the 300 short messages is clean `edge_edge` versus both stock and clean `original_original`. Require fewer errors than both and at least as many exact messages. Compare stock's edge effect and the reflected border as controls. Repeat the same protocol on the 200 other sessions. New support weights are local to the experiment, never shared across people.

A separate [LipType panel](../../server/prime/phone_generalization.py) uses the first verified take in archive order per speaker and prompt. Reserve eight prompts across the entire dataset with a greedy cover of the availability matrix. Enroll four of those per speaker and score one take of every available other prompt. One user only had one recording. Development covers four other people and 110 queries. The comparison group has five people and 157 queries. They share the same 52 prompt texts. No enrolled text is in either set of queries. Published labels represent the requested phrase, not necessarily the actual performance. Previous retrieval work examined the same participants and other takes of these phrases.

Score phone development separately. Require clean `edge_edge` to beat both unchanged readers by word count with no net exact loss before testing this camera intervention on the five additional phone users. No selection of alternative crops using those five users. Always archive failed comparisons.

**Development screen, before the five additional users.** With clean weights, matching the borders at both stages reduced errors from 470 to 461 in 624 words, keeping 9/110 exact. It helped only one of four people and cost two exact messages while gaining two others. The stock result was 520 (6) unchanged and 520 (3) with both stages changed. The screen technically passes, weakly. Run the same ten arms on the comparison users. Also report the previously defined enrollment-only control as an exploratory observation. It gave 453 (10) on development, with all four people improving. This observation does not change the primary treatment or criterion.

## Results on the fixed splits

The [scorer](../../server/prime/camera_scores.py) checked all three candidates in the original view and kept the answers on the local machine. Entries below are word errors (exact utterances). The first two rows per cohort change reader initialization. Each column after the first fits on the same labeled support. “Setup only” applies replicated rows only in those examples.

| Public clips | Initial reader | No fit | Unchanged | Matched edges | Setup only | Matched reflection |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Phone 110, 624 words | Stock | 538 (6) | 520 (6) | 520 (3) | 510 (4) | 555 (5) |
| | Clean | 495 (8) | 470 (9) | 461 (9) | 453 (10) | 473 (7) |
| Phone 157, 895 words | Stock | 610 (21) | 589 (26) | 584 (23) | 571 (24) | 693 (13) |
| | Clean | 516 (27) | 510 (24) | 544 (24) | 504 (27) | 588 (19) |
| Short 300, 2,426 words | Stock | 1,968 (3) | 1,367 (27) | 1,470 (18) | 1,474 (20) | 1,647 (16) |
| | Clean | 1,918 (3) | 1,399 (22) | 1,481 (22) | 1,388 (25) | 1,497 (16) |
| Other sessions 200, 2,866 words | Stock | 1,925 (2) | 1,435 (6) | 1,575 (5) | 1,439 (9) | 1,732 (7) |
| | Clean | 2,030 (2) | 1,397 (9) | 1,563 (3) | 1,476 (6) | 1,674 (5) |

Reject matched edges. On the five comparison users, 24 messages improved, 41 worsened, and the clean prior lost 34 words against identical enrollment without padding. The exploratory setup-only variant helped four of five people and gained four exact messages while losing one. That six-error improvement has a speaker-resampled 95% interval of −6.11 to +4.48 WER points. It failed to transfer to the other SoniSpeech sessions, losing 79 words and three exact messages. The latter sets have one common speaker, 24 setup examples and different crop pipelines. They cannot establish which factor caused the difference. Retain all pixels.

## First convolution experiment

The [controlled kernel trial](../../server/prime/temporal_benchmark.py) exactly reproduced the unchanged predictions for all three output places in all six reader and cohort combinations. The numbers are word errors (exact phrases). The same 24-example fit was used on both sets of SoniSpeech sessions. All other fitted weights and settings followed the ordinary attention recipe.

| Data | Reader | Identity | Dynamic | Static | Whole kernel |
| --- | --- | ---: | ---: | ---: | ---: |
| Phone development | Stock | 520 (6) | 518 (6) | 522 (6) | 517 (6) |
| | Clean | 470 (9) | 468 (10) | 465 (10) | 466 (9) |
| Short 300 | Stock | 1,367 (27) | 1,365 (26) | 1,359 (27) | 1,373 (26) |
| | Clean | 1,399 (22) | 1,420 (21) | 1,419 (22) | 1,386 (23) |
| Other sessions 200 | Stock | 1,435 (6) | 1,452 (6) | 1,436 (6) | 1,437 (7) |
| | Clean | 1,397 (9) | 1,388 (8) | 1,400 (7) | 1,415 (8) |

The dynamic gain failed the criterion on phone development with either initialization. The five additional users stayed closed for this intervention. No method reliably improved both session cohorts. Real quiet-hold validation stopped at this failed gate. No production change. Aggregate reports are retained locally. The A100 was released and the team inventory returned zero active workers.
