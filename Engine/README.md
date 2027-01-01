# Local FLARE and Qwen3.5 reader

Follow [Read a phrase](../README.md#read-a-phrase) for normal use. Setup requires Apple silicon, Python 3.12 via uv, and network access for dependencies and weights. Inference uses MLX and runs offline. The Mac starts a local child process, keeps the models loaded between holds, and exchanges raw bytes over private pipes. The worker has no network endpoint.

## Model path

- [VisualCropper](../Shared/VisualCropper.swift) samples the same sensor exposure twice at 25 Hz. Eye centers establish scale and rotation. The face view includes a margin around the mesh. The mouth view has a nominal 54.3-pixel inter-eye distance. These are engineering approximations to the [FLARE input recipe](https://github.com/jxzhanggg/FLARE/blob/7c8f76c788a01f9270a3badfd2eeab45a979c44a/flare_llm/README.md#L49-L52). Both views sample the central 88 pixels of a virtual 96-pixel square. Closed lips are preserved.
- The wire carries face then lips, one byte per grayscale pixel. [runner.py](runner.py) unpacks them and checks for localized motion. A guard rejects still or corrupted inputs but cannot reliably distinguish speech from other mouth movements.
- [visual.py](visual.py) takes uint8 arrays shaped `[frames, 88, 88]`. Each view is normalized once with `(pixel / 255 − 0.421) / 0.165`. The shared visual front end, distinct view projections and 18 context layers produce a 768-component vector per frame. There is no microphone input.
- [plain.py](plain.py) uses FLARE Large’s six-layer attention decoder to produce complete phrases from these features.
- [rerank.py](rerank.py) uses [Qwen3.5-9B, 4-bit MLX](https://huggingface.co/mlx-community/Qwen3.5-9B-4bit) to score the text of each candidate. Only a complete FLARE phrase can win, except that Self improvement can add a learned correction that FLARE has scored. This is a custom combination. The paper’s FLARE-LLM results refer to a different decoder trained with Qwen2.5.

## Live reading

During a hold the Mac submits a snapshot after 16 frames and then at most once per 10 new frames, or per 25 frames after the first 7.4 s of a run. FLARE decodes the entire prefix with beam width 6. If inference falls behind, the Mac skips superseded drafts. The mesh and crops continue to stream. Qwen runs only for complete windows and the final tail.

Readings can span multiple windows without interrupting the 25 Hz stream. [WindowJoiner](../Mac/WindowJoiner.swift) divides a long run into 300-frame (12 s) windows that advance by 250 frames, so neighbors share 2 s. A window is finalized once 10 more frames follow it. The last window of a run borrows earlier frames until it has at least 175. A run shorter than 310 frames is read whole, exactly as a single phrase. Windows never span a tracking gap. The Mac joins the results for one insertion and history entry on release. Updated phones receive the latest draft and final spoken words over the paired channel before any shortcut expansion.

For joined windows the request carries `"timed": true` and the reply adds `times`, one frame position per word. [timing.py](timing.py) replays the chosen text through the first four decoder layers, averages three cross-attention heads that follow the video, and fits a monotonic alignment. The Mac matches equal words that fall within 15 frames of each other and switches windows at the match nearest the middle of the shared frames. Without a match, each window keeps the words on its own half. Without `times`, words are spread evenly. The worker accepts up to 320 frames and allows the decoder half a step per frame beyond 128 steps for long windows.

Release stops new capture and waits for pending frames. FLARE uses beam width 12 on the original views. If there is a completed phrase, FLARE also tries contrast-adjusted views padded with three repeats of each boundary frame. The ten highest-scoring distinct phrases go to Qwen. Each gets its FLARE mean token log probability plus 0.25 times its Qwen mean token log probability. This is a ranking heuristic. The winner may still be wrong. Cancelling, losing tracking during capture or disconnecting discards provisional text. The worker never opens a recording folder.

### Reusing work

The worker avoids repeating computation and aims to produce the same readings. MLX may keep at most 1 GiB of freed GPU buffers. While a hold grows, `StreamCache` in [visual.py](visual.py) keeps the front-end features of the latest draft and computes only the new frames when the next request extends exactly the same frames. Drafts of a long reading start where its next window starts, so they benefit too. Every final request drops these features, and so do 10 seconds without a request. Qwen evaluates its shared prompt once and reuses that state for all candidates. `Reranker._scores(texts, prefix=...)` accepts other prompt tokens and caches them separately. Both caches are rebuilt when weights are replaced; call `clear()` or `clear_cache()` after editing weights in place. If the prompt cache fails, Qwen falls back to uncached scoring. Beam search selects its top scores with `argpartition`, in the same order as a full stable sort.

On an M3 Max, replaying the 40 clips below as growing holds gave the same 187 drafts and 40 final readings, with 104 edits both ways. Median final time fell from 390 ms to 259 ms. For 7-second windows joined from those clips it fell from about 700 ms to 520 ms, and draft time per window from 1.24 s to 0.88 s. Cached Qwen scores differ from uncached ones by about 0.01 on average, similar to ordinary batching noise, so a near tie can occasionally resolve differently.

[prepare.py](prepare.py) pins the [FLARE visual checkpoint](https://huggingface.co/Anony94/FLARE-checkpoints/tree/4274a85d71186eda7ac425e13e0de27596b3265a), its exports and Qwen3.5. Check the installed files offline from the repository root.

```sh
uv run --project Engine --frozen --offline Engine/prepare.py --check
```

## First-run setup in packaged builds

Packaged builds carry this engine in `Contents/Resources/Engine` and keep the weights in `~/Library/Application Support/LipSync/Models`, shared by the release and lab channels. [models.json](models.json) pins each file's Hugging Face revision, size and SHA-256. After changing a pin in `prepare.py`, update the sizes in [manifest.py](manifest.py) and run `uv run --project Engine --frozen Engine/manifest.py`.

Before pairing, the Mac asks to download about 10.8 GB. Downloads resume from `.downloads/` after a pause, a dropped connection or a relaunch, and transient failures are retried with backoff. A file reaches its final name only after its digest matches. [install.py](install.py) converts the FLARE archive with NumPy alone, producing the same bytes as `prepare.py`, and the archive is then deleted. The result takes about 6.8 GB.

Setup reuses verified files already in that folder, in the Hugging Face cache, in LM Studio's model folders, or in a folder chosen with **Use Existing Files**. Originals are never changed. Later launches compare file sizes and modification times with `.installed.json` and verify again after any change. [MODEL-LICENSES.txt](MODEL-LICENSES.txt) holds the MIT and Apache-2.0 notices. Plain Xcode builds, and lab builds given `LIPSYNC_MODELS` or `LIPSYNC_ENGINE`, skip this setup.

Run `sh Tools/test-model-setup.sh` to check the flow against a local test server.

## Self improvement

Self improvement is off by default, and ordinary requests never touch it. A final request with `"learn": true` gets three extra reply fields: `confidence` from 0 to 1, `low`, and an opaque `reading` id. The worker keeps the text and visual features of the last 16 such readings in memory only.

[confidence.py](confidence.py) estimates the share of words that are right. It combines four signals the reader already has: how closely both beams agree with the winner, the winner's lead over the runner-up, and the winner's FLARE and Qwen scores. `low` is set below 0.45. An empty reading is never low.

The weights come from a regularized logistic fit on 244 mouth-only clips, because no paired face and lip clips were available. Five-fold cross-validation gave a correlation of 0.76 with word accuracy and an AUROC of 0.86 for readings with at least 70% of words right. Fitting without one source and testing on it gave 0.82 to 0.84.

| Clips | Readings | Flagged low | Word error when low | Word error otherwise |
| --- | ---: | ---: | ---: | ---: |
| Personal calibration | 24 | 5 (21%) | 77% | 17% |
| WildVSR | 149 | 51 (34%) | 71% | 31% |
| SoniSpeech | 71 | 53 (75%) | 82% | 35% |

The threshold is absolute, so the prompt appears more often when the reader struggles.

[corrections.py](corrections.py) stores each corrected span with a compact summary of its visual features in `~/Library/Application Support/LipSync/Corrections.json`, readable only by the user. Each entry also keeps up to 12 words on either side of the span from the sentence it was last corrected in. That text is for display only and has no effect on matching. It leaves out words dropped where overlapping windows were joined. `--corrections PATH` selects another file. No images are stored. On a learning read the memory proposes rewrites of the likely winner. `Plain.score` gives each rewrite a real FLARE score by forced decoding, the memory adds a bounded bonus to matching phrases, and Qwen reranks them with the beam. If the memory fails, the worker returns the ordinary reading.

The Mac sends feedback as `{"feedback": "correct", "readings": [ids], "bytes": N}` followed by N bytes of UTF-8, or `"confirm"` with no bytes. Up to eight ids describe one multi-window phrase, and each id can be answered once. For overlapping windows, `"kept": [[start, end], ...]` gives the word range each window contributed. The worker splits the correction over those words and restores the dropped edges, so each window's text still covers all of its frames. `{"memory": "list"}`, `{"memory": "remove", "id": ...}` and `{"memory": "clear"}` manage the store. List rows include `before`, `after`, `cut_before` and `cut_after` for that sentence. Entries saved without one return only their neighboring words. A list reply holds at most 12 KB. When more entries remain it includes `next`, which the client sends back as `"offset"` to get the following page. With no reader loaded, the Mac starts `runner.py --memory-only`, which answers only these three commands and loads no models.

## Existing evaluation clips

Replay an existing consented manifest to print aggregate word error, exact matches and final processing times. Times include the motion check and exclude capture, USB, setup and UI. Only the scorer reads the reference phrases.

```sh
uv run --project Engine --frozen --offline Engine/evaluate.py score Engine/runs/precision-01/mouthed.jsonl
```

In one replay of 40 silently mouthed phrases, this reader made 104 edits across 204 words with 9 exact phrases. The prior two-pass Qwen2.5 reader made 106 edits with 10 exact. The first 20 clips informed the reranking settings. The remaining 20 went from 58 edits to 53. The difference is inconclusive and there were no idle controls.

### Long readings

Word error on the full pipeline. The silent set joins the 40 mouthed phrases above into 24 streams of about 23 s, using six shuffled orders (1,224 words, 204 distinct). LRS3 streams join consecutive voiced clips. WildVSR clips are natural 10–16 s passages cut once in the middle. Public clips have lips only and skip the motion check.

| Method | Silent | LRS3 (637 words) |
| --- | ---: | ---: |
| Hard cuts every 7 s (previous) | 63.4% | 27.0% |
| Hard cuts every 10 s | 58.3% | 26.8% |
| Hard cuts every 15 s | 55.1% | 32.5% |
| 8 s windows, 2 s overlap | 58.4% | 24.5% |
| 10 s windows, 2 s overlap | 57.6% | 23.9% |
| 12 s windows, overlap, word matching only | 55.4% | 25.3% |
| 12 s windows, overlap, word times only | 54.8% | 25.6% |
| **12 s windows, overlap, times and matching** | **53.9%** | **25.6%** |

The change from the previous method is −9.5 points on silent speech (95% interval −14.0 to −4.9, optimistic because phrases repeat) and −1.4 on LRS3 (−5.8 to +3.7). On 28 WildVSR clips (963 words) a hard cut scored 37.3%, the joined overlap 32.5% and the uncut clip 24.8%. Giving Qwen the preceding 20 words changed error by −0.1 points (−0.4 to +0.3), so each window is still scored alone. No continuous silent recordings were available. On an M3 Max a 12 s window took about 0.9 s, under a tenth of the 10 s between windows.

### Learned corrections

`evaluate_corrections.py` teaches a temporary memory from some clips and scores the rest with and without it. It never opens the user's store. Without `--held-out` it rotates through folds. `--replay` also rereads each clip after its own correction, `--only-low` learns only from flagged readings, and `--confidence-only` checks the threshold. It also accepts a `manifest.json` list of `id` and `reference` beside raw `<id>.gray` mouth crops.

```sh
uv run --project Engine --frozen --offline Engine/evaluate_corrections.py Engine/runs/precision-01/mouthed.jsonl --replay
```

On mouth-only clips, rereading 74 clips after their own correction cut word errors from 463 to 89, with 54 exact. When the footage around a real misreading was joined to part of another clip, the corrected words won in 15 of 20 cases where the same misreading recurred and in 32 of 82 overall. With those corrections loaded, 217 other clips went from 1460 to 1456 errors. These settings were tuned on the same clips. Held-out folds of unrelated sentences were about neutral (1826 to 1823 errors), as expected when few misreadings repeat. On 60 CREMA-D clips, where different actors repeat twelve sentences, held-out errors fell from 28 to 24. Each proposed rewrite adds one Qwen score to a reading.

### Legacy comparisons

The older [decoder.py](decoder.py) and FLARE-LLM adapter are retained for offline research. The legacy scripts below require separately installed Qwen2.5 weights. Only use `prepare.py --bits 4` or `--bits 8` to reproduce those studies. The live reader never loads them. The paired comparison requires both precisions.

```sh
uv run --project Engine --frozen Engine/compare_study.py Engine/runs/pilot/manifest.jsonl
uv run --project Engine --frozen Engine/evaluate.py score Engine/runs/pilot/manifest.jsonl --precision 4
```

Use `paired_stats.py` for paired phrase bootstrap intervals. Use `ablate.py` for development comparisons on a range of speech rows. The indices start at zero and the stop index is exclusive. Keep a separate set of phrases for checking the chosen method.

```sh
uv run --project Engine --frozen Engine/paired_stats.py Engine/runs/pilot/manifest.jsonl
uv run --project Engine --frozen Engine/ablate.py Engine/runs/pilot/manifest.jsonl --stop 20 base refine geometry:face_mid registration:fused_both fuse joint:rgb:0.5
```

## Checks

```sh
uv run --project Engine --frozen python -m pytest -q Engine
swift test
swift test -c release
sh Tools/test-phone-loopback.sh
xcrun swiftc -swift-version 6 Shared/FaceFrame.swift Shared/ReadingWire.swift Shared/PairingStore.swift Mac/ReadingSession.swift Mac/WindowJoiner.swift Mac/SelfImprovement.swift Tools/TestPairingStore.swift Tools/ReadingSessionCheck.swift -o .build/reading-check
.build/reading-check
xcrun swiftc -swift-version 6 Shared/ReadingWire.swift Mac/SelfImprovement.swift Mac/ReaderProcess.swift Tools/ReaderProcessCheck.swift -o .build/reader-process-check
.build/reader-process-check
sh Tools/test-self-improvement.sh
```

To teach the running reader through the same pipe, give this check a `manifest.json` of mouth crops. It uses a temporary store and prints only counts unless you add `--show`.

```sh
xcrun swiftc -swift-version 6 Shared/ReadingWire.swift Mac/SelfImprovement.swift Mac/ReaderProcess.swift Tools/ReaderLearningLiveCheck.swift -o .build/reader-learning-live
.build/reader-learning-live path/to/manifest.json
```

Some model comparisons require local weights. Inference tests need access to Metal. The loopback and recording tests use synthetic samples. See the [initial measurements](../docs/research/flare-mlx.md) for the limits of the available evidence.
