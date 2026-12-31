# Independent review: what to do next

25 December 2026 · Opus 5.6 · Review of the Mac reader, Prime studies and public literature

## Decision

**Collect matched silent holds first. Do not build a teacher now, and stop tuning cleanup.** The reader is about twice as wrong on silent mouthing as on audible speech from the same person, camera and sentences. The missing ingredient is silent articulation from the target camera.

**The one challenger:** TaL epoch 3 plus a rank 16 projection adapter, refit on about 160 new silent sentences. Compare it with frozen Personal, frozen TaL epoch 3 and stock on a separate locked session.

**Before recording, save a wider mouth crop.** The archive keeps only the final 88 × 88 pixels, so existing clips cannot be re-cropped or properly shift-augmented.

## New diagnostic: silence is the main gap

I ran the installed Mac reader with the stock projection on public SoniSpeech evaluation video. Each of 77 sentences appears once aloud and once silently, from the same speaker and laptop camera. Input was video only. No private clip was read.

| Crop | Aloud, errors / 1,175 words | Silent, errors / 1,175 words |
| --- | ---: | ---: |
| Current native crop | 387 (32.9%) | 825 (70.2%) |
| Smoothed crop, closer to Auto-AVSR | 388 (33.0%) | 760 (64.7%) |

- **Silent penalty:** 37.3 points with the native crop, 95% paired interval 30.2 to 44.0. Silent was worse on 60 of 77 sentences and better on 9.
- **Crop effect on silent video:** 5.5 points better, interval 1.1 to 9.7. There was no measurable effect aloud (interval −2.8 to +2.9). Almost all of the silent gain came from one of the two sessions, so this needs replication.
- **Error type:** 670 of the 825 silent errors were substitutions. The reader sees speech and chooses the wrong words.
- **Motion:** average pixel change around the mouth was about 30% lower when silent, at nearly equal clip length. This fits smaller articulation but does not prove the cause.
- **Limits:** one non-native but fluent speaker, two sessions, clip-level bootstrap. Fifty prompts came from session 1 and 27 from session 6. Session 6 is partial because the crop job was interrupted.

This agrees in direction with [SoniSpeech Table 3](https://arxiv.org/pdf/2608.00803), where voiced-only training scored 78.4% on silent input, silent-only 33.7% and both together 26.3%. Those numbers use ultrasound, so they are not a visual target.

It may also explain TaL epoch 3 beating Personal 9/40 to 15/40 on the later holds. TaL is genuinely silent. With five self-selected clips, that is a lead and not a result.

## Why the other options come second

**Teacher: no, for now.** Prompted holds already have exact labels, which beat pseudo-labels. Public readers are trained mainly on audible speech, so they probably share the silent gap. Their out-of-domain lead is also small:

| Reader | WildVSR word error |
| --- | ---: |
| Current stock Mac reader, local 2,830 clips | 36.6% |
| Auto-AVSR, [published](https://arxiv.org/pdf/2311.14063) | 38.6% |
| DLLM-VSR with USR 2.0 Huge, [LRS3-trained decoder](https://huggingface.co/jh-y/dllm-vsr) | 39.9% |
| FLARE Large, [lips only](https://arxiv.org/pdf/2610.19559) | 36.9% |
| FLARE-LLM Large, lips only | 34.3% |

The local score uses its own tokenizer and clip filter, so compare it loosely. It does suggest the MLX port and search are not badly broken. Admit a teacher only if it beats the challenger by at least 5 points on the locked silent session.

The earlier local FLARE test was not a full test of that model. It zeroed the face stream. In the paper's 433-hour ablation, removing the face at test time moved error from 25.4% to 32.9%. If the wider crop can be a full face, FLARE Large with both streams is the first teacher worth screening. [USR 2.0 Huge](https://github.com/ahaliassos/usr2#pretrained-models) is second, at 17.6% on LRS3.

**Cleanup: freeze it.** Two passes save 30 of 75,114 words. Perfect three-way selection saves about 3,004, or 4.0 points, from a 51.4% error rate. On the later holds the rank 32 oracle only moves 15 to 14.

One gap is cheap to test later. `Session.finalize` always passes `context: ""` on the Mac, although the cleaner accepts preceding text. [Read My Lips](https://arxiv.org/pdf/2611.33117) shows that surrounding words help a language model edit a 10-best list, using audible context from the same clip. That is a different setting. Try it only once raw silent error is below roughly 30%, and never let it change names, numbers or negations.

**Sequence-aware recognition: already present.** The reader uses a Conformer, an attention decoder and CTC. A stronger sequence model cannot reliably restore articulation the encoder misread. Sequence-aware training on real silent holds is the useful version of this idea.

**More adapter recipes: stop.** Rank 32 won 23/116 as the best of ten recipes on the same 18 prompts, then lost 4/38 to 3/38 on the Mac and tied 15/40. That is what selection noise on 32 clips looks like. Rank 16 scored 24/116 with more exact sentences, so use it as the fixed choice.

## Next step, in order

1. **Fix what gets saved.** Store a crop of at least 128 × 128, with landmarks and timestamps, beside the current 88 × 88 frames. Label each hold silent, whispered or aloud.
2. **Settle the crop on public data.** Repeat the paired test on at least six more SoniSpeech sessions. Adopt the smoothed crop only if silent error improves in most sessions and aloud error does not rise. Retrain any adapter after changing it.
3. **Record about 240 new sentences, silently.** Use four sessions on different days with normal lighting and posture. Use new message-like prompts, including names, numbers and negations. This is about 30 minutes of effort if each takes 8 seconds.
4. **Lock whole sessions.** Train on two sessions (160 sentences). Lock the other two (80 sentences, roughly 700 words). Save every attempt, including failures, and never pre-fill a guess. Keep locked prompts out of vocabulary, visual memory and training.
5. **Add 20 of the training prompts aloud, video only.** This measures Parker's own silent gap directly.
6. **Fit the challenger once.** TaL epoch 3, rank 16, the existing 0.00125 rate and four passes. Choose any stopping point inside the training sessions. Score once on the installed Mac reader with cleanup, hints and replay off.

**Promote** if the challenger beats the better frozen reader by at least 5 points and the paired interval excludes zero. My 77-sentence test had an interval of about ±4 points, so 80 sentences can detect a large gain but not a 1 to 2 point one.

**If it fails,** the next experiment is a pooled silent base. Train jointly on TaL and SoniSpeech with equal weight per corpus, then repeat step 6. Joint training matters because the sequential SoniSpeech-to-TaL trial was worse (485 against 473 development errors).

**If the base passes but error stays above 30%,** collect more before changing models. On SoniSpeech, 48 clips (roughly 4 minutes) with a projection adapter reached 54.8%, and 1,248 clips (roughly 110 minutes) with full encoder training reached 35.1%. The decoders and trainable layers differ, so this only shows the scale of data that mattered.

Published personalization gains are smaller. [Yeo et al.](https://arxiv.org/pdf/2409.00986) went from 47.3% to 42.5% with 15 minutes. A [Korean study](https://arxiv.org/pdf/2609.28988) got more than half of its 29-minute gain within 7 minutes, almost entirely from adapting the visual encoder. Both used audible speech.

## Problems with the current evidence

- **Calibration may not be silent.** Stock scores 42/116 on Parker's prompts, close to my aloud result and far from the silent one. The archive has no reliable mode label. Short, easy prompts are another explanation. Ask Parker how those clips were recorded.
- **The six-prompt gate is worn out.** One word is 2.6 points, and it has judged many candidates. It also favors the reader trained beside it. Use it as a smoke test only.
- **Saved holds are biased.** Confirmations favor the active reader and corrections favor failures. Neither estimates everyday accuracy.
- **The TaL result mixes several changes.** Those clips are uncentered lip-camera frames with stretched top and bottom edges. "New speakers" is not the only difference from SoniSpeech. Trimming idle ends did not help (923 to 919 errors on 1,109 words), so silence padding is not the explanation.
- **The oracle covers a narrow search.** The 70.8% figure is the best of three from a beam of six. Upstream uses 40. It rules out reranking this list, not every decoder.

## Code findings

| Finding | Action |
| --- | --- |
| [MouthCropper](../../LipSyncApp/Capture/MouthCropper.swift) scales by eye distance, averages two frames and re-centers on the lips every frame. Upstream aligns eyes, nose and mouth corners over up to 13 frames. | Test the smoothed crop at release. Live drafts can keep the current one. |
| [finetune.py](../../server/prime/finetune.py) keeps dropout off, freezes the visual frontend and caches its features. Augmentation is limited to a mirror and one mask of up to 4 frames. | Add ±4 pixel shifts and longer masks for the pooled base. Test the frontend unfrozen only there. |
| Release ends capture immediately in [MacCamera](../../LipSyncMac/MacCamera.swift). Capture starts only after a 95 ms delay plus camera startup. | Measure clipped words. Try a 200 ms tail and a clearer ready cue. |
| Tracking loss over about 0.2 seconds rejects the entire hold. | Log how often this happens before changing it. |

I found no scoring bug that would explain the high error rates.

## Product and licensing

- **Set the first target at short messages.** Offer the top three readings and fast correction. Open dictation is not useful at 30% to 40% word error.
- **Saved phrases are a separate feature.** Measure recall and false triggers apart from novel sentences.
- **TaL and SoniSpeech are CC BY-NC 4.0.** The challenger is suitable for personal research, not a commercial release. Auto-AVSR also warns that its [weights may carry separate terms](https://github.com/mpc001/auto_avsr#license). A sellable product needs consented silent recordings and cleared base weights.

## How the diagnostic was run

SoniSpeech evaluation sessions 1 and 6 were fetched from [Cornell](https://doi.org/10.7298/xjjr-9m85) in both modes. The smoothed crop averages landmarks over up to 13 frames, re-centers by whole-face position, and fits eye and mouth corners to the Auto-AVSR mean face. It approximates the upstream crop and omits its nose points and robust fit. The TaL check used every fifteenth clip. Intervals use 5,000 paired bootstrap draws. The scripts were temporary and are not in the repository.
