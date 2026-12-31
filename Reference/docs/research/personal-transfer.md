# Personalization and transfer to Mac dictation

25 December 2026 · Apple silicon, Auto-AVSR and a one-time private GPU study

**Keep both Mac readers available.** Research won on a handful of recently saved messages. Personal won the established calibration check. The new rank 32 adapter won the GPU comparison and failed the Mac promotion test. It remains an offline candidate.

## What the app actually recognized

[Paired replay](../../server/prime/check_transfer.py) ran the same clips in the installed MLX and Core ML decoder, staging each alternate in a temporary app. The benchmark passes numbered frames and a placeholder reference into the reader. It scores the first raw transcript without saved names or phrase replay. The scorer counts substitutions, deletions and insertions. The following entries are word errors, followed by exact sentences in parentheses.

| Reader | Six selection prompts, 38 words | Five later messages, 40 words |
| --- | ---: | ---: |
| Personal with the frozen projection | 3 (5/6) | 15 (2/5) |
| Research, TaL multiview epoch 3 | 13 (1/6) | 9 (3/5) |
| Private GPU winner, rank 32 | 4 (4/6) | 15 (2/5) |

Research improved two later clips and hurt none. Its best possible selection among three complete candidates still had nine errors. The private GPU candidate could at best fall from 15 to 14. The current cleanup pass changed neither total. Improving the hypotheses themselves matters more here than choosing between them.

The six selection phrases have been used repeatedly to gate updates. The five later messages include two corrections and three confirmations, and some were collected while Research was active. A confirmation can favor the reader that produced it. These are diagnostic measurements from a small, self-selected sample. A future success metric should count both accepted messages and corrections from a new session, with the model choice fixed before recording. Avoid attributing all differences to brightness. The later crops averaged about 71 on the 0–255 scale, compared with 151 on the six prompts. Adding an offset, lifting shadows with gamma or increasing gain left Personal at 15 errors in [a separate replay](../../server/prime/exposure_check.py).

A separate local refit of the TaL encoder using 18 prompts and 14 corrections reached six errors on the selection prompts. Reusing the old projection on that encoder gave four. Both missed the three-error target. The live app prevents this combination.

## The private Prime experiment

After explicit authorization, [the packer](../../server/prime/personal_pack.py) selected 18 training prompts and the original 14 corrective mouth clips. It encrypted numbered grayscale videos and intended transcripts to a temporary sandbox certificate. The six selection prompts and all later clips stayed on the Mac. No audio, full-face frames, session metadata, original mistakes or database were included. The GPU ran in Magical-Test. Each refit remained private. The selected checkpoint came back encrypted and its SHA-256 was verified. Temporary inputs and outputs were removed before deleting the sandbox. No ongoing cloud sync is enabled.

[The study](../../server/prime/personal_study.py) starts from stock and holds out six distinct training prompts per fold, covering every lighting block. Each fit uses the other 12 plus all 14 corrections. All 18 prompts receive one out-of-fold prediction. The six-beam GPU decoder rescores attention hypotheses with CTC. Rank denotes how many dimensions the trainable projection update uses. The Mac folds the update into a fixed-size matrix.

| Training method | Errors / 116 | Exact / 18 |
| --- | ---: | ---: |
| Stock | 42 | 7 |
| Personal recipe, rank 8 | 30 | 9 |
| Rank 8 with mirror and masking | 30 | 9 |
| Early attention layers | 38 | 5 |
| Middle attention layers | 33 | 6 |
| Both layer groups with augmentation | 30 | 9 |
| Rank 32 | 23 | 10 |
| Rank 16 | 24 | 11 |
| Rank 32 with a lower learning rate | 32 | 7 |
| Rank 64 | 28 | 9 |
| Rank 32 with augmentation | 31 | 8 |

We tested the last four variants after the initial six. Selection minimized total word errors, breaking ties by exact phrases. Rank 16 scored the most complete sentences. The GPU winner was refit on all 32 inputs, converted to six-bit MLX and evaluated once against the frozen Personal projection. The GPU and Mac numbers cover different examples and different search implementations. The difference cannot isolate a quantization effect.

## What to test next

1. **Measure new messages before learning from them.** Track exact sentences, word edits and latency by recording session. Compare the two frozen readers on the same holds. Separate repeated names and commands from novel sentences. Keep labels out of inference. A test that only collects failures cannot measure the rate of success.
2. **Train for the actual camera and speaking mode.** [Kashiwagi et al., Table 1](https://www.isca-archive.org/interspeech_2023/kashiwagi23_interspeech.pdf) show that genuine silent supervision helps on a restricted phrase inventory. [Speaker-specific prompt tuning](https://arxiv.org/abs/2302.08102) is a plausible low-data experiment, but its LRW-ID and GRID results give no guarantee for free dictation. Compare a small learned feature prompt with rank 32 at equal data and latency. Prioritize independent sessions over more passes through the same recordings.
3. **Give common phrases their own test.** [LipLearner](https://arxiv.org/abs/2302.05907) studies personalized commands via few-shot contrastive learning. Measure whether an explicitly saved phrase comes back in another recording and how often it wrongly replaces a similar sentence. Report both rates before broadening automatic replacements.
4. **Use strong models as teachers only after camera validation.** The [SilentVSR card](https://huggingface.co/ebowwa/silentvsr-models) identifies the same upstream base hash as LipSync. [DLLM-VSR](https://huggingface.co/jh-y/dllm-vsr) uses a seven-billion-parameter decoder and separate visual encoders. Its checkpoints need a separate deployment path. [FLARE](https://arxiv.org/abs/2610.19559) reports strong results on spoken video, but the [earlier local comparison](README.md) found that the tested releases did not beat Personal on this user's prompts. Retain the compact reader until a teacher demonstrates better targets on actual silent holds.

## Reproduce the private Mac comparison

Run from the repository root with the private archive available. This produces only an aggregate console report. The later cohort grows when new messages are explicitly saved. A changed training cohort stops replay to prevent accidental reuse. The study has no automatic upload path.

```sh
umask 077
research="$HOME/Library/Application Support/LipSync/Research"
trial="$(mktemp -d)"
server/.venv/bin/python server/prime/export_tuned.py "$research/personal-20261225/winner.pt" --output "$trial/rank32.safetensors"
server/.venv/bin/python server/prime/check_transfer.py "$research/multiview3.safetensors" "$trial/rank32.safetensors"
rm "$trial/rank32.safetensors"
rmdir "$trial"
```
