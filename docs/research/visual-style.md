# Two small tests of silent speaker adaptation

26 December 2026 · Public research protocol and synthetic tests

**Try hidden-unit scaling first.** It needs only the user’s existing silent enrollment and the same number of fitted parameters as the current attention fit. A second, independent test asks whether the local timing of real silent speech makes voiced training examples more useful. No additional user recordings, language model or second inference pass are needed for either test.

[Previous results](clean-prior.md#other-recording-sessions) make broad transfer the main hurdle. With 24 clips and identical attention adaptation, the clean TaL prior beat stock by 85 word edits on TaL1 and 38 on the 200 SoniSpeech checks, but lost by 32 edits and five complete messages on the other 300 checks. These are only two people. [Learning four multipliers for completed weight updates](meta-adaptation.md#results--26-december) changed direction across GPU repeats on later days. A cheaper fit should be compared with the strongest ordinary fit on the same hardware.

## 1. Spend half the attention parameters on visual feature selection

**Question.** Can the reader learn which existing movement features to emphasize for a new user? [Luo et al., Tables 4 and 6](https://arxiv.org/pdf/2310.05058#page=8) learned enhancement and suppression for visual speech. Their GRID WER improved from 9.59% to 5.61% with one minute of adaptation, but CAS-VSR-S68 character errors increased from 19.37% to 20.69% at one minute. Both datasets contain voiced performances. [Deng et al., sections 3–4](https://arxiv.org/pdf/2206.12045#page=2) provide the simpler hidden-unit scaling rule. Their acoustic Conformer preferred scaling after convolutional subsampling, so our choice of visual feed-forward layers is a hypothesis.

Keep the [rank-16 projection](../../server/avsr.py#L24-L34) and fit three arms independently. Q/V means the query and value matrices in each of the 12 visual attention blocks. All counts below exclude the shared 20,480 fitted projection parameters.

| Arm | Q/V rank | Hidden-unit scales | Parameters beyond projection |
| --- | ---: | ---: | ---: |
| Ordinary | 4 | 0 | 147,456 |
| Smaller attention control | 2 | 0 | 73,728 |
| Proposed | 2 | 73,728 | 147,456 |

* Each rank removed saves `24 × (768 + 768)` parameters. Each block has [two feed-forward modules](https://github.com/mpc001/auto_avsr/blob/182b62837773ab01052d4ac21ef1d2203ea7d267/espnet/nets/pytorch_backend/encoder/conformer_encoder.py#L75-L85), each with [3,072 hidden units](https://github.com/mpc001/auto_avsr/blob/182b62837773ab01052d4ac21ef1d2203ea7d267/espnet/nets/pytorch_backend/e2e_asr_conformer.py#L30-L40). Supply one zero-initialized vector `a` per module. Use a pre-hook on [`w_2`](https://github.com/mpc001/auto_avsr/blob/182b62837773ab01052d4ac21ef1d2203ea7d267/espnet/nets/pytorch_backend/transformer/positionwise_feed_forward.py#L20-L31) in `feed_forward` and `feed_forward_macaron` to multiply the post-ReLU input by `g = 2 sigmoid(a)`. Initialize the two rank-two arms identically. Fix the scale-vector AdamW rate at 0.0025. Clip that group separately at norm one, preserving the [usual adapter clipping and order](../../server/prime/temporal_gain.py#L141-L186).
* Before decoding, remove hooks and scale **columns** of each original `w_2.weight` by `g`. Leave the output bias unchanged. Store only the vectors between fits. Materialize the matrices for one person at a time and restore all original weights, even on failure. Test identity at zero, folded versus explicit FP32 logits, and exact restoration. This modifies the active hidden channels in every frame. The [first-kernel study](domain-transfer.md) changes the image filters and the [meta study](meta-adaptation.md) scales entire fitted weight changes.
* On the multi-person panel, also pair each person’s proposed projection and Q/V fit with the next sorted person’s scale vectors. No refit is needed. Similar results after swapping suggest generic regularization. A penalty for swapping can also reflect joint optimization of the vectors and attention, so it cannot prove an anatomical effect. Advance only if the proposal beats both fitted controls and the swapped version on the panel.

## 2. Give a voiced training clip the local timing of its silent counterpart

[TaL syllable rates](https://www.isca-archive.org/interspeech_2021/ribeiro21_interspeech.pdf#page=3) averaged 2.66/s aloud and 2.21/s silent. Duration alone did not explain the recognition errors. [Visual speech at different rates](https://la.disneyresearch.com/wp-content/uploads/The-Effect-of-Speaking-Rate-on-Audio-and-Visual-Speech-Paper.pdf#page=3) can change which movements appear. A time warp cannot create omitted gestures. In our [previous trials](overnight.md#public-model-comparisons), random tempo gave 459 development errors, tempo plus per-channel blending 441 and ordinary continuation 435. [Extending quiet periods](overnight.md#0330-mountain--learning-when-to-pause) regressed on both external checks.

Test a training-only variant of [guided time warping](https://arxiv.org/abs/2004.08780). The [existing alignment code](../../server/prime/align_transfer.py#L94-L186) penalizes disagreement between hidden states. Here an actual silent rendition provides a clock for a **new supervised input**. The ordinary transcription loss remains unchanged. [Zheng et al.](https://arxiv.org/pdf/2304.05574#page=3) support using aligned same-prompt recordings for silent speech reconstruction, but their system also uses tongue ultrasound.

1. **Freeze a small source pool.** Locally intersect the [554 verified training pairs](silent-transfer-sources.md) with the [455 approved TaL80 training IDs](../../server/prime/clean_prior.py#L181-L207) before extracting features. Retain the [same-session, speaker and transcript checks](../../scripts/tal_pairs.py#L73-L138), identical token IDs and distinct crop hashes. The separate 8,320 voiced examples exclude these prompts. Exclude TaL1, all panel speakers and all reserved prompts. Sort eligible IDs by SHA-256 of `warp-v1/` plus ID. Take the first occurrence of each person until 32. Pin this list. Never stage the unfiltered pair archive for a TaL1 evaluation.
2. **Estimate timing once.** Using the frozen clean reader, capture the unpadded block-six states of each pair. Apply [clip centering, cosine costs and banded dynamic time warping](../../server/prime/align_transfer.py#L94-L158) with silent rows and voiced columns. Keep the lowest-cost 24 of the 32 using the original ID for ties. Restore hash order. For each silent row `i` take the mean matched voiced index `p[i]`. For lengths `n` silent and `m` voiced set the endpoints to 0 and `m−1`. Assert monotonicity, finite indices and both lengths at least two. Record alignment costs, total length ratios and deviation from linear timing.
3. **Construct four replay versions.** Interpolate the original unpadded 512-dimensional voiced frontend features at the coordinates below. Use the original transcript, verify CTC feasibility, and keep exactly `n` positions in every arm. No synthesized pixels, altered checks or additional teacher loss.

| Added training example | Coordinates or source | What it checks |
| --- | --- | --- |
| Real silent | Original silent features | Would ordinary replay suffice? |
| Uniform | `i × (m−1)/(n−1)` | Same total stretch |
| Misplaced timing | `m−1−p[n−1−i]` | Same local step sizes in reverse order, with speech still running forward |
| Proposed | `p[i]` | Timing attached to the corresponding movement |

4. **Fit ordinary rank-four Q/V plus projection.** At update `t` from zero, use source pair `t mod 24` and the usual shuffled personal example. Evaluate [the normalized joint loss](../../server/prime/finetune.py#L266-L310) separately for each, then backpropagate `0.8 × personal + 0.2 × replay`. Separate calls preserve one-clip padding. Include the ordinary no-replay fit. Only the four replay arms match computation. At 24 shots each source appears four times. Four-shot users all see the same first 16 sources.

The clean prior has already seen the silent source clips. Its benefit from repeating those clips may differ from its benefit from seeing new footage. **The main contrast is aligned versus misplaced timing**, which holds source pixels, transcript, final duration and the distribution of interpolation steps fixed. Require fewer errors than all three replay controls on both screens. Repeat that contrast after [cyclically exchanging complete personal fits](../../server/prime/clean_panel.py#L124-L143) in both arms on the multi-person panel. A similar improvement with another person’s fit supports a general replay benefit and weakens the case for personalization.

## Common screen and limits

Use the [equal-example clean checkpoint](clean-prior.md#results-with-sealed-query-text). Keep the original crops. Reproduce [ordinary adaptation](../../server/prime/personal_study.py#L78-L120) with four shuffled passes, seed 42, FP32, frozen normalization, projection rate 0.00125 and Q/V rate 0.00025. On 24-shot panels, run stock ordinary adaptation in the same job as a practical reference. Finish all fits before extracting query features. Keep references local. Raw width-six decoding only, with failed tracks counted as deletions. Retain the [noncommercial terms](clean-prior.md) and source credits. No new inference architecture is required. The hidden-unit test has a blinded runner. The timing test remains a proposal.

* **Primary, after the four-shot screen.** Fit once on the existing 24 silent SoniSpeech clips. Score the [300 short recordings](reader-progress.md#speakers-and-data) across 26 other sessions, 2,426 words. Require at least 25 fewer edits (one percentage point) and no net exact-message loss relative to both ordinary readers. Show the existing 5–8-word subgroup separately. This threshold is a proposed practical screen.
* **First screen for breadth.** On [TaL80 development](clean-prior.md#new-tal80-speakers), use four examples for each of ten people, then 39 checks on other texts. Require lower total errors than ordinary clean, no net exact loss and more people improving than worsening. Additional mechanism controls above must pass here too. Four-shot transfer cannot establish a population result at 24 shots.
* **Cost.** Per fitted arm the two screens total 256 optimizer updates and 339 first-choice decodes. Each replay update takes two single-clip losses. A cheaper first stage runs the ten-person panel alone, 160 updates and 39 decodes per fitted arm. Stop a failed arm before the 300-message run and retain the negative result. Hidden scaling needs no additional source footage. Run it first. Freeze both designs separately before opening results. Do not combine the treatments during screening.
* **Replication.** Only for a passing design, repeat against matched controls at seeds 7 and 77, then check the other 200 SoniSpeech messages using the same enrollment, [TaL1 days 3–6](second-speaker.md) using its own 24, the nine-person TaL80 comparison and [phone users](domain-transfer.md#frozen-comparison) at four shots. Report each set and seed, changes in exact hits and substitutions, deletions and insertions, plus paired intervals resampling people or sessions. Keep the four-session result descriptive. These clips have previous benchmark exposure. A gain isolated to one person or camera cannot support a general switch.

## Running the hidden-unit study

Use the [blinded runner](../../server/prime/hidden_benchmark.py) and [fit implementation](../../server/prime/hidden_scaling.py) in the public CUDA environment for [clean_panel.py](../../server/prime/clean_panel.py). Add `reader_average.py`, `clean_transfer.py`, `attention_dose.py`, `repeat_depth.py`, `hidden_scaling.py` and `hidden_benchmark.py` under `prime/`. Keep the verified Auto-AVSR vendor tree, vocabulary, `base.pth`, and the equal-example `clean-fit/epoch-004.pt`. The [fixed checkpoint and corpus hashes](../../server/prime/reader_average.py) identify that prior. The worker needs neither the historical prior nor a language model. Stage only `panel-dev/` with its source notice, ordered index and grayscale crops for the first screen. Keep sealed keys and all query transcripts local.

Run this command from the worker's public study root.

```sh
python -Bu prime/hidden_benchmark.py --public-data-only predict \
  --split dev --output hidden-dev.json
```

Return the unchanged prediction file to the scoring machine. From `server/`, use the public root `/tmp/ls5k` or supply `--root` to point to its equivalent. Check the printed SHA-256 against the score report's `predictions_sha256`. Keep raw predictions out of shared reports.

```sh
python -B prime/hidden_benchmark.py --public-data-only score \
  --split dev --predictions hidden-dev.json --output hidden-dev-scores.json
```

The four-shot screen runs three fits and an independent replay of ordinary Q/V rank four with [the existing adapter](../../server/prime/personal_study.py). The fifth comparison swaps only the hidden gains in the proposed fit. This costs 640 optimizer updates and 195 decoded utterances across ten people. A single-person set of feed-forward weights is folded for decoding and then discarded. The score includes the maximum absolute difference in replay weights per person, first-choice disagreements and complete beam disagreements. A first-choice disagreement blocks advancement even if aggregate WER reproduces. CUDA training can vary slightly between runs.

**Use the all-clip result to decide whether to continue.** On TaL80, `advance` requires fewer word errors than ordinary, smaller and swapped controls, at least as many exact messages as ordinary, and more people helped than hurt relative to ordinary. Every arm must include every query in index order. Only after these checks on the prediction packet does the local scorer read sealed references. The report gives paired 95% intervals, exact hits gained and lost, and per-arm substitution, deletion and insertion counts. The 5–8-word subgroup and best-of-three metrics cannot trigger advancement.

After a pass, stage the approved blind `reserve/` and `continued-blind/` directories. The following optional paired run uses one set of 24-shot fits for both SoniSpeech cohorts. Omit `--also-reserve-output` to defer reserve prediction entirely. The worker writes the later packet before starting the reserve decodes.

```sh
python -Bu prime/hidden_benchmark.py --public-data-only predict \
  --split later --output hidden-later.json --also-reserve-output hidden-reserve.json
```

On the local machine, score the later panel first.

```sh
python -B prime/hidden_benchmark.py --public-data-only score \
  --split later --predictions hidden-later.json --output hidden-later-scores.json
```

The 24-shot panels replace the donor with a stock Q/V rank-four fit on the same device. Require the replay check, fewer errors than the smaller attention fit and no exact loss relative to either ordinary reader. For later, require at least 25 fewer errors than **each** ordinary reader. For the two secondary 24-shot panels require at least one fewer. Use the corresponding split and fresh filenames in both commands for `reserve` (200 checks), `days` (TaL1, stage only `tal-sessions/`, 82 checks) or `test` (TaL80, stage only `panel-test/`, 41 checks). A paired reserve packet already contains predictions. For independent replications, use `--seed 7` and `--seed 77` separately at prediction and scoring, with distinct output files. Replication runs share the original evaluation examples.

[Harness tests](../../server/tests/test_hidden_benchmark.py) use synthetic support, simulated model calls and invented references. Run `python -B -m pytest -q tests/test_hidden_benchmark.py tests/test_hidden_scaling.py` from `server/` to check the protocol and fit implementation. These tests provide no evidence of improved recognition.

## Hidden-unit screening result

The [scored development panel](../../models/results/hidden-units.json) covered 39 queries and 294 reference words. Ordinary rank-four attention and the equal-budget hidden-unit variant each made 191 errors and got one message exactly right. One query improved, one worsened and 37 tied. The smaller attention control made 197 errors and the swapped control made 192, both with one exact message. Repeating the ordinary fit reproduced every beam.

The proposed variant failed the primary comparison. It did not advance to the larger 24-example panels. This result concerns hidden-unit scaling alone.
