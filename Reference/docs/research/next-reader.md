# A new training signal and an independent camera check

26 December 2026 · Public English silent speech · Research only

**Try teaching the visual encoder from motion recorded at the same instant as the silent take.** The public SoniSpeech training videos already have a synchronized ultrasonic measurement. The camera can remain the only input at inference. The experiment below tests whether the extra supervision transfers. I found no public pretrained reader demonstrating human-level, open-ended, actually unvoiced English conversation across unseen webcam users.

**The stock reader got zero of 128 silent sentences right on a second public speaker.** The SSR7000 proxy's filename assignments have strong aggregate support, but each transcript remains inferred. This helmet-camera trial shows the limits of open dictation on a different recording setup. Only 23 prompts fall outside both public TaL voiced training pools.

## A teacher with a different measurement

[Ruidong Zhang, Jiacheng Liu, François Guimbretière and Cheng Zhang](https://doi.org/10.7298/xjjr-9m85) recorded a person silently reading English dialogue lines with a laptop camera and ultrasonic eyewear. [Section 3 of the paper](https://arxiv.org/pdf/2608.00803#page=3) specifies no whispering or vocalization. The [previous paired training](silent-transfer-sources.md) needed to bridge two performances of the same prompt. A camera frame and echo profile from a single silent performance have the same timing, including pauses and reduced mouth motion.

There is relevant evidence for the method, with different inputs and outputs.

* [SoniGAN, sections 3.1 and 5](https://arxiv.org/pdf/2610.15671#page=2) uses contrastive learning between echo features and speech units from aligned spoken takes. Removing this loss raised their ultrasonic recognizer's WER from 25.9% to 29.0%. Their inputs at inference were echoes. Transferring in the other direction, into video, remains an experiment.
* [Zheng and colleagues](https://arxiv.org/abs/2305.14933) used ultrasound tongue images in a training-only teacher. Their student still needed audio as well as lip video for speech enhancement. The paper offers precedent for withholding the extra sensor at inference. It gives no estimate of camera-only silent WER.

### What can be staged

The [Cornell README](https://ecommons.cornell.edu/server/api/core/bitstreams/2a42bd4c-dfc8-4326-88a5-a2242052d8b1/content) specifies [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/) for the dataset and processing code. Preserve attribution, license and processing changes. The following are new header checks on the training data only. I fetched no microphone samples or new recordings.

* Reuse [the verified plan](../../server/prime/conversation_pack.py) and **intersect its candidate IDs with the final 300-row manifest**, SHA-256 `147142e9a340aa532507513a87fdb2d47b495548e29670a3dcc8119b3cbb389b`. Its prefix has 303 candidates in 21 sessions. Two failed tracking and one was unused. The 300 selected cues total 1,001.414 seconds by the plan's millisecond times. None are in silent sessions 141–160, where Cornell duplicated a failed channel.
* Use the [pinned archive sizes, tail digests and range checks](../../server/prime/session_reserve.py). Each selected `SoniSpeech_silent_train/session_NNN/audio.wav` is stored uncompressed. I verified the 21 ZIP local headers and 44-byte RIFF headers. They specify two interleaved 16-bit channels at 100 kHz. SHA-256 of the concatenated binary header digests in plan session order is `498641e18f5a817aa945abe77d027ad7a6fe2826872183a09560a8b0034616e1`.
* For a cue from `a` to `b` milliseconds, start at `info.header_offset + 58 + len(info.filename.encode()) + 44 + 400*a` and request `400*(b-a)` bytes. All selected cues cost 400,565,600 bytes before filter guards. A 100 ms guard on either side adds at most 24 MB. Clip to the file, discard guards after filtering, and use only the selected silent training interval. Pin each received range with SHA-256. The ZIP CRC covers a complete file, so cannot validate a partial range. All 21 complete WAVs total 2,589,109,424 bytes.
* Part 01, [bitstream 9b5499c0-a6a3-45a4-b430-336651db7f84](https://ecommons.cornell.edu/server/api/core/bitstreams/9b5499c0-a6a3-45a4-b430-336651db7f84), contains `echo_profiles/`. Request the specific members by range. I checked the source against the ZIP CRC and read it without execution. SHA-256 for `echo_profiles.py` is `2e01f33305961f71fe53715b8d64cc0d94e8e09081fd6f268d45ca1a7f83c675` and for `filters.py` is `5eca92a53e6ab5c234ab3d338f803337912ec91d41169ffc7dd6f1903e6aa901`. The two transmitter references are in `tx_signals/`.
* The supplied algorithm filters 17.5–28.5 and 28.5–39.5 kHz, detects a common phase within a 500-sample period and correlates against the two sweeps. It differences the absolute correlations along time. There are 200 steps/s, each with two transmitters, two receivers and 500 range bins. Carry the detected offset into the timestamps. Pool to the actual camera grid, nominally eight sweeps per 25 Hz frame. Computing the phase per cue differs from Cornell's session-wide algorithm. Check stability on disjoint training intervals from a session and verify alignment against a longer range before scaling.

### Proposed test and decision

1. Keep the same supervised targets, visual initialization, crops, updates and width-six decoder across arms. Add a disposable projection from an intermediate visual layer and a small encoder of the synchronized differential echoes. Compare normalized representations at 12.5 Hz with an auxiliary contrastive loss on valid, unmasked training positions. Exclude near neighbors as negatives and use some within-clip negatives to discourage recognition of recording conditions. No sensor data enter decoding.
2. Include ordinary supervised training and a negative control with shifted echoes from the same clip. Use identical scaling and exclude padded edges in both auxiliary arms. A gain shared by the shifted control is weak evidence for learning articulation. Recheck 24-shot adaptation separately. Scoring a reused SoniSpeech set remains a same-speaker comparison.
3. Require lower WER and no drop in exact messages against both controls on short clips. Show each session separately. Check TaL and the phone data for regression and seek confirmation on an independent person before adoption. The central risk is that the sensor distinguishes movements invisible to the camera or captures timing cues that only this one reader produces.

## SSR7000 provisional proxy

**The direct numbering rule has strong support across the sample.** The stock reader made 1,221 word edits on 1,080 words (113.1% WER) and got zero complete sentences right. This is a useful example of how a reader can distinguish utterances yet fail at open dictation.

[Kimura and colleagues](https://aclanthology.org/2022.lrec-1.741.pdf#page=3) describe one native English speaker silently reading prompts with a mounted lip camera, including 2,342 TIMIT sentences. The [authors' repository](https://github.com/supernaiter/ssr7000/blob/e01f395ee81ad01bf3df9766f9b7d7fde25f1af3/README.md) links to the [Zenodo proxy release](https://doi.org/10.5281/zenodo.16934924). The proxy's split indexes give a single underscore as the text for each of 2,292 TIMIT training and 50 TIMIT validation entries. The [authors' recipe](https://github.com/supernaiter/ssr7000/blob/e01f395ee81ad01bf3df9766f9b7d7fde25f1af3/recipe/local/featprepare.py#L7-L15) expects a separate `transcript.txt`, absent from the [published tree](https://api.github.com/repos/supernaiter/ssr7000/git/trees/e01f395ee81ad01bf3df9766f9b7d7fde25f1af3?recursive=1). An [independent audit](https://github.com/manaskottakota/lipread/blob/3881225848a989a11d7cb3cdeefe3524a233723a/experiments/SSR_CORE.md#L49-L77) also found placeholders. We have **no author-verified clip transcripts**. This proxy does not reproduce the official test protocol.

### Correction to the first acquisition

I misread [Hush's ordering probe](https://github.com/sam-siavoshian/hush/blob/0b6487db3a4559404b1e36639d6e3e2e7c5af7cf/eval/r6_silent_order.py#L8-L41). Its `N+2` was a starting position for trials at eight offsets from −3 through +4. [Their actual evaluation](https://github.com/sam-siavoshian/hush/blob/0b6487db3a4559404b1e36639d6e3e2e7c5af7cf/eval/r6_silent_eval.py#L10-L16) joins `sxN` or `siN` directly to `timit-N.mp4`, excluding both conflicting SA entries. The [reported check](https://github.com/sam-siavoshian/hush/blob/0b6487db3a4559404b1e36639d6e3e2e7c5af7cf/eval/r6_silent_results.log#L1-L7) favored the direct number for all 73 comparisons (48 SI and 25 SX). Its evidence came from a lip model scoring supplied prompts. The log does not identify each checked SX row.

**Discard the original 1,376/1,080 result as an accuracy estimate.** Its `N+2` assignment failed the timing and recognition checks below. A separate [direct-ID plan](../../server/prime/ssr_direct.py) changed only the video number for each sealed prompt, using the external source rule. Both studies use the same 128 distinct normalized texts from the [NLTK TIMIT sample](https://github.com/nltk/nltk_data/blob/550b6625bcef1f2abff2ff770a5a0d272c9c6b2a/packages/corpora/timit.zip), text SHA-256 `687a7a890440ef46354c349de5837a33cb8ecc9aec03f660a214d037f03cff6f`. Only ten physical videos occur in both studies. All ten had identical crop hashes and identical predictions. The WER difference between the runs cannot measure reader improvement.

### How well does the assignment hold up?

The [Mac diagnostic](../../server/prime/ssr_validation.py) compares each frozen first-choice prediction with every candidate reference in its group. Shared words count repeats up to the lower frequency in the two texts. A rare hit is an exact word of at least four characters appearing in only one of the 128 references, counted once. There are 497 such types. The first column of measurements is Pearson correlation between normalized reference character count without spaces and crop frame count. The next two show observed totals and average totals after shuffling videos among prompts of the same class.

| Assignment and group | Length correlation | Shared words / shuffled | Rare hits / shuffled | Strict first | Pairwise win |
| --- | ---: | ---: | ---: | ---: | ---: |
| Direct, all | .799 | 165 / 59.62 | 26 / 1.45 | 34/128 | 76.7% |
| Direct, SI | .869 | 93 / 25.06 | 15 / 0.91 | 25/48 | 85.8% |
| Direct, SX | .734 | 72 / 34.54 | 11 / 0.52 | 16/80 | 71.8% |
| Direct, footage absent from the first run | .799 | 157 / 56.33 | 23 / 1.42 | 31/118 | 78.1% |
| Rejected `N+2`, all | .034 | 64 / 57.21 | 0 / 0.79 | 0/128 | 50.8% |
| Rejected `N+2`, SI | .036 | 35 / 24.63 | 0 / 0.45 | 0/48 | 52.0% |
| Rejected `N+2`, SX | −.040 | 29 / 32.55 | 0 / 0.33 | 0/80 | 50.2% |

* **Ranking.** Rank references by multiset character trigram Dice similarity to the prediction after joining normalized words with spaces. Strict first requires beating every distractor in that row's group, hence the separate SI and SX results do not sum to the pooled result. Pairwise wins give ties half credit. Mean similarity on the direct assignment was .150 versus .062 shuffled. Restricting distractors to references with the same word count left 126 clips with a rival. The assigned prompt won outright on 54 (54.5 with tied firsts split, 12 expected by chance). [Hush's 99.2% result](https://github.com/sam-siavoshian/hush/blob/0b6487db3a4559404b1e36639d6e3e2e7c5af7cf/eval/r6_silent_results.log#L6) instead scores supplied candidate texts against the video and corrects each text's score using other videos.
* **Uncertainty.** The direct rows' length correlations, word overlaps, rare hits and mean trigram similarity each had one-sided permutation `p = .0001`, the minimum with 9,999 draws, seed 20261226, counting ties and adding one. Holding both class and reference word count fixed still gave 165 shared words versus 90.67, 26 rare hits versus 6.65, and .150 similarity versus .082, all `p = .0001`. Singletons stay fixed. For the original run, overall word overlap had `p = .1469`, though SI alone gave `p = .0103`. These are exploratory, correlated tests without multiplicity correction. They support the overall assignment. They cannot establish the error probability of any particular transcript.
* **Shift checks.** We compared only available pairs whose physical video numbers differed from the assigned number by −3 through +4, excluding zero for the alternatives. At −2 in the original run, the ten intersecting videos yielded three rare hits and a length correlation of .792, which prompted the source check. Each nonzero shift had only 1–13 pairs. In the direct run such shifts gave at most one rare hit each. The +1 correlation reached .867 on ten pairs with zero rare hits, illustrating the risk of choosing an offset from sparse comparisons. No shifts were used to relabel individual clips.

### Geometry and timing

The worker rejects audio streams, uses the lower 64 rows of each 128×128 composite, corrects the squeezed aspect, centers the lip seam and returns 88×88 grayscale frames. It follows [Hush's geometry](https://github.com/sam-siavoshian/hush/blob/0b6487db3a4559404b1e36639d6e3e2e7c5af7cf/eval/r6_silent_ssr.py#L1-L46) and interprets the 30 Hz proxy as retaining frames from a [59.94 Hz source](https://aclanthology.org/2022.lrec-1.741.pdf#page=2), resampled as 60 to 25 Hz. The returned direct crops contained 18,472 frames. A peak-motion image from each of all 128 showed visible, roughly centered lips. Repeated edge pixels occupied a median of 16 rows above, 11 below and eight columns on the left. Median central brightness was 204/255 and within-clip standard deviation 34.5. These bright, padded helmet views differ from ordinary webcam crops.

Central mean absolute frame changes had medians of 3.00, 2.65 and 0.96 grayscale levels over the first quarter, middle half and final quarter. This suggests idle tails. Median full length was 141.5 frames, versus a 103-frame motion span estimated with a five-frame moving average and a threshold one quarter of the way between its 10th and 90th percentiles. Reference characters correlated .828 with that span. No frames were removed. Applying [Hush's report filter](https://github.com/sam-siavoshian/hush/blob/0b6487db3a4559404b1e36639d6e3e2e7c5af7cf/eval/r6_silent_eval.py#L10-L16) (`N > 147`) and [apostrophe rule](https://github.com/sam-siavoshian/hush/blob/0b6487db3a4559404b1e36639d6e3e2e7c5af7cf/hush/prompts.py#L20-L21) reproduces 103 clips and 885 words in 15,063 frames, or [their 1.47 words/s](https://github.com/sam-siavoshian/hush/blob/0b6487db3a4559404b1e36639d6e3e2e7c5af7cf/eval/r6_silent_results.log#L3). That agreement supports implementation consistency. The returned crops cannot verify the actual acquisition clock or that the speaker read each prompt verbatim.

### Direct-ID stock reader results

All 128 clips produced a nonempty hypothesis. There were 900 substitutions, 57 deletions, 264 insertions and **zero exact sentences**. A 95% percentile bootstrap interval for WER, using 9,999 clip resamples within prompt class, was 107.3–119.0% overall, 94.5–114.9% for SI and 113.2–126.5% for SX. These intervals assume the inferred labels and describe variation among these clips from one person. They exclude uncertainty across people and cameras.

| Provisional subset | Clips | Edits / app words | WER |
| --- | ---: | ---: | ---: |
| All | 128 | 1,221 / 1,080 | 113.1% |
| 5–8 words | 73 | 550 / 474 | 116.0% |
| SX, seven readers per prompt in original TIMIT | 80 | 742 / 620 | 119.7% |
| SI, one reader per prompt in original TIMIT | 48 | 479 / 460 | 104.1% |
| Exact normalized match in first 5,000 voiced TaL auxiliaries | 54 | 516 / 460 | 112.2% |
| Match only in the additional 3,921 voiced auxiliaries | 51 | 473 / 404 | 117.1% |
| Outside both pools | 23 | 232 / 216 | 107.4% |
| SI and outside both pools | 20 | 191 / 193 | 99.0% |

These are overlapping breakdowns. All SSR videos use the **same person**. The frequency classes describe the TIMIT design in its bundled `readme.doc`. Use the [app's word rule](../../server/cleanup.py#L18) and [public split normalization](../../server/prime/speaker_split.py#L24). There are zero normalized matches in the 1,503 silent TaL labels or the 300 SoniSpeech training labels. The 8,921-row [auxiliary inventory](../../server/prime/session_reserve.py#L205-L237) is pinned in the reporter. Pool membership indicates possible exposure. The [selected fourth pass](public-pool.md#december-25-results) used 4,000 of the first 5,000 after [sorting by frame count](../../server/prime/finetune.py#L360-L392). The archived label order alone cannot identify the exact 4,000. Language pretraining may also contain TIMIT prompts.

Report all 128 and break out SI. The most defensible sensitivity check for a TaL-trained reader is `timit_si_tal_outside` (20 clips). It excludes both known prompt pools and belongs to the class with full external ordering coverage. Even this subset remains a stress diagnostic, especially when the reader is related to the model that checked ordering. Avoid training or choosing deployment thresholds on these inferred labels. This stock reader had no project fine-tuning exposure to either pool.

**Terms.** The SSR project specifies [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/) and the Zenodo proxy record lists CC BY 4.0. Use only for noncommercial research. The [NLTK package index](https://github.com/nltk/nltk_data/blob/550b6625bcef1f2abff2ff770a5a0d272c9c6b2a/index.xml) and the bundled README credit the Linguistic Data Consortium, 1993, and specify Creative Commons Attribution Non-Commercial ShareAlike without a version. Keep the key on the Mac. No full TIMIT or WSJ transcript rights are assumed.

### Reproduce with public inputs only

On a Mac, start in the repository root with a fresh private study directory. The [sealed reporter](../../server/prime/ssr_proxy_report.py) reads only the compressed prompt member from NLTK. Its legacy `stage/ssr-plan.json` and sealed provenance preserve the rejected starting numbers to keep the key and row order byte-identical. Convert that plan to the direct numbering rule before staging. Keep the reporter, validator, key and study directory on the Mac.

```sh
python3 -B server/prime/ssr_proxy_report.py --public-data-only seal "$PROXY_ROOT" \
    --tal-all /tmp/ls5k/reserve/tal-all.json
python3 -B - "$PROXY_ROOT" <<'PY'
from pathlib import Path
import sys
from server.prime.ssr_direct import direct_plan
from server.prime.ssr_proxy import publish
first = (Path(sys.argv[1]) / "stage/ssr-plan.json").read_bytes()
publish(Path("ssr-direct-plan.json"), direct_plan(first))
PY
```

Stage `ssr-direct-plan.json` and the [worker scripts](../../server/prime/ssr_direct.py) in the standard server layout. Under `prime/` include `ssr_direct`, `ssr_proxy`, `ssr_decode`, `lm_fusion`, `align_transfer`, `attention_eval`, `evaluate`, `finetune`, `paired_report`, `pooled_study`, `speaker_split`, `view_study` and `export_tuned` as Python files. Include `avsr.py`, `samples.py`, pinned ESPnet files and both English unigram files under `vendor/auto_avsr/`, plus the [pinned stock base.pth](../../server/prime/pooled_study.py#L17). Python 3.11+, NumPy, PyAV and headless OpenCV support acquisition. The [blind reader](../../server/prime/ssr_decode.py) needs CUDA PyTorch and SentencePiece.

Budget 2,489,140,260 download bytes and roughly 3 GB of disk for public data. The [acquisition script](../../server/prime/ssr_proxy.py) checks the published archive MD5, SHA-256 of the file and checksum indexes, aggregate SHA-256 of selected hashes and every selected file before decoding. It reads only the requested lip videos. A complete cache works offline with `--max-mb 0`. Set `PIN` to the printed index digest before inference. The direct study's pin was `8d0fcbec0f151634e3bab283c895a4516a7352b2fc135f1016db070f5b72d07e`.

```sh
python -Bu prime/ssr_direct.py data --public-data-only prepare ssr-direct \
    --plan ssr-direct-plan.json --cache ssr-cache
python -B prime/ssr_direct.py data --public-data-only verify ssr-direct --index-sha256 "$PIN"
python -Bu prime/ssr_direct.py predict --public-data-only --root ssr-direct \
    --index-sha256 "$PIN" --output ssr-direct-predictions.json
```

The only arm, `stock_zero`, uses the [Recognizer](../../server/avsr.py#L41-L63) with stock weights, FP32, batches of six and [width-six attention search with final CTC rescoring](../../server/prime/attention_eval.py#L54-L75). The [shared loader](../../server/prime/lm_fusion.py#L190-L220) adds a project prior, so this pass reuses its hash and token checks only. There was no external language model, training, prompt access or label-dependent crop selection on the worker. The scorer requires every ID in order and counts missing tracks as full deletions. Return `ssr-direct/index.json` as `ssr-direct-index.json` and the prediction packet. The optional validation step below also requires the **original byte-identical archives and packets** from the two studies. It verifies fixed input digests and per-clip pixels. Omit the two `--origin-` arguments to skip checking identical predictions for the ten shared files.

```sh
python3 -B server/prime/ssr_direct.py report --public-data-only score "$PROXY_ROOT" \
    --index ssr-direct-index.json --index-sha256 "$PIN" \
    --predictions ssr-direct-predictions.json --output ssr-direct-scores.json
python3 -B server/prime/ssr_validation.py --public-data-only --mapping direct "$PROXY_ROOT" \
    --index ssr-direct-index.json --crops ssr-direct.tar --predictions ssr-direct-predictions.json \
    --origin-index ssr-index.json --origin-predictions ssr-proxy-predictions.json --output direct-check.json
python3 -B server/prime/ssr_validation.py --public-data-only --mapping origin "$PROXY_ROOT" \
    --index ssr-index.json --crops ssr-crops.tar --predictions ssr-proxy-predictions.json --output origin-check.json
cd server
python -B -m pytest -q -W error tests/test_ssr*.py
```

## Why the reader search did not change the recommendation

* **Synthetic silent data.** [SoniGAN Table 1](https://arxiv.org/pdf/2610.15671#page=3) reports 25.9% → 23.6% ultrasonic WER from 104 synthetic hours. The final 14.9% also incorporated additional real sessions, a 4,789-word training lexicon, 4-gram scoring, Qwen3-4B and a five-model ensemble. Its generated representation is an echo profile. I found no released camera checkpoint on the [authors' project page](https://sorrento21.github.io/papers/sonigan.html). [LipGen](https://arxiv.org/pdf/2501.04204#page=3) evaluated 500 isolated LRW words, with pose augmentation. The [SynthVSR project repository](https://github.com/liuxubo717/SynthVSR/tree/1c5d6ee02a7f84177550aa7cefb00cfae875d663) contains a website, figure and citation, with no inference weights or code. Generating lips conditioned on voiced speech has no verified advantage for unvoiced articulation here.
* **Teachers that see visual features.** [DLLM-VSR's MIT release](https://huggingface.co/jh-y/dllm-vsr/blob/7a9cd4238a9ae88ac8a4bfc811c2b3465e71b437/README.md) and [code](https://github.com/JeongHun0716/dllm-vsr) provide an alternative to left-to-right decoding. It needs a separate visual encoder, [Apache-2.0 Dream-7B](https://huggingface.co/Dream-org/Dream-v0-Instruct-7B/blob/05334cb9faaf763692dcf9d8737c642be2b2a6ae/README.md), projector, adapters and a length predictor. The USR variant reports 39.9% WildVSR. Using true answer lengths would leak evaluation labels. [FLARE-LLM](reader-frontier.md#1--flare-large-with-both-visual-streams) reports [34.3% versus 36.9%](https://arxiv.org/pdf/2610.19559#page=6) from its language path on the same **voiced** benchmark. Neither result measures genuinely unvoiced dictation. [Read My Lips](https://arxiv.org/pdf/2611.33117#page=3) also uses audible surrounding context unavailable here.
* **Human comparisons.** The [MaFI study](https://arxiv.org/pdf/2606.07435#page=2) compared human readers with models on 2,189 isolated words. Its language-only comparisons show why a strong average word score need not measure visual discrimination. I found no independently held-out multi-speaker comparison on spontaneous unvoiced English messages with both public weights and a reproducible webcam protocol. A better published voiced WER alone is a poor reason for another expensive port.
