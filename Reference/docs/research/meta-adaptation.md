# How much of a four-phrase fit should transfer?

**Completed. The cross-day result changed direction on repeat.** Learn four numbers on other speakers that control how far to move the projection and three groups of attention layers toward a personal fit. Freeze those numbers before enrolling anyone in the evaluation. The question is whether a new speaker makes fewer errors on *different* silent sentences, including on later days. All inputs are mouth video and enrollment transcripts.

## Why this test

The [24-shot comparison](reader-progress.md) found fewer word errors with projection plus attention than with projection alone in nine paired comparisons across two people. More passes overfit TaL1. An earlier [single projection step](overnight.md) learned channel multipliers and scored 569 errors on 812 words, behind the frozen model's 560. Here we preserve the entire existing fit and estimate the usefulness of its final updates on subsequent utterances. A one-number control measures what simple changes in overall update strength can achieve.

[Yeo et al.](https://arxiv.org/abs/2409.00986) combine visual LoRA with prompt tuning. [Park et al.](https://arxiv.org/abs/2609.28988) report a substantial seen-wording advantage and cross-camera transfer after minutes of adaptation. Both motivate holding language fixed and excluding repeated texts. [Kashiwagi et al.](https://arxiv.org/abs/2305.14203) document the shift from voiced to silent articulation. [LipLearner](https://stfang.me/assets/pdf/Liplearner_CHI_23_size_reduced.pdf) tests held-out recording conditions for a fixed command vocabulary. Its classification results cannot predict novel-sentence error rates. The episodic design draws on [Klejch et al.](https://arxiv.org/abs/1808.10239) in acoustic recognition. Four-phrase silent transfer across days remains an open question.

## Fit on training speakers only

1. Start from [`day_transfer.stock()`](../../server/prime/day_transfer.py). The new clean priors have already trained on these source queries. The historical mixed prior saw TaL1 and 39 of its check prompts. Keep both out of the primary study.
2. Use the [pinned plan](../../server/prime/clean_prior.py). Validate with `approved(plan, "first")`, then `scan(Path("silent"), plan["silent"], SILENT_NOTICE, set(plan["excluded_crop_hashes"]))`. Require 455 distinct ordinary silent takes, 54 speakers, distinct normalized prompts and hashes. Retain [credits and noncommercial terms](clean-prior.md).
3. Group by `clean_prior.user(row)`, sort each by `id` (three-digit take index), and set each path to `silent/{id}.gray`. Use one episode per person with at least five takes. Take `rows[:4]` for enrollment and `rows[4:8]` for the outer objective. Record included and excluded counts and the episode digest. Compute `few.features` separately per person and partition to isolate padding effects.
4. Reuse [`personal_study.fit`](../../server/prime/personal_study.py) with the [panel attention recipe](../../server/prime/clean_panel.py), seed 42, four passes, batch one, FP32, frozen reader in evaluation mode, no augmentation. This gives 16 updates to rank-16 projection and rank-4 query/value adapters in all 12 blocks. Fit once per speaker. Cache the detached result for both outer learners.

For each weight, the fit returns an **absolute replacement** `U`. Compute `D = U − W₀` from the unchanged base. Each group gets `g = 2 sigmoid(θ)` initialized at one. Group 0 is the projection. Groups 1–3 cover blocks 0–3, 4–7 and 8–11 respectively, sharing each gain across queries and values. Apply `W₀ + g D`. Smaller gains shrink updates, larger gains amplify them. Never rescale both LoRA factors.

For each source speaker minimize [`joint_loss`](../../server/prime/finetune.py) on the one to four later utterances in one masked batch plus `0.01 mean((g − 1)²)`. Use Adam on θ alone, learning rate 0.05, gradient norm cap 1, four sweeps. Precompute one schedule by shuffling sorted speaker IDs each sweep with a persistent `random.Random(42)`. Give the tied scalar and four-gain fits identical schedules and one step per person per sweep. Save the final values with the base, code and plan hashes. No checkpoint selection.

During the outer step, temporary linear hooks can return `out + g * F.linear(args[0], D)`. Freeze the base, keep autograd enabled for gains, and remove hooks in `finally`. Check finite gradients, unchanged base and hook-versus-folded logits within FP32 tolerance. At inference fold once into the original packet layout. Use the exact stock and fitted tensors for endpoint controls. The model needs no extra layers.

Budget at most 864 support updates and 432 outer batches, with no source beam decoding or second-order gradients. The 25 dense deltas occupy about 56 MiB per speaker in FP32. Cache on CPU if needed. Time the first three episodes and a decode batch before committing a few GPU minutes. Report actual elapsed time separately.

## Locked evaluation

Use a separate protocol with [panel](../../server/prime/clean_panel.py) grouping and decoding. Keep query answers local, validate every prediction ID before opening them, and reuse identical per-person features and raw beam width six. Disable phrase memory, cleanup and adaptation to query images. Decode six arms from the same fits.

| Arm | Weight update |
| --- | --- |
| Stock | None |
| Attention | Own fit at full strength |
| Scalar | Own fit with one learned gain |
| Grouped | Own fit with four learned gains |
| Other attention | Next sorted person's full fit, wrapping at the end |
| Other grouped | Same donor with four learned gains |

Primary comparison is grouped minus attention in first-choice word errors, paired by speaker. Report corpus WER, first-choice exact gains and losses, per-speaker directions, bootstrap interval and exact sign flips via `clean_panel.compare`. Also report the difference between that change and the donor change. A similar improvement for mismatched fits suggests generic regularization. Donors differ in both identity and wording, so the comparison cannot isolate anatomy.

Run development once (10 people, 39 checks, 294 words). Advance only if grouped beats stock, full attention and scalar on errors, preserves at least the full fit's exact count and beats the grouped donor. Freeze before the separate nine-person panel (41 checks, 335 words). Report failures too. These public checks have prior benchmark exposure. Small differences with wide intervals remain inconclusive.

**Cross-day replication.** [TaL80 records each speaker once](https://ultrasuite.github.io/data/tal_corpus/). Use [`tal_sessions.reserve()`](../../server/prime/tal_sessions.py) separately. Filter the interleaved support by `session == 1` for exactly four clips. Preserve original IDs and day metadata for scoring, assigning one common person key for adaptation. Skip day two. Compare the four own/stock arms on all 82 fixed checks from days 3–6 (851 words), reporting each day and the total. This measures persistence for one speaker. It cannot establish population-wide durability or expected accuracy on a phone.

## Results · 26 December

The [training implementation](../../server/prime/meta_gains.py) used 53 public speakers. Each contributed four clips for 16 within-speaker updates and four others to evaluate the proposed gains. Across 848 inner updates we learned a global factor of 1.414 or separate factors of 1.428, 1.177, 1.637 and 1.467. The multipliers apply to changes from each initial parameter, never to the base parameter itself. We fixed all four at the terminal epoch. [Evaluation](../../server/prime/meta_transfer.py) used frozen gains and independently fitted support sets for the other people.

Word errors with exact messages in parentheses. Each hardware block uses its own controls.

| Four calibration phrases per person | Words | Frozen stock | Ordinary fit | One factor | Four factors |
| --- | ---: | ---: | ---: | ---: | ---: |
| Ten development speakers, H100 | 294 | 268 (1) | 253 (1) | 246 (1) | 243 (1) |
| Later days, one speaker, H100 | 851 | 520 (1) | 484 (2) | 478 (2) | 481 (2) |
| Ten development speakers, A100 | 294 | 268 (1) | 250 (1) | 249 (1) | 249 (1) |
| Later days, one speaker, A100 | 851 | 520 (1) | 481 (2) | 486 (2) | 488 (2) |
| Nine comparison speakers, A100 | 335 | 325 (0) | 300 (0) | 280 (0) | 280 (0) |

The H100 screen passed before opening the comparison set. Its development advantage fell from ten edits to one when repeated on the second GPU. The other person's adapter improved eight edits on that repeat, so the apparent gain need not be speaker-specific. Across the nine comparison speakers the grouped update helped six, hurt two and tied one. The two-sided exact sign-flip probability was 0.086. One shared gain achieved the same number of word errors. None of the 41 sentences was exact. Later days on A100 regressed. Keep ordinary fitting as a control. The aggregate reports and training trace are archived locally. The two GPU blocks reuse the same people and clips.
