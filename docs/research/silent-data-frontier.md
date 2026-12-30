# Silent English mouthing without new practice

26 December 2026 · Public video-only research · File and label audit, no models run

**Run one controlled test of intermediate CTC on the existing 555 silent TaL clips. Reserve four more SoniSpeech sessions before fitting anything.** I found no additional public collection that I could verify combines spontaneous short English messages, several people, actual unvoiced and unwhispered articulation, ordinary camera video, reliable labels and independent training rights. The closest leads answer different questions.

| Priority | New evidence | What it can test |
| --- | --- | --- |
| 1 | SoniSpeech silent evaluation sessions 017–020 have 200 unique prompts, 42 with 5–8 words | Transfer to other sessions of one frontal-camera speaker, subject to checking past use |
| 2 | LipType has 24 candidate recordings under two participant IDs missing from the 867-clip benchmark | Sensitivity to additional people on **repeated** prompts, after verifying the files |
| 3 | SoniSpeech silent training has 903 prompts of 5–8 words and 1,757 of 5–10 after one exclusion | A controlled test of short conversational prompts from one speaker |
| 4 | TaL has 448 time-coded spontaneous **voiced** segments from training speakers | Auxiliary visual supervision only |

I checked public archive indexes, transcripts, file headers and the [previous experiments](overnight.md#public-model-comparisons). HTTP range checks used anonymous curl requests with size caps. No full recordings were fetched or decoded. Counts are based on labels and file metadata. Eligibility still depends on prior use, image quality, timing and duplicate checks. Throughout, [word counts](../../server/cleanup.py#L18) use `re.findall(r"\w+", text.casefold())`, which splits contractions. Overlap uses [the split normalizer](../../server/prime/speaker_split.py#L24), which joins those tokens and removes underscores.

## First trial with the existing split

The [paired teacher](silent-transfer-sources.md#recommended-trial) already ran. At the fixed fifth pass, continuation made 444 word errors, voiced next-token supervision 448 and clean silent supervision 449. The frozen [mixed reader](public-pool.md) made 435. A different question is whether forcing the **middle of the visual encoder** to predict the human transcript helps it retain useful motion information. Connectionist temporal classification (CTC) can supervise that layer without frame alignments, audio, a second recording or extra inference work.

* [Burchi and Timofte, Table 7](https://arxiv.org/pdf/2301.01456#page=7) report visual-only English word error rate (WER) falling from 37.39% to 33.82% on LRS2 and 44.96% to 40.63% on LRS3. They combined intermediate losses with prediction feedback every three blocks on ordinary spoken video. That comparison cannot isolate the loss.
* [Lee and Watanabe, equations 13–14 and Table 2](https://arxiv.org/pdf/2102.03216#page=4) isolated a midpoint loss with 30% of the CTC weight on a 12-layer acoustic Conformer. WER went from 12.4% to 10.8% on WSJ eval92 and 9.8% to 9.1% on TED-LIUM2 test. [Nozaki and Komatsu, Table 1](https://www.isca-archive.org/interspeech_2021/nozaki21_interspeech.pdf#page=3) report 12.2% to 10.1% for plain intermediate CTC and 9.4% with feedback on an 18-layer acoustic encoder. **None of these results establishes a benefit for genuinely silent sentences.**

Keep the following experiment to one change between arms. Reserve the phone and Cornell sets for evaluation.

1. Start both arms at the pinned public prior in [the continuation recipe](../../server/prime/pooled_study.py#L41). Train the projection and all 12 encoder blocks, keep the visual frontend and prediction heads frozen. Use seed 42, identical order, shifts, flips and time masks, AdamW at 0.000004, batch six, five passes over 555 silent training clips and 465 updates. No teacher, word risk or extra data.
2. Keep [joint_loss](../../server/prime/finetune.py#L250) unchanged for the control. In the challenger replace only its per-example CTC term with `0.7 * CTC12 + 0.3 * CTC6`. The [default weight](https://github.com/mpc001/auto_avsr/blob/182b62837773ab01052d4ac21ef1d2203ea7d267/espnet/nets/pytorch_backend/e2e_asr_conformer.py#L22) gives 0.90 attention, 0.07 final CTC and 0.03 midpoint CTC. Preserve division by target length before averaging. These weights are a proposal.
3. During the same [masked forward pass](../../server/prime/finetune.py#L236), capture the differentiable output of `video.encoder.encoders[5]`. Take the first element of the block result, then the first element again if it [includes position embeddings](https://github.com/mpc001/auto_avsr/blob/182b62837773ab01052d4ac21ef1d2203ea7d267/espnet/nets/pytorch_backend/encoder/conformer_encoder.py#L167). Apply the shared final normalization when enabled and frozen `video.ctc.ctc_lo`. Reuse the same unpadded lengths, labels, blank, FP32 loss and per-item reduction. Remove the hook after each forward. Check zero midpoint weight reproduces control logits and gradients, and midpoint loss alone reaches blocks 1–6. No feedback path or export change.
4. Explicitly run [width-six attention with CTC rescoring](../../server/prime/attention_eval.py) on **pass five** for both arms. The study wrapper normally selects by greedy scores. On the 97 TaL development clips, report substitutions, deletions, insertions, exact phrases and paired WER differences bootstrapped over 12 speakers. [Require](../../server/prime/transfer_gate.py) fewer than 435 errors on 761 words, at least five exact phrases and a win over matched continuation. Repeat a promising result with paired seeds before freezing. Watch for a gain from a single speaker.

Use the [previously scored](overnight.md#public-model-comparisons) TaL test (560 errors on 812 words) and LipType (3,390 on 4,877, including 2,024 on 2,669 everyday words) as regression checks. Report everyday phrases separately. A gain on LRS alone failed to transfer overnight. Keep the decoder, crops and failed-track policy fixed. Score raw frames without phrase lists, corrections, cleanup, enrollment or target-speaker adaptation.

## Cornell SoniSpeech · one person, two separate uses

[Zhang et al., §§3–5](https://www.isca-archive.org/interspeech_2026/zhang26y_interspeech.pdf#page=3) recorded one speaker reading prompts from [synthetic dialogues](https://aclanthology.org/2023.emnlp-main.799/) wearing sensing glasses. Silent recordings explicitly excluded whispering and vocalization. The camera is frontal 1080p at 30 Hz. The paper's recognition scores use ultrasonic sensing. [Cornell release](https://doi.org/10.7298/xjjr-9m85) · [README and license](https://ecommons.cornell.edu/server/api/core/bitstreams/2a42bd4c-dfc8-4326-88a5-a2242052d8b1/content)

I read the final 24,576 bytes of each of nine ZIP64 archives by HTTP 206. Each lists 40 MP4/JSON pairs across modes. I verified all 180 silent JSON members against their ZIP CRCs. Each contains 50 nonempty references with `start` and `end` in seconds, positive durations and no overlap above 1 ms. IDs are contiguous, with `train_00000…07999` and `test_00000…00999` each starting in session 001. Within each split every normalized reference is unique. **One prompt crosses splits. Exclude `train_01446` (029) in both modes and keep `test_00490` (010) held out.** This does not establish that an earlier model saw the training copy.

### Reserve evaluation sessions 017–020

The [small importer](../../scripts/import-sonispeech.py#L62) used 005, 008 and 011. The [650-clip study](paired-5000.md) used [the other 13 sessions through 016](../../scripts/soni_scale.py#L39). The next four have no normalized matches with the 8,000 training or first 800 evaluation prompts. Confirm against historical study manifests in **both** modes before calling these unseen. Keep all four together for one frozen comparison. Their 200 prompts span 2,866 words and 1,003.44 seconds. Predeclare the 42 short prompts (286 words) as a secondary result. Report all four session scores and count tracking failures as empty predictions.

| Silent eval | Test indices | ZIP | Inclusive byte range, MP4 through JSON | MP4 bytes | MP4 CRC32 | Words | 5–8 words |
| --- | --- | --- | --- | ---: | --- | ---: | ---: |
| 017 | 800–849 | 04 | `2608942929-2689050408` | 80,098,638 | `07e02b58` | 784 | 6 |
| 018 | 850–899 | 06 | `7997859632-8071346246` | 73,478,351 | `c99562f0` | 648 | 15 |
| 019 | 900–949 | 02 | `8369005420-8441150339` | 72,136,632 | `b1c3fea6` | 633 | 15 |
| 020 | 950–999 | 02 | `2841830568-2927494421` | 85,654,951 | `8268abc2` | 801 | 6 |

Use [Remote and BITSTREAMS](../../scripts/crop_replication.py#L45) with `zipfile.ZipFile` to index by member name. The list order differs from the ZIP numbers. Read only `SoniSpeech_silent_{train,eval}/session_NNN/{video.mp4,transcript.json}`. The four evaluation MP4s total 311,368,572 bytes. The ranges above include a 108-byte local JSON header after each MP4. Require HTTP 206, exact Content-Range and a byte cap. Verify filenames, lengths and both ZIP CRCs, then pin SHA-256.

<details>
<summary>Cornell bitstreams and checksums for reproducing the audit</summary>

Use `https://ecommons.cornell.edu/server/api/core/bitstreams/<UUID>/content` with the following UUIDs.

| ZIP | UUID |
| --- | --- |
| 02 | `5d7032fb-be4c-4410-ad65-dd86c5859186` |
| 04 | `c69ba806-d68d-469c-bec7-fdd394ca218f` |
| 06 | `3672ed72-2445-46c5-be2d-fb61ef8bd548` |

For each set in numeric session order, concatenate the binary SHA-256 digests of the raw transcript JSON members, then SHA-256 that byte string. The 160 silent training sessions gave `2cb4de1fa48703f941457d8b1ae427d231919706187b2b129ef9449c4ca29d59`. Silent evaluation 017–020 gave `b675df8d3d77d9f73aedc7f8830f52286efb68fdee3ef878ef2ca7aed1a87678`. These cover labels and timestamps only.

</details>

### Training candidates after exclusions

Among 8,000 silent training labels, none has fewer than five scoring words. The 903 with 5–8 words cover 6,258 words and 45.2 minutes across all 160 sessions. Widening to ten gives 1,758, then 1,757 after the nine-word overlap above. **At least 509 of those lie outside the [1,248-clip specialist](prime-pilot.md)** by count alone. Even subtracting all 160 [dose examples](silent-practice.md#public-silent-dose-trial) and the 14 qualifying [early examples](../../scripts/import-sonispeech.py#L65) as if disjoint leaves 335 before other exclusions. Actual novelty requires matching historical IDs, normalized references and video hashes. The final 20 training sessions alone include 97 short prompts. The [paper, §5.2](https://www.isca-archive.org/interspeech_2026/zhang26y_interspeech.pdf#page=4) omitted these for a noisy microphone channel. Check their video independently.

For a small acquisition, rank training sessions by count of remaining 5–8-word labels, breaking ties by session number. Before subtracting prior manifests, **137, 059, 060, 073, 080, 098, 008, 145** contain 87 short prompts (599 words, 261.34 seconds) and 120 up to ten words in 598,953,161 video bytes. Training 008 and evaluation 008 are different recordings.

**Timing caveat for both splits.** I checked ZIP local headers, MP4 signatures and the `moov` sample tables of all 12 sessions above. Each has one H.264 video track at 1920×1080, 30 Hz. In each, only the final cue ends beyond the track, by 1.7–32.7 ms. Allow up to one frame of end rounding and flag larger discrepancies. Take actual presentation timestamps in `[start, min(end, track_duration))` without adding frames. Reset tracking per cue to avoid black gaps and use the [same stabilized 25 Hz 88×88 grayscale crop](crop-replication.md) for both readers.

Test length targeting separately. Earlier [pooled training](public-pool.md#december-25-results) with 278 rotating SoniSpeech examples per pass failed to beat the voiced mixture. After exclusions, expand the shortlist until it supplies 300 qualifying pairs matched by training session. Compare 60 distinct 5–10-word examples per pass against 60 longer examples, without replacement, plus all 555 TaL clips in both arms. Match augmentation and 515 updates per arm over five passes. Report duration and token totals since equal clip counts leave those unequal. A Cornell gain after Cornell training measures within-speaker transfer. Use TaL and LipType for transfer to other speakers.

## LipType · two additional participant IDs to audit

[Pandey and Arif, CHI 2021, footnote 14](https://www.asarif.com/pub/Pandey_CHI2021_LipType.pdf#page=10) specify articulation without sound. The [research release](https://www.asarif.com/resources/LipType_Data.zip) returned HTTP 206 for `3163414465-3164477707` of 3,164,477,708 bytes. Both the directory and README match the [importer's SHA-256 pins](../../scripts/liptype_eval.py#L26). I reproduced 867 eligible MP4s from 4,320, covering P1–P5 and P8–P12. **Leave those 867 unchanged.** The following is a separate, evaluation-only recovery proposal.

1. Group **all** MP4 members by uncompressed size and CRC32 before filtering. Require two or three copies, positive size and unanimity on participant, version (7 or 10 only) and zero-based phrase number. Keep the original limit of three raw filenames per participant/version/phrase. Reject the entire key if any associated group is empty or has conflicting IDs. Keep GRID excluded. Twenty-five groups mix GRID and other versions.
2. Count each surviving group once. This gives 71 candidates from 150 filenames, including 47 from already represented participants. Their 49 distinct prompts all occur in the 867. Applying the three-file limit only **after** deduplication would admit another 434 groups. Leave these excluded because the original take counts are unexplained. Use filename `Ph0…29` against README `Ph1…30` within the corresponding version, with the [same typo correction](../../scripts/liptype_eval.py#L43). These are intended prompts without independent per-take transcription.
3. Prioritize the following **24 groups, 138 words, 22 prompts of at most eight words**. They span 23 distinct texts. Bytes from each local header through offset +1,151 returned HTTP 206 for all 56 copies. After inflating the first 400 payload bytes, I found matching MP4 prefixes within each group and different prefixes across groups. This is insufficient to establish full identity, duration, tracking or label quality.

| Participant | Version | Zero-based filename phrase numbers |
| --- | --- | --- |
| P6 | 10, everyday | 0, 15, 18 |
| P7 | 7, LRS | 1, 2, 3, 4, 5, 6, 9, 15, 18, 20, 21, 24, 26, 29 |
| P7 | 10, everyday | 2, 14, 15, 20, 22, 27, 29 |

The 56 compressed payloads total 13,662,519 bytes. Verify CRCs and full SHA-256 equality before picking the lexicographically first filename per group. Screen decoded frames and near-duplicates against the original benchmark and each other. Review duration, motion and prompt provenance independently of predictions, especially the three tiny P6 files (each under 54 KB). Quarantine uncertain cases, freeze the eligible list and apply [the existing failure policy](../../server/prime/liptype_score.py). Report the two IDs separately. P7 supplies 21 of the 24. Neither person-level independence across sources nor unseen text is established. The [paper, p. 2](https://www.asarif.com/pub/Pandey_CHI2021_LipType.pdf#page=2) invites research and development. I found no separate dataset license in the archive. Keep it out of training and distribution.

## TaL · spontaneous spoken auxiliary data

The [5,000-clip benchmark](paired-5000.md) already covered all 1,503 eligible TaL silent videos. In the training-speaker folders, 455 TaL80 `xsil` takes represent only eight shared prompts. All 111 TaL1 whispered labels match same-session silent prompts. Preserve the [speaker and prompt exclusions](../../server/prime/speaker_split.py) and the existing evaluation use of repeats.

The [official paper, §2 and Table 3](https://ultrasuite.github.io/papers/tal_corpus_SLT2021.pdf#page=3) documents manually timed spontaneous speech. The [spoken importer](../../scripts/tal_auxiliary.py#L77) only selects `*_aud`. Using its 58 training speakers over [anonymous rsync](https://ultrasuite.github.io/download/) at `rsync://ultrasuite-rsync.inf.ed.ac.uk/tal-corpus/{TaL80,TaL1}/core/`, I found 58 TaL80 and six TaL1 nonempty `*_spo.lab` files with corresponding MP4s and text. The videos total 340,337,367 bytes. All 64 label files together took 41,045 bytes and yielded 448 intervals covering 39.41 minutes.

To verify one training pair without downloading video, run `rsync --list-only 'rsync://ultrasuite-rsync.inf.ed.ac.uk/tal-corpus/TaL80/core/01fi/028_spo.*'`. The label file is 575 bytes and the MP4 is 5,905,120 bytes. Fetch only the `.lab` and selected `.mp4` members.

Split each line at its first two commas for start seconds, end seconds and transcript. Exclude `day1_no_vid_sync`, require a letter and a full match to `[A-Za-z' ,.!?]+`, deduplicate normalized text and exclude training-speaker silent prompts. This preliminary screen leaves 202 intervals from 55 TaL80 speakers and 53 from the single TaL1 speaker. Only 23 and 30 respectively have 2–8 words. Apply the full pilot, held-out text, other-source and video exclusions next. Check segment timestamps against video before [25 Hz conversion](../../scripts/tal_scale.py). Add a separate validated segment ID format if testing this source. [Pool validation](../../server/prime/pool_schedule.py#L26) correctly rejects these IDs today. This is a lower priority because of the mode mismatch and concentration of short clips in one person.

## Leads to exclude

| Source | File or protocol check |
| --- | --- |
| [Silent webcam commands, ISS 2022](https://www.asarif.com/pub/Pandey_ISS2022_Silent_Eye_Gaze_Pointing.pdf#page=5) | The study describes 20 people × 10 keywords × 50 silent repetitions. The [public ZIP](https://www.theiilab.com/resources/Keywords_Data.zip) returned 206 for `39211307711-39211796302`. It lists P1–P12, 5,999 video files and 14 empty entries. **All 559 nonempty size/CRC groups have conflicting README keywords.** For example, P1/K1 and P1/K10 map to Press and Close, both 9,955,794 bytes with CRC `8d5cf401`. No verified segmentation key, usable split or independent dataset license. Reject filename labels. |
| [VSRICU, pp. 3–4 and 9](https://publications.rwth-aachen.de/record/889171/files/889171.pdf#page=9) | Six people, 1–8-word English and German sentences, two webcams. The study uses audio features. No confirmed silent subset. Access by author request only. |
| [Imperial normal/whispered/silent](https://ibug.doc.ic.ac.uk/resources/av-database-normal-whispered-silent-speech/) and [SSR7000](https://github.com/supernaiter/ssr7000) | Imperial's [download target](https://ibug-avs.eu/) and the [original README](https://github.com/supernaiter/ssr7000/blob/f1ee73cbe1df48f0990d2deca3b22e647719f7c4/README.md)'s [SSR7000 folder](https://drive.google.com/drive/folders/1DqI2WVa1S8CRIsrDQvUYbTKJVxHE_rfn?usp=sharing) returned 404. The [current proxy](https://zenodo.org/records/16934924) has [previously audited placeholder text](public-pool.md). No verified replacement labels. |

[TaL](https://ultrasuite.github.io/data/tal_corpus/) and [SoniSpeech](https://ecommons.cornell.edu/server/api/core/bitstreams/2a42bd4c-dfc8-4326-88a5-a2242052d8b1/content) specify [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/). Keep this work noncommercial, retain author credits, source and license links, and record processing changes. Check [base-model terms](https://github.com/mpc001/auto_avsr#license) separately before any distribution. No personal recordings, new practice or installed reader changes are needed for these tests.
