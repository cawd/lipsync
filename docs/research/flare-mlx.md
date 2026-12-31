# Face and lip reading on Apple silicon

December 30, 2026 · [Setup and evaluation](../../Engine/README.md)

**The reader produces a local preview. Accuracy is the limiting factor.** The initial 4-bit model made 18 word edits across 23 reference words on two genuinely silent examples. Both sentences were wrong. This is a smoke test with one speaker.

## What was checked

The development machine was an M3 Max with 48 GB unified memory. The phone app uses the mesh to locate two regions of the same sensor exposure. Both views are sampled at 25 Hz. Display mirroring does not affect inference. Mac inference uses the released [FLARE Large visual weights and FLARE-LLM stage 3 adapter](https://huggingface.co/Anony94/FLARE-checkpoints), Qwen2.5-7B base and MLX. The Mac transcribes the whole hold on release.

The MLX encoder was compared against the [local PyTorch reference](../../Reference/server/flare_eval.py) with the pinned original weights. The largest per-frame relative L2 differences on the two silent clips were 0.424% and 0.460%. This checks implementation agreement with that reference. The reference itself has no published parity test against the authors' full research environment.

The decoder tests check all 400 adapter tensors, projection accuracy and reordering of cached attention states during beam search. The published [FLARE paper](https://arxiv.org/pdf/2610.19559#page=6) reports 13.2% word error for Large with the LLM on LRS3, a different task involving voiced recordings decoded visually. The [archived 200-take study](../../Reference/server/prime/flare_adapt.py) used plain FLARE.

## Silent inputs

Two public samples came from Zhang, Liu, Guimbretière and Zhang, [SoniSpeech](https://doi.org/10.7298/xjjr-9m85), Cornell, 2026, [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/). The test used silent_eval/session_008, test_00350 and test_00351, with 95 and 139 frames. A temporary research fixture used webcam landmarks for face and mouth cropping and resampled the views to grayscale at 25 Hz. This is a proxy for phone alignment. Audio and reference text were excluded from inference. The temporary image arrays were removed.

The scorer case-folded and split punctuation, so an apostrophe creates a word boundary. There were 9 and 14 reference words. Both clips passed the motion gate.

| Reader | First clip edits | Second clip edits | Total edits / 23 |
| --- | ---: | ---: | ---: |
| FLARE-LLM face and lip, Q4, beam 3 | 8 | 10 | 18 |
| FLARE-LLM face and lip, Q8, beam 3 | 8 | 11 | 19 |
| FLARE-LLM face and lip, BF16 Qwen, beam 3 | 8 | 11 | 19 |
| FLARE-LLM lips alone, Q4, beam 3 | 7 | 10 | 17 |
| FLARE-LLM lips alone, Q8 or BF16 Qwen, beam 3 | 6 | 10 | 16 |
| FLARE face and lip, ordinary decoder, beam 6 | 7 | 12 | 19 |

No tested setting returned an exact sentence. These examples provide no evidence of a dual-view advantage on this speaker. The app retains the requested dual-view architecture. The 40-take study measures the tradeoff on the user's own phone before any personal training.

## Latency and failure behavior

The timing fixture was the three-second voiced recording swwp2s from Cooke, Barker, Cunningham and Shao, [GRID](https://spandh.dcs.shef.ac.uk/gridcorpus/), 2006. The audio stream was discarded. Measurements start with a complete 75-pair buffer and end at the Swift caller after receipt of the text. The two warm repeats exclude initial model load, phone capture, USB and UI drawing.

| Qwen precision | Worker ready | First decode | Two warm runs |
| --- | ---: | ---: | ---: |
| 4-bit | 1.73 s | 0.44 s | 0.36 s, 0.36 s |
| 8-bit | 3.15 s | 0.56 s | 0.38 s, 0.38 s |
| BF16 | 4.65 s | 3.54 s | 0.52 s, 0.53 s |

All three outputs had mistakes. Warm timings vary with clip length, the number of generated tokens, system load and beam width. Wider search on this particular recording did not reduce errors. The 4-bit default uses less memory and had the shortest warm latency here.

All three ungated reader paths produced words on a synthetic static hold. The app rejected that hold. A motion check cannot establish speech intent. The user controls capture, sees the result and chooses whether to copy it. No automatic insertion or cloud fallback is enabled.
