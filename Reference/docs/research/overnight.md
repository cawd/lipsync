# LipSync overnight experiments

December 25–26, 2026 · Mountain time · Mac-first silent dictation

The installed app uses **Quick**. Do not change its model or restart it while collecting results. Training and evaluation are separate from the app. Work on the Magical-Test team only. Keep personal recordings out of public runs, dashboards, logs and evaluation uploads. This round used no external labeling service.

## Decision criteria

Measure mistakes per word, whole phrases exactly right, timing and regressions, including regular messages. WER counts substitutions, insertions and deletions. Selection on a few reused phrases can mislead. Recheck ambitious results on speakers and messages not used for tuning. A new model must earn a place in the Mac app through the actual quantized Mac pipeline. No training run can change the live reader.

## Mac replay

These are raw top-one errors followed by exact phrases in parentheses. Held clips receive no text hints, prompts, correction memory or language cleanup. There are only six reused calibration phrases, six newer practice phrases from a single session and five saved messages. The five messages include corrections and confirmations and may favor the reader active when they were recorded. The rows are exploratory comparisons on the same material.

| Reader | Calibration / 38 | Practice / 41 | Messages / 40 | Total / 119 | Exact / 17 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Personal | 3 (5) | 14 (2) | 15 (2) | 32 | 9 |
| Research | 13 (1) | 27 (0) | 9 (3) | 49 | 4 |
| Quick | 4 (3) | 11 (3) | 23 (1) | 38 | 7 |
| Half-strength Quick | 12 (2) | 15 (2) | 16 (1) | 43 | 5 |
| Field | 3 (4) | 15 (3) | 16 (1) | 34 | 8 |
| Personal plus Quick | 2 (4) | 13 (2) | 16 (2) | 31 | 8 |
| Personal plus Research | 4 (4) | 14 (2) | 12 (2) | 30 | 8 |

The [field replay](../../server/prime/field_replay.py) requires separate labels and numbered frames. It refuses repeated videos and cross-split prompt overlap. Personal is the original fixed projection snapshot. The dual study averages the two encoders' memory and CTC logits before one attention search. Median replay time for Personal was 166 ms, compared with 251 ms with Quick and 272 ms with Research. Two fewer word errors came with one fewer exact phrase and extra latency. No dual inference runs during normal dictation.

The [field fit](../../server/prime/field_transfer.py) used the Quick recipe with 14 explicit corrections in addition to 18 enrollment and 10 practice clips. The 42 training examples consisted of grayscale mouth crops and intended text. They were encrypted for a temporary private directory on the authorized GPU, decrypted there for the fit and removed after verifying the encrypted return. Only the Mac handled the 17 check examples. The four-pass training loss went from 1.260 to 0.491. Measuring only training loss or only practice results would give the wrong impression about generalization. The field fit was archived privately and remains inactive.

[Offline recropping](../../scripts/recrop_wide.py) reproduced all 1,443 original frame positions from the 16 saved practice takes. Old metadata lacks eye corners and mean face position. Approximating these with eye centers and nose reduced Quick errors from 11 to 10 on the newer six, preserving three exact matches. Leave stabilization optional until a paired train-and-evaluate study with the intended crop. Horizontal mirroring alone increased errors to 13, as did combining both encoder outputs.

### Correction recall

Run `cd server && .venv/bin/python prime/field_replay.py --recall` with the current signed Release build in DerivedData. [ReaderStudy](../../LipSyncMac/ReaderStudy.swift) decodes with Quick and starts a throwaway visual index. A label and any derived name span enter the index only after scoring that clip. There are no identical recordings, vocabulary hints, text replacements or cleanup. This test isolates visual recall from other ways the product can apply a correction.

Across 16 explicit corrections in chronological order, 5 had a prior matching phrase or name span. The visual index recovered 3, with zero wrong matches. Top-choice errors went from 35 to 32 on 88 words, exact from 0 to 3 of 16, and best-of-three errors from 25 to 22. These are deliberately hard recordings that elicited corrections. A separate check kept the final index frozen, rejected duplicate videos or overlapping labels and got zero false triggers on the 12 held calibration and practice videos. This does not establish a low false-trigger rate in general. Later messages include corrections and are excluded from this negative check.

None of these recordings was a standalone name following an earlier introduction with the same name. That particular transfer remains unmeasured. Both the chronological and negative checks require a visual signature and at least one candidate for every recording.

## Public model comparisons

Using 97 TaL development recordings from 12 held-out people, 761 words, no personal context. The [prior mixed model](public-pool.md) made 435 word errors with six-beam search and 462 with greedy CTC.

- [HearD](heard.md) scored 585 greedy errors for stock and 575 after adaptation, with zero exact phrases. The [SilentWhisper 3.5 visual reader](https://huggingface.co/alisharjeell/SilentWhisper3.5) made 566 errors and got two exact with its beam of four. Different decoders limit attribution. Neither is a promising replacement as tested.
- [Feature fusion](../../server/prime/view_study.py) before the main encoder reduced errors on development from 435 to 414. On the separate 101-clip test this increased errors from 560 to 564 on 812 words. Reject it. This fusion uses earlier features than the Mac study.
- Five-pass silent continuation, randomized tempo and tempo plus per-channel style blending scored 435, 459 and 441 errors respectively at their greedy-selected checkpoints. The starting model scored 435. The small gain in whole phrases for tempo came with more errors.
- [Matched supervision](silent-transfer-sources.md) used 554 usable same-session spoken renditions of 555 silent training clips from 58 people. No audio. The [teacher](../../server/prime/paired_teacher.py) uses the known prefix and retains only next-token distributions whose top choice matches the human label. The spoken teacher retained 4,693 of 6,204 tokens. Clean silent views retained 5,016. Each run used 465 updates. Fixed fifth-pass errors were 444 for continuation, 448 for the spoken teacher and 449 for the silent teacher, with six exact phrases in each. The spoken teacher hurt six clips and improved three relative to continuation. The difference was +0.53 percentage points with a paired 95% interval from −0.13 to +1.32, resampling speakers. No proven benefit. Prime's [paired screen](https://app.primeintellect.ai/dashboard/evaluations/gd24u12egj76unqakfgs716u) is greedy at the selected epoch. The [controlled comparison](../../server/prime/paired_report.py) is a separate fixed fifth-pass test.

The [transfer gate](../../server/prime/transfer_gate.py) selects between training trials only on development. Paired runs additionally have to beat continuation at pass five. Require fewer than 435 errors and at least five phrases exactly right before spending time on further public tests. The 101 TaL and 867 LipType clips have been scored before. They are regression checks.

The last two trials used only TaL training speakers for fitting. Continuing with 3,921 new spoken videos from 56 speakers scored 435 errors and six exact phrases at pass three. The fresh fit from stock with tempo and style augmentation on 5,000 spoken videos plus 555 silent ones won development at pass four. The [Prime evaluation](https://app.primeintellect.ai/dashboard/evaluations/xhg7gd69pr0t5eqsbouw8qhk) shows the initial greedy score of 464. The table uses joint attention and CTC with beam width six, reporting word errors and exact phrases in parentheses.

| Recording set | Words | Previous mixed | New mixed |
| --- | ---: | ---: | ---: |
| TaL development · 97 | 761 | 435 (5) | 429 (5) |
| TaL test · 101 | 812 | 560 (0) | 580 (1) |
| LipType · 867 | 4,877 | 3,390 (109) | 3,370 (109) |
| ↳ Everyday subset · 525 | 2,669 | 2,024 (65) | 2,026 (62) |
| ↳ LRS subset · 342 | 2,208 | 1,366 (44) | 1,344 (47) |

Keep the previous public model for comparisons. The two regression sets together had 3,950 errors under both models. Gains on LipType came solely from its LRS subset. Every trackable phone video matched the previous crops byte for byte, and the same untracked video counted as an empty prediction. Even an ideal selector of the new top three guesses would still make 3,021 errors on LipType. Improving the visual candidates is essential. No model from this round was installed.

## Operational notes

At 22:12 Mountain time, the selected checkpoint `night/varied4.pt` matched the frozen SHA-256 digest in `night/transfer-selection.json`. The collector removed the sandbox, and the team list showed zero sandboxes. Both public cohorts are now on the training dashboard. The signed Mac Release build, the Mac checks and 228 Python tests passed. The two locked-device Swift failures were in vocabulary and on-device storage.

Use the aggregate dashboard and authenticated Prime evaluation links, keeping transcripts and clips private. Public trial scores and provenance live under the ignored `server/data/prime-pilot/` folder, with this round's extra records in `night/`. The original public TaL split is available as `/tmp/ls5k/cloud/study.tar` when present. The paired and LipType public archives use matching SHA-256 sidecars. Reuse them only after verification, for noncommercial research. Read the [public study](public-pool.md) for source terms.

On the Mac, the latest source rechecks changed cleanup output against explicit phrase corrections once. A synthetic regression covers selection changes, stutter removal and preventing chained edits. The signed test build is separate from the installed app. Keep macOS complete file protection enabled. Two protected file-writing tests require an unlocked Mac.

## Priorities for follow-up

1. Keep field messages separate, and distinguish the original frozen Personal projection from the current projection. Evaluate session transfer on genuinely new public recordings before another parameter sweep on these 17 examples.
2. Prioritize better visual candidates over rewriting. Check that a saved name still wins on an independently recorded attempt and measure false replacements on similar negatives. Use chronological evaluation where possible. Never use the same recording to build and score a visual match.
3. Measure time from release to inserted text separately from model replay. Only adopt a second encoder if complete-phrase accuracy justifies its memory and latency. Report both improved and worsened clips.

## 23:00 Mountain · Training the visual front end

Earlier studies cached features from a frozen image network. [This experiment](../../server/prime/frontend_study.py) starts each trial from the previous mixed checkpoint and recomputes the visual features from pixels inside each training step. It freezes all 12 sequence encoder blocks, the text decoder, CTC head and normalization statistics. The projection control learns only the projection from visual features. The other two arms also update the 3D temporal convolution and ResNet, including affine normalization parameters. The camera arm varies zoom, brightness and contrast within training, using one transform for the whole clip. No transforms run during inference.

All arms make 279 AdamW updates at 0.000004 in the same batch order over three passes through the same 555 silent TaL clips. The only data on the worker were public. No additional personal checks were performed. Training starts from identical weights each time. Rebuild the development features after every fit. Select once at pass three by fewest word errors, then most exact phrases, then alphabetical arm ID. Require fewer errors than the prior without losing exact phrases. All four Prime links here use the actual six-beam joint decoder. The 97 clips contain 761 words from 12 people outside training.

| Development trial | Errors | WER | Exact | Exact rate | Best of three errors |
| --- | ---: | ---: | ---: | ---: | ---: |
| [Previous mixed](https://app.primeintellect.ai/dashboard/evaluations/liym9fvwnv80ryz83sgz87iz) | 435 | 57.16% | 5 | 5.15% | 400 |
| [Projection only](https://app.primeintellect.ai/dashboard/evaluations/xkt4w2rn2vlegpybanoueoe3) | 432 | 56.77% | 5 | 5.15% | 398 |
| [Visual front end and projection](https://app.primeintellect.ai/dashboard/evaluations/k2qi5ghvrp0lfp84yz321w39) | 431 | 56.64% | 7 | 7.22% | 389 |
| [Camera augmentation](https://app.primeintellect.ai/dashboard/evaluations/orsh561vhqcnatjlkj7a6bct) | 431 | 56.64% | 7 | 7.22% | 384 |

The alphabetical tie-break chose camera. It improved 16 clips, hurt 15 and tied on 66 relative to the prior. Its WER change was −0.53 percentage points with a paired 95% bootstrap interval of −3.02 to +2.00, resampling people. The visual update beat the projection-only control by just one word. Training the visual front end without extra camera transforms reduced training loss the most (0.910 to 0.868). Neither visual variant established a reliable first-choice gain.

On the separate TaL regression check the previous mixed model made 560 errors on 812 words (68.97%), compared with 562 (69.21%) for camera. Both got 0 of 101 phrases exactly right. Best-of-three errors fell from 536 to 514, an oracle result that would require a perfect selector.

On all 867 public LipType phone recordings (4,877 words), errors fell from 3,390 to 3,375 (69.51% to 69.20%) but exact phrases fell from 109 to 103 (12.57% to 11.88%). Both models scored 2,024 word errors on 2,669 everyday words. Exact everyday phrases fell from 65 to 58 out of 525. All 15 fewer errors came from the LRS subset. Best-of-three phone errors fell from 3,029 to 2,991. The 866 tracked clips and one empty result are included as before. **Reject this update for use in the app.** The prior remains the public reference and Quick remains installed. No personal recordings participated in the run.

### What to try next

The [word analysis](../../server/prime/frontend_diagnostics.py) aligns substitutions and deletions to reference words, and counts insertions separately. All four models missed 121 of the 168 word occurrences absent from the 555 silent training transcripts. The camera model missed 132 of 238 occurrences seen one to four times and 127 of 355 seen at least five times. This measures coverage in the silent fine-tune only. The base and spoken-video models may have seen those words. Frequency, word length and predictability are confounded. Include rare words in the next data experiment without mining evaluation prompts.

There is also a large timing difference. One development speaker accounted for 73 of 435 prior errors on just seven clips. Those clips had 2,049 frames for 53 words, about 39 frames per word. The prior predicted 77 words. Every clip in this group was 236–372 frames long. Keep these recordings in the denominator. Test a bounded time-normalization strategy driven by observable mouth motion on long clips, with a no-change control on typical clips. Reference lengths must stay out of inference. Prefer an independent check with different people before drawing conclusions. Earlier global random tempo augmentation did poorly.

The 23:00 run used one 24-minute-limited Magical-Test H100, deleted at 23:06 Mountain. The team sandbox count was verified at zero. All three small replacement packets, verified checksums, public score summaries and evaluation links are under `server/data/prime-pilot/frontend/`. Packets require the prior `pooled/voiced4.pt` and the original base. The study's separate loader keeps the existing exporter's restrictions intact. Run `python prime/frontend_study.py --public-data-only` in the isolated GPU workspace, followed by `python prime/frontend_diagnostics.py --public-data-only` and, only for a selected model, `python prime/liptype_score.py --public-data-only --checkpoint prior.pt --frontend-decision decision.json`. The Mac training dashboard includes the fixed-step trials and regression checks. All 234 server tests passed.

## 00:30 Mountain · Few examples and matched crops

**Result.** Keep the previous mixed checkpoint as the public reference. Four-example adaptation improved stock but did not reliably improve either tuned model. Stabilizing crops in both enrollment and inference made a larger difference on one public speaker. No change to Quick, the installed app or the saved recordings.

The [public packer](../../server/prime/fewshot_pack.py) and [study](../../server/prime/fewshot_study.py) use the mixed checkpoint from the public study, the camera variant from 23:00 and stock Auto-AVSR. These three jobs ran in parallel on one Magical-Test H100 with a 20-minute limit. The collector verified all six reports, deleted the worker at 00:38 and confirmed zero team sandboxes. The GPU received public samples only. All 78 rank-16 projection adapters (four passes at 0.00125) were temporary. The aggregate dashboard reads the local reports in `server/data/prime-pilot/fewshot/`. No prompting, vocabulary hints, phrase memory or cleanup contributed to public scores.

### Four examples each from 24 people

Every person mouthed the same four short TaL shared prompts, excluded from the earlier public training split. A control rotated the resulting projections to a different person within the same cohort. Evaluation uses the original 97 development and 101 test videos plus 90 reserved recordings of four other, longer shared prompts. The reserved recordings exclude the one-per-speaker pilot. They were outside the mixed training and selection split, but previous broad benchmarks used this corpus. They are not a fresh sample of 90 distinct messages.

Each cell gives word errors and exact phrases in parentheses. Six-path search throughout, except the last column. Each person's adapter learns only from their four designated recordings, never from a scored recording.

| Cohort · clips / words | Reader | Before | Other person | Same person | Same, width 3 |
| --- | --- | ---: | ---: | ---: | ---: |
| Dev · 97 / 761 | Stock | 681 (2) | 694 (2) | 622 (3) | 660 (3) |
| | Mixed | 435 (5) | 457 (4) | 433 (6) | 464 (5) |
| | Camera | 431 (7) | 457 (5) | 434 (6) | 446 (5) |
| Test · 101 / 812 | Stock | 765 (0) | 759 (0) | 714 (0) | 721 (0) |
| | Mixed | 560 (0) | 579 (0) | 569 (0) | 570 (0) |
| | Camera | 562 (0) | 576 (0) | 566 (0) | 572 (0) |
| Shared · 90 / 1,694 | Stock | 1,239 (0) | 1,200 (0) | 1,148 (0) | 1,165 (0) |
| | Mixed | 951 (0) | 939 (0) | 939 (0) | 953 (0) |
| | Camera | 915 (0) | 927 (0) | 923 (0) | 925 (0) |

Test WER fell from 94.21% to 87.93% for stock, with 9 of 12 speakers improving. Mixed went from 68.97% to 70.07% and camera went from 69.21% to 69.70%. Both beat the other-person control but neither beat its own unadapted baseline. The paired 95% intervals for the two tuned models' test changes include zero. The camera development result also lost one whole phrase. Keep the original projection available for rollback. Do not promote a small refit on training loss alone.

### Matched SoniSpeech training and inference

Use the first 12 paired silent examples in session 2 of the [crop replication](crop-replication.md) for enrollment. Only the 100 examples in sessions 3, 4, 7, 9 and 10 enter scoring. These 1,475 words are distinct from enrollment at the utterance level. The same public speaker appears in all sessions. Both crop variants use matching frame counts. Every adapter was fitted and evaluated with its own crop. This extends an existing stock replay and does not establish a population effect.

| Reader | Native before | Native adapted | Stabilized before | Stabilized adapted | Stabilized width 3 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Stock | 1,108 (1) | 911 (2) | 1,046 (1) | 902 (2) | 929 (2) |
| Mixed | 1,173 (0) | 913 (2) | 1,097 (2) | 829 (1) | 863 (1) |
| Camera | 1,142 (1) | 877 (1) | 1,110 (2) | 827 (1) | 857 (1) |

After adaptation, stabilization improved mixed in all five sessions, from 61.90% to 56.20% WER. It helped 43 clips and hurt 23. The change was −5.69 points, paired 95% interval −8.51 to −2.67 resampling sessions. Camera improved in four sessions from 59.46% to 56.07%, with 36 clips better and 22 worse (−3.39 points, interval −5.82 to −1.17). Even the lowest-error system got just one whole phrase right. No change to the default crop. Favor matched training and inference crops in future work. Never silently switch an existing native adapter to stabilized inputs.

### Mac latency and alternatives

The signed Release study build has an [early exit for joint search](../../LipSyncApp/Decoding/CTCSearch.swift). Keep all six paths. Stop only after three distinct formatted completions outrank every possible live continuation, allowing for outstanding vocabulary credit. CTC prefix probability and unboosted attention probability cannot increase on extension. Positive token rewards, unsupported weights and attention-only decoding keep the existing loop. [Regression tests](../../Tests/DecodingTests/CTCSearchTests.swift) cover duplicate spellings and a late-finishing name that can still win. The installed app was not restarted or replaced.

[Quick timing](../../server/prime/quick_latency.py) uses an isolated copy of the quantized Mac reader with 17 previously used local recordings. The app receives numbered frames and a dummy reference. Each comparison runs A–B–B–A, averages the two times per clip for each policy and omits the first clip of every pass for timing only. These timings include file loading and decoding, not capture, hotkey handling or insertion. They do not estimate end-to-end dictation latency.

- Width three versus six saved a median paired 7 ms through cleanup but worsened errors from 38 to 42 on 119 words and lost an exact phrase (7 to 6). Reject narrower search. It also worsened every public four-example test comparison.
- Early exit without hints preserved every raw and cleaned suggestion on the 17 clips. Median replay through cleanup fell from 179 to 134 ms (paired median saving 41 ms).
- With two synthetic phrase hints, every ordered raw hypothesis was identical across four passes, with 38 errors and 7 exact phrases. Median decoder time fell from 175 to 138 ms, faster for all 16 timed clips. Median replay through cleanup fell from 189 to 151 ms, faster for 15 of 16. **The first cleaned output varied even on repeated baseline runs.** A preliminary warm-up did not eliminate it. In the final repeat the first baseline pass had 38 errors and 7 exact phrases after cleanup. The second baseline and both optimized passes had 37 errors and 8 exact. The benchmark now checks raw output equality separately and reports cleanup variation. Investigate the first-use cleanup deadline and readiness before claiming repeatable insertion accuracy.

Run `cd server && .venv/bin/python prime/quick_latency.py --synthetic-hints` on the Mac with the signed study build. Omit the switch for a no-hints comparison. Use `--compare-width` for the width control. Both model copies passed signature verification. All 23 targeted CTC tests and 238 server tests passed.

### Reproduction and handoff

The public data bundle at `/tmp/ls5k/fewshot/few.tar` has an index digest of `fc49a479914b8c27e10aed57f08bd5d595ec786cc0cf97e32246073e26518810`. Recreate it with `prime/fewshot_pack.py` using the original TaL source, selection, paired crop replication and SoniSpeech manifest. Use only the noncommercial research data described in [public-pool.md](public-pool.md) and [crop-replication.md](crop-replication.md). Extract the bundle beside the pinned stock base, previous mixed packet as `prior.pt` and the front-end update as `camera.pt`. Run `python prime/fewshot_study.py --public-data-only MODEL TASK` for each of stock, prior and camera with tasks tal and soni. Keep public and personal replays separate. The next priority is making the first cleanup as reliable as later calls while preserving all alternatives. Do not promote the camera model on one speaker's crop result.

## 01:52 Mountain · How much can four or twelve examples change?

All public runs used one timed Magical-Test H100. All Mac replays used the separate signed Release study executable. No user recordings or weights went to the worker. The installed app stayed open on Quick. No new practice is required.

### Personal replay, kept local

The 17 previously examined recordings contain 119 words. Quick had 38 raw errors (31.9%) and 7 exact matches. The frozen Personal projection, byte-identical to the current Personal projection, had 32 (26.9%) and 9 exact. Widening the Personal search from 6 to 12, 24 and 40 kept the exact same totals, raising observed median replay through cleanup from 134 ms to 190, 322 and 505 ms respectively.

Reducing the CTC contribution from 10% to 2% on Personal reduced errors to **26 (21.8%)**, still only 9/17 exact. All six saved errors were on the five later messages. The other ten practice takes predate Quick fitting but postdate Personal. We excluded Quick from this check because it trained on them. Personal changed from 36 to 37 errors on these 69 words, with one exact each. On Quick's original 17, the same decoder change worsened errors from 38 to 41 and exact from seven to six before cleanup. No default change.

An experimental selector uses the average strongest nonblank token probability weighted by speech probability to choose between two visual encoders, followed by one decoder. Personal plus Quick scored 31 errors, nine exact, median 194 ms versus Personal at 32, nine and 132 ms in this pass. Personal plus Research scored 33 errors, eight exact and 199 ms. No latency justification. Reproduce locally with [field replay](../../server/prime/field_replay.py) using the separate switches `--search`, `--verify-attention` and `--route`. The numbers are exploratory and include examples used to choose which experiments to run.

### Public evaluation across speakers

The [tempo experiment](../../server/prime/accuracy_study.py) derives a speed factor from each speaker's four known enrollment prompts. Only people above 17/0.87 frames per word are sped up, keeping at least 63% of frames. Interpolation runs before the visual network. This affected seven dev, nine test and three shared recordings. The [full refit](../../server/prime/short_fit.py) starts from identical mixed weights for each speaker and updates all 12 encoder blocks, final normalization and projection on four clips in eight steps. The [learned update](../../server/prime/meta_step.py) uses five rounds of 58 episodes on training speakers. In each episode, four silent clips provide the gradient, four different clips score the update. The model learns one multiplier per input and output channel for a single projection update. The constant step control uses the same gradient and initial step size. The queries are never reused as support in the same episode. Development and test speakers remain outside this training.

Word errors with exact phrases in parentheses. Development has 97 clips / 761 words, test 101 / 812 and shared 90 / 1,694. Shared uses four longer prompts repeated by different people. All three sets have been scored before.

| Method | Dev | Test | Shared |
| --- | ---: | ---: | ---: |
| Mixed, width six | 435 (5) | 560 (0) | 951 (0) |
| Speed adjustment | 434 (5) | 568 (0) | 951 (0) |
| Width 24 | 425 (5) | 555 (0) | 941 (0) |
| Speed and width 24 | 419 (5) | 558 (0) | 939 (0) |
| Full refit | 429 (5) | 563 (0) | 918 (1) |
| One fixed update | 445 (7) | 578 (0) | 939 (0) |
| Learned update | 429 (5) | 569 (0) | 939 (0) |

The learned step beat its fixed control but missed the unadapted test baseline by nine errors. The full refit improved 36 shared clips and hurt 17, dropping WER from 56.14% to 54.19% (paired 95% change −3.62 to −0.36 points resampling speakers). Test worsened from 68.97% to 69.33%, with 23 clips better and 24 worse. Do not pick a model on shared results. The two narrower trials with 429 dev errors each got 5/97 exact (5.15%) and 0/101 exact on test.

### Public single-speaker check

Same 100 clips, five sessions, 1,475 words. No normalized prompt overlap with the 1,248 specialist training examples or the 12 enrollment examples. On stabilized crops, mixed with 12-shot projection fitting reproduced 829 errors (one exact). Adding rank-four query and value updates to blocks 0, 1, 4 and 5 gave 827 (one). Expanding search to 24 with this deeper adapter gave **816 (55.32%, two exact)**. Compared with 829 it helped 19, hurt 15, and the session bootstrap interval includes zero (−5.01 to +2.62 points). Full refitting scored 859 (two). Wider projection-only search scored 840 (two).

The previously trained 1,248-clip specialist scored 429 errors (nine exact) on native crops and **418 (28.34%, 11 exact)** on stabilized crops at width six. This is a different model and much larger same-speaker budget. It previously regressed on other speakers. No evidence suggests the gain transfers to a new user. No recommendation for more user practice.

The nine validated public result packets are in the ignored local accuracy02 archive. All 242 server tests passed, the separate Release build passed signature verification, and the offline dashboard was refreshed. Worker deletion verified, zero remaining sandboxes. Prioritize broader independent silent speakers and data quality over further search-width or per-person gradient sweeps. Look for unseen speakers with short conversational prompts and genuinely silent video before committing further compute.

## 02:00 Mountain · Finding a correction on a later day

### Is a better selection rule enough without saved examples?

[Candidate agreement](../../server/prime/consensus_replay.py) replayed cached stock Mac beams from the public 5,000-clip study, with no personal projection. On the fixed 97 TaL development clips the stock Mac reader made 658 errors on 761 words (86.47% WER, 2/97 exact). Choosing the path with the lowest summed word edit distance to the other two also made 658 errors, with only 1/97 exact. A one- or two-word penalty for leaving the default gave 661 and 662 errors, both 2/97 exact. Even picking the best candidate using the reference would have left 608 errors (79.89%) and two exact phrases. This is a different reader from the mixed GPU baseline. No rule earned a test run. Keep the 101 clips reserved for a future candidate-selection experiment.

### Retrieving saved phrases

[Repeat replay](../../server/prime/repeat_replay.py) uses real repeated silent performances from one public TaL1 speaker. The 26 labeled day-one prompts simulate a saved library. Day-six even-numbered prompts and 40 unrelated day-two and day-three holds form development. Odd-numbered day-six prompts plus 40 unrelated day-four and day-five holds were scored separately after freezing the suggestion rule. All are from the archived TaL research set. These are held out for this retrieval study only. The person is shared and the public recordings have previously been decoded. The source is the [TaL corpus](https://ultrasuite.github.io/data/tal_corpus/) by Ribeiro and colleagues, CC BY-NC 4.0.

The study verifies the frozen selection, video and label digests, Mac model and stock projection. It reuses the archived top three. The signed Mac study reader receives the example labels only for the library. It computes signatures in memory, rejects duplicated recordings and never loads a personal dictionary. Both splits had the right nearest example on 13/13 repeat queries, but the old whole-phrase rule accepted only one on development and zero on the held split.

[Editing suggestions](../../LipSyncApp/Decoding/VisualPhraseMatcher.swift) require a duration ratio of at least 0.68, a visual score of at least 0.60 and a lead of 0.11 over conflicting phrases. A path must match the saved phrase or include ordered words from both halves. The rule checks negation and number markers, excludes introductions and abstains on many small changes. The Mac keeps these weaker suggestions outside cleanup and insertion, adding one option to the correction menu only after the final text is chosen. The offline automatic-choice comparison measures what would happen if every offered suggestion replaced the transcript.

| Split | Words | Current WER and exact | Exact available in three, before → after | Best possible errors in three | Automatic-choice trial only |
| --- | ---: | ---: | ---: | ---: | ---: |
| Dev repeats, 13 | 228 | 85 errors · 37.28%, 1/13 | 1 → 6 | 76 → 44 | 51 errors · 22.37%, 6/13 |
| Held repeats, 13 | 196 | 103 errors · 52.55%, 1/13 | 1 → 7 | 92 → 58 | 60 errors · 30.61%, 7/13 |
| Dev unrelated, 40 | 305 | 235 errors · 77.05%, 0/40 | 1 → 1 | 215 → 215 | unchanged |
| Held unrelated, 40 | 314 | 241 errors · 76.75%, 0/40 | 0 → 0 | 226 → 226 | unchanged |

No wrong suggestions on the 11 repeat offers or any of the 80 unrelated holds. Even deliberately adding the nearest saved phrase as a misleading second candidate on unrelated holds produced zero offers. Removing each returned suggestion and trying again produced no replacement. The negatives are mostly different sentences. A user saying almost the same phrase with a new word could still get the wrong suggestion. **No automatic accuracy gain is claimed.** The held improvement is six additional exact phrases available for selection. Automatic insertion remains at 1/13 exact on these repeats. Do not lower automatic thresholds without independent tests of near-identical phrases, quantities, changed intent and names.

### Mac chronology and name conflicts

[ReaderStudy](../../LipSyncMac/ReaderStudy.swift) separately scored the same 16 private corrections in order on Quick, introducing each label and aligned name span only after prediction. No current text dictionary, hints or cleanup. Quick had 35 errors on 88 words and 0/16 exact. The whole-phrase and standalone matcher yielded 32 and 3/16. Including the existing introduction resolver gave 28 errors (31.82%) and 6/16 exact. These are selected failures and repeats, not everyday accuracy. No standalone full-name example followed a corresponding introduction, so transfer to a standalone name is still unverified.

A negative control substituted three artificial introductions sharing a conflicting surname while preserving each of four real visual support sets. The previous visual introduction resolver chose a stored name on all four. The [surname check](../../LipSyncApp/Decoding/PersonalNames.swift) requires a family name supported by a complete candidate introduction before a multiword visual name substitution. Conflicting same-length names cause abstention. The first version treated a given name and a full name as rivals and lost three genuine recoveries. Grouping conflicts by name length preserved 28 errors, 6/16 exact and 18 best-of-three errors, with 0/4 conflicting-surname overrides. Whole-phrase memory also checks conflicting introductions. Explicit text corrections retain priority. No trigger on 12 separate unrelated personal holds. The conflict test is synthetic and covers the visual name resolver alone. It cannot establish safety for real alternate names, especially people with the same surname.

Reproduce from server with `.venv/bin/python prime/consensus_replay.py /tmp/ls5k/tal`, `.venv/bin/python prime/repeat_replay.py /tmp/ls5k/tal dev`, the same command with `test`, and `.venv/bin/python prime/field_replay.py --recall`. The local-only public replay reused archived predictions and the native Mac signature implementation. No cloud worker, uploads, new schedules or changes to the running app. The separate Release build passed signature verification. All 245 Python tests, the native visual-memory check and 39 focused Swift tests passed. A separate protected-storage Swift test, `savedPhrasesStayLocalAndOverrideCleanup`, hit Cocoa error 513 writing its temporary protected file on the locked Mac. Leave file protection enabled and recheck when unlocked.

## 03:30 Mountain · Learning when to pause

**Decision. Keep the mixed public reference.** The pause-trained checkpoint won on development and lost ground on both separate evaluations. The Mac app stayed open on Quick. All model work ran on one time-limited Magical-Test H100 using public clips only. No personal recordings, corrections or models were sent or used. No live reader changes.

### Training and selection

The [motion study](../../server/prime/motion_study.py) updates only the visual projection and temporal convolution modules of the 12 Conformer blocks. It adds no inference layers or second pass. All four fits start from the same mixed weights, cache the same two views of 555 TaL clips, use the same sample order and horizontal flip choices, and take 279 AdamW steps over three passes at 0.000006. Batch size is six except for the final group, with no dropout or batch normalization updates.

The pause intervention extends low-motion feature positions without deleting any frames. In three passes it changed 277, 281 and 256 clips. The count intervention penalizes the squared difference between the expected number of CTC labels and the number of training tokens, normalized by target length with weight 0.15. Consecutive repeated labels contribute one emission unless a blank intervenes. Loss values across these objectives are not directly comparable. No timing information from test speakers entered training.

The gate required fewer than 435 errors and at least five exact phrases on the fixed 97 public development recordings (761 words, 12 people). Select once by error count, then higher exact count, then arm name. All results below use the same six-beam GPU decoder. Prime links show public development predictions and scores.

| Trial | Word errors | WER | Exact / 97 | Best of three errors |
| --- | ---: | ---: | ---: | ---: |
| [Mixed baseline](https://app.primeintellect.ai/dashboard/evaluations/di138xx4sz6b1u7jvh5jkel2) | 435 | 57.16% | 5 | 400 |
| [Refit only](https://app.primeintellect.ai/dashboard/evaluations/az9ry4l3aaag3m9j80cdm6af) | 443 | 58.21% | 5 | 392 |
| [Longer pauses](https://app.primeintellect.ai/dashboard/evaluations/mzxss6ji51f9a983sa3tvntu) | 426 | 55.98% | 5 | 382 |
| [Token count](https://app.primeintellect.ai/dashboard/evaluations/ot626qs9o0sy8doxg37sjzxp) | 439 | 57.69% | 5 | 390 |
| [Both](https://app.primeintellect.ai/dashboard/evaluations/uvrgkmrgjdxoyvdjl913jsmx) | 428 | 56.24% | 6 | 385 |

The selected model made 17 fewer errors than the matched refit, nine fewer than the mixed baseline. Seven of the nine came from one slow speaker (73 → 66). It improved 17 recordings and hurt 13 versus baseline. The paired 95% bootstrap interval for WER change was −3.85 to +1.02 percentage points, resampling whole speakers. Both models got 5.15% of complete phrases right.

### Regressions and latency

| Public regression | Mixed WER | Pauses WER | Exact before → after |
| --- | ---: | ---: | ---: |
| TaL · 101 clips, 812 words | 560 / 812 · 68.97% | 572 / 812 · 70.44% | 0 → 0 |
| LipType · 867 clips, 4,877 words | 3,390 / 4,877 · 69.51% | 3,441 / 4,877 · 70.56% | 109 → 96 |
| ↳ Everyday · 525 clips, 2,669 words | 2,024 / 2,669 · 75.83% | 2,065 / 2,669 · 77.37% | 65 → 56 |
| ↳ LRS · 342 clips, 2,208 words | 1,366 / 2,208 · 61.87% | 1,376 / 2,208 · 62.32% | 44 → 40 |

On TaL, 14 clips improved, 21 worsened and 66 tied. Eight speakers worsened and two improved. The paired error change was +1.48 points (95% interval −0.39 to +3.23). The phone comparison uses the archived mixed run on identical public crops and nominal prompts, including one tracking failure as an empty result. Exact phone recognition fell from 12.57% to 11.07%. Even reference-assisted best-of-three selection worsened from 3,029 to 3,070 word errors. These regression sets have been measured before.

H100 batch-one timing used 24 length-stratified development clips, one warmup, alternating A–B–B–A and B–A–A–B, with synchronization around each run. Per-clip medians include visual feature extraction and full search from resident normalized frames, excluding loading, cleanup and insertion. The median went from 217.5 to 219.6 ms (paired median +7.6 ms, only 9/24 faster). No claim about Mac or iPhone latency.

### Compression control

[Frame selection](../../server/prime/dwell_check.py) used the median adjacent-frame cosine distance of training features. On clips of at least 200 frames, remove at most a third of positions, protecting endpoints, adjacent samples and higher-motion regions. Compare even spacing at exactly the same retained length. Only the seven clips from the slow development speaker changed, from 2,049 to 1,533 frames total. Word errors went from 435 to 426 versus 427 with uniform spacing. All retained five exact phrases. On test only two frames were removed across two clips. Both methods worsened errors from 560 to 562 with zero exact phrases.

After observing that result, [a separate check](../../server/prime/dwell_transfer.py) skipped reductions below 10%. It changed 61/90 longer TaL recordings from 20 speakers. Errors increased from 951 to 1,011 on 1,694 words (56.14% → 59.68%, 0/90 exact each, paired change +3.54 points, interval +1.79 to +5.44). Uniform spacing made 1,018 errors. The rule never fired on the 100 stabilized SoniSpeech clips, leaving 829/1,475 errors and one exact. On the seven long dev clips, medians were 313.6 and 274.8 ms but the median paired saving was just 4.7 ms. Reject automatic compression. For future trials prioritize new silent speakers and conversational word coverage. Long duration alone is a poor indicator of redundant motion.

Reproduce in the isolated public workspace from the earlier frontend study. Run `python -Bu prime/motion_study.py --public-data-only JOB` with jobs `a` and `b` in parallel, then `verify` alone. Run `prime/liptype_score.py --public-data-only --checkpoint prior.pt --motion-decision decision.json` on the pinned phone set. The two compression scripts take `--public-data-only` in sequence with the earlier few-shot bundle present. The private local archive at `server/data/prime-pilot/motion/` contains the selected pause packet, its digest, scores, timings and evaluation receipts. The nonselected joint packet transfer was stopped after stalling. Use the selected packet only with its pinned mixed parent. All 250 Python tests passed. Dashboard refreshed. Worker deletion verified with zero remaining sandboxes.

## 05:00 · Signed one-session Mac preview

**Decision.** Package the bounded search, guarded name matching and correction suggestions as an opt-in build. Keep Quick installed and selected. Try Personal first in the preview. The last public pause model regressed on both external checks and is excluded. No new model training, uploads or rented workers in this round.

### Native replay

The unmodified signed Release executable ran headlessly through [ReaderStudy](../../LipSyncMac/ReaderStudy.swift). The new explicit study selector verifies Quick's digest or requires the local Personal projection to load. It never saves a reader choice. The same 17 previously studied clips comprise 6 calibration, 6 practice and 5 later messages. The scoring process withheld labels from the reader, verified recording and phrase separation from the 42 fit examples, and checked every ordered beam for equality. These are reused comparisons with selected message failures, not an independent estimate of future performance.

| Reader | Raw errors / 119 words | Whole phrases | Calibration, practice, later errors | Median decode | Median through cleanup |
| --- | ---: | ---: | ---: | ---: | ---: |
| Quick | 38 · 31.9% | 7/17 | 4, 11, 23 | 182.6 → 139.1 ms | 194.5 → 148.9 ms |
| Personal | 32 · 26.9% | 9/17 | 3, 14, 15 | 164.6 → 132.8 ms | 176.3 → 136.0 ms |

Two unrelated synthetic vocabulary entries exercised hint scoring. Each run used exhaustive, bounded, bounded, exhaustive search at width six. Each timing is the median across the last 16 clips after averaging each clip's two observations per method. Includes loading numbered crops, excludes startup, capture, insertion and training. Through cleanup improved on 16/16 for Quick and 15/16 for Personal. The ordered raw candidates never changed. Cleaned output agreed between paired methods, but one Quick phrase varied between repetitions (38 versus 37 errors, 7 versus 8 exact). Personal stayed at 32 and 9. No consistent cleanup gain. Personal regressed on the practice subset while improving on later messages.

A second run reversed the reader order and removed both hints. Through cleanup, Personal went from 167.3 to 129.2 ms and Quick from 186.7 to 134.6 ms. The Python tests overlapped the tail of the last Quick control, so rely on the isolated first timings. Both readers retained their raw scores, with no cleaned text changes across the four passes. These are Mac replay measurements only.

### Correction safety and deployment

* Quick chronology, each correction admitted only after scoring it. On 16 previously corrected messages (88 words), raw 35 errors and 0 exact, visual replay 32 and 3, guarded introductions 28 and 6. No false matches, suggestions or name changes on 12 unrelated holds. Contradictory synthetic surnames triggered 4/4 without the guard and 0/4 with it. No standalone-name repeats were available.
* Separately, public TaL1 on the pinned stock projection, 26 enrollments and 53 queries. Across 13 repeats the exact answer appeared in the top three 1 → 7 times. First choice stayed at 103 errors on 196 words and 1/13 exact. Zero offers on 40 unrelated queries. This tests one speaker and archived visual beams. Suggestions require an explicit choice.
* Both live drafts and final predictions passed on a public sample switching Personal, Research, Quick and back. All 252 Python tests passed, as did the Mac probes including preview preference isolation. Swift passed 66/68. The two existing tests for protected phrase and vocabulary writes returned Cocoa 513 with the Mac locked. Kept complete file protection. No camera, event tap, real clipboard insertion, GUI launch or permission reset was used to test the preview.
* Verified pinned signing certificate, matching designated requirements, entitlements, camera usage text, executable training helper, package integrity after extraction and rejection of a corrupted archive. macOS may still prompt at launch. Before publishing the dashboard, compared the 24 installed bundle files and 280 local support files before and after replay. All matched, using content hashes except for locked phrases.json, checked by inode, length and modification time. The running PID, launch time and Quick setting also matched. The offline dashboard now shows Mac timing and separate public retrieval results. No private scores, paths or transcript text in the new panel.
* [Packager](../../scripts/try-mac.sh) produced the private folder `~/Applications/LipSync Preview.lz78TKfd`. Quit the installed app voluntarily, double-click `Try LipSync.command`, and keep the window open. The launcher refuses concurrent use. **Model → Personal** only lasts for this session. Corrections, training and other preferences are shared. Quit the preview and reopen the installed app to return. The archive contains the signed app only, with no user recordings.

Reproduce with a prebuilt signed Release. From server, run `.venv/bin/python prime/quick_latency.py --signed-reader Quick --synthetic-hints`, then Personal. Repeat without the hint flag. Run `.venv/bin/python prime/field_replay.py --recall` and `.venv/bin/python prime/repeat_replay.py /tmp/ls5k/tal test`. Run the signed executable with `--check-readers`. From the repo root, `./scripts/try-mac.sh --package` verifies and packages without installing. The next high-value check is novel conversational messages, especially the five later cases where Personal still missed 15 of 40 words. Keep them separate from future validation.

## 06:30 Mountain · Closeout

**Quick is still live.** No restart, installation or reader switch. Personal is the first model to try on this Mac, with 9/17 exact phrases and 32/119 raw word errors versus Quick at 7/17 and 38/119. These are the same exploratory clips as before. Personal improved the saved messages but still missed 15/40 words there and did worse on practice. None of the public updates earned deployment. There was no new accuracy or latency benchmark in this step.

* A read-only Magical-Test API check at about 06:33 returned **zero active team sandboxes**. All 11 LipSync sandboxes in history had TERMINATED status and a termination time. All nine distinct local sandbox IDs matched terminated entries. No workers were created, no top-ups were made, and there is no remaining worker to close. This is a resource check, not a billing reconciliation.
* [Local verification](../../server/prime/verify_overnight.py) checked the base, selected SoniSpeech, multi-speaker, pooled, varied, visual-front-end and pause packets, their recorded fingerprints, the parent links for the visual and pause updates, and the paired and phone archives. The verifier reconstructed Quick's MLX export digest from the original visual encoder and the saved projection. It rebuilt Personal in a temporary folder from the base and local adapter and verified byte identity with the active projection file and the original evaluation snapshot. It checked the 28-example Quick and pooled training identities and the 42-example field training identity. Run from server with `.venv/bin/python prime/verify_overnight.py`. New corrections or training can invalidate this comparison. Re-evaluate if that happens, never restore old data to make the check pass.
* The previous automatic matcher accepted all eight synthetic conflicts with a perfect motion score and the saved phrase in second place. The suggestion path accepted two of them. The [guard](../../LipSyncApp/Decoding/VisualPhraseMatcher.swift) now compares common English negations and number markers before reusing a visual phrase, including the repeated-name fallback. All eight conflicts were rejected and a same-intent control still matched. This is a limited English heuristic. It cannot detect every change of intent or guarantee correct amounts. Explicit text corrections are separate.
* Replayed Quick on all 16 chronological corrections. Guarded recovery stayed at 28/88 errors and 6/16 exact. No false triggers on the 12 unrelated checks. Both public TaL1 repeat reports matched the previous results including 7/13 correct in three options, 1/13 automatic, and zero offers on the 40 unrelated held queries. No training clips or prompts were uploaded.
* Updated only the signed preview archive at the same launcher path. Reverified its signature and matching identity after extraction. Draft and final switching passed on all three readers in both directions. The installed app, running process, Quick choice and local support-file snapshot matched before and after. As before, protected phrases.json was checked by file metadata. The Mac probes and all 254 Python tests passed. Swift passed 94/96 across four test groups. The same two protected write tests returned Cocoa 513 while locked. No protection or permission changes. No live camera, insertion or unlocked-permission testing.

## December 30 · Snapshot of the subsequent work

The [status summary](../STATUS.md) separates the installed Quick reader, the saved Personal projection, the earlier preview and the later source. The [model guide](../MODELS.md) maps the release to the signed app's weights. The original verifier reproduced Quick and the active Personal projection. The earlier bundled projection remains recoverable too.

The [later Mac checks](reader-progress.md) covered correction retrieval, empty holds and cleanup. A [changed-name check](contrast-pairs.md#mac-result-on-the-selected-pairs) moved two wrong automatic matches to review. [Hidden-unit scaling](visual-style.md#hidden-unit-screening-result) tied the existing fit. The [incremental training results](stream-adaptation.md#recovered-results-through-192-distinct-examples) support using more distinct verified examples for one public speaker, with limited whole-sentence accuracy. These are archived experiment results. No new model was deployed during backup.
