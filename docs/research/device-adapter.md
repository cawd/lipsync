# Training visual query and value adapters on a Mac

**Use the [local study runner](../../server/prime/private_depth.py) with PyTorch FP32 on CPU.** Cache the frozen frontend once. Compare a rank-16 projection against the same projection plus rank-4 query and value updates in all twelve Conformer blocks. Fold each result into a separate six-bit MLX reader for replay. This keeps the Mac decoder and inference graph unchanged. No installation or changes to active learning are needed for the comparison.

## Cost and numerical checks

The [synthetic probe](../../server/prime/device_adapter_bench.py) constructs Auto-AVSR with random weights. It uses generated tensors, runs no optimizer steps and reads no recordings, tokenizer, checkpoints or application state. On an M1 Pro with 32 GiB, PyTorch 2.16.0 and MLX 0.33.0, two runs gave the following ranges of median times for a single 72-frame, ten-label example. Each median covers three synchronized warm repetitions of the forward loss, backward pass and gradient clipping.

| Backend | Projection | Projection plus Q/V | 96 warm Q/V passes through the loss |
| --- | ---: | ---: | ---: |
| CPU, four threads | 227–336 ms | 234–371 ms | 22–36 s |
| MPS, fallback disabled | 95–102 ms | 98–148 ms | 9–14 s |

One additional run using the local runner's three CPU threads and one interop thread yielded 694 ms for projection and 649 ms for Q/V. That corresponds to about 109 seconds of loss and gradient work for the 42 × 4 Q/V trial. Machine load was uncontrolled. These numbers do not isolate the effect of thread count.

These estimates exclude loading, feature extraction, optimizer steps, export and decoding. Changing lengths matters. On the first sweep, three new MPS shapes took 1.95–2.60 seconds each. On a subsequent run all four shapes took 0.22–0.39 seconds. CPU took 0.23–0.37 seconds across both sweeps. For a short one-off fit, CPU avoids this startup variability. Reassess MPS on repeated fits using the actual distribution of lengths. Keep exact clip lengths because padding can change the loss.

The 250,383,410 frozen parameters occupy 955 MiB in FP32. The CPU process reached 1,376 MiB peak RSS in the larger run. MPS reported 1,843 MiB allocated by its driver after the probe. These metrics measure different things and should not be added. Loading a checkpoint or exporting a second model can use more memory. The adapters add 167,936 trainable scalars, 656 KiB in FP32 or about 2.56 MiB including gradients and both AdamW moments. Cached features for 24 clips of 72 frames take 3.38 MiB. The 25 folded matrices take 55.5 MiB in FP32.

* All 25 up factors had a nonzero gradient at initialization. All down gradients started at zero, as expected with zero up factors. No frozen parameter received a gradient. After setting synthetic nonzero up factors, all 50 gradients were active. CPU and MPS relative gradient differences in L2 norm were at most 0.000134 on four frame/label pairs, 36/9, 51/13, 72/10 and 93/14. This checks a single backward pass. A complete fit could diverge across devices.
* On synthetic pixels with nonzero factors, folding into FP32 changed CTC logits by at most 0.00000293. Mean absolute logit differences were 0.00065 for MLX FP16 versus folded Torch and 0.01587 for MLX six-bit versus MLX FP16. All 36 independently packed Q, K and V matrices matched their slices of the fused weights, scales and quantization offsets exactly. These checks establish layout compatibility. Recognition accuracy and native decoder parity still require replay.

Run from `server/` with the existing Python environment and vendored Auto-AVSR. The MLX check imports the existing Core ML export module. Its dependency warned that this Torch version was untested. The in-memory check passed.

```sh
.venv/bin/python -B prime/device_adapter_bench.py cpu
.venv/bin/python -B prime/device_adapter_bench.py cpu --threads 3
PYTORCH_ENABLE_MPS_FALLBACK=0 .venv/bin/python -B prime/device_adapter_bench.py mps
PYTORCH_ENABLE_MPS_FALLBACK=0 .venv/bin/python -B prime/device_adapter_bench.py parity
.venv/bin/python -B prime/device_adapter_bench.py mlx
```

## Local fit protocol

1. Pin the [stock checkpoint](../../server/prime/export_tuned.py) by its full SHA-256. For the mixed experiment, also verify [PUBLIC_PRIOR](../../server/prime/pooled_study.py), then use `load_updates` and `apply_updates` on the clean stock model. Record both hashes and the chosen parent. Reuse that exact parent independently for both arms. The projection hash alone cannot identify an encoder.
2. Freeze the split before feature extraction. [train.split](../../server/train.py) reserves every fourth calibration slot, leaving 18 of 24. The local runner supports fixed sets of 18, 28, 32 or 42 clips. The public 24-example protocol is a timing reference. Use the same approved set and order for both local arms. Exclude duplicate recordings and normalized labels or token sequences shared with reserved or later-session checks. Keep the checks separate and use only whole utterances.
3. Load `Recognizer(training=True)` against the verified stock file. Keep `video.eval().requires_grad_(False)`. Use [features and labels](../../server/avsr.py) once per training example, caching `(features.squeeze(0), labels)` with shapes `[T,512]` and `[U]`. Require finite features, nonempty labels and enough frames for CTC including consecutive repeats. Use `no_grad` for frontend extraction. Inference-mode tensors can fail when autograd needs to save the input for a factor gradient.
4. Match the [speaker-depth attention arm](../../server/prime/speaker_depth.py) through the [device-aware fit loop](../../server/prime/personal_study.py). The local runner supplies the cached rows directly. The public worker's input helper still assumes CUDA. Seed Torch and Python shuffle separately with 42 for each arm. Initialize the projection first, then Q and V in block order. Use rank 16 at 0.00125 for projection, rank 4 at 0.00025 for each Q and V. Use no delta scaling or augmentation. Shuffle the same index list in place on each of four passes. Process one clip at a time, 96 updates for 24 clips.
5. Add each adapter through a scoped forward hook. Compute [finetune.joint_loss](../../server/prime/finetune.py) on one pair at a time. The frozen encoder and decoder must propagate gradients to the factors through the 0.9 attention and 0.1 CTC terms. Keep autograd enabled from projection through loss. Zero gradients each step, backpropagate, clip all factors together to norm 1 with nonfinite checks, then update only the factors. Remove every hook even on failure. Score the fixed fourth pass only.

The current [Mac trainer](../../server/train.py) uses a rank-8 projection. Its adapter file, [projection writer](../../server/mac_adapter.py), cached error counts and [native gate](../../server/native_gate.py) cannot represent the Q/V trial. Keep these outputs separate. An MLX training port would also need a differentiable teacher-forced decoder and equivalent CTC loss. The existing [MLX reader](../../server/benchmark_quantization.py) returns inference logits and memory as NumPy arrays. Retaining PyTorch for the fit avoids a second implementation of the objective.

## Export and gate

Fold each matrix in FP32 as `base_weight + up @ down`. Check all expected keys, shapes and finite values. The local runner starts from stock and exports the 25 replacements for the Q/V arm. A future mixed packet passed to [export_tuned](../../server/prime/export_tuned.py) must contain the full verified public replacements overlaid with the 25 private matrices, since the exporter starts from stock. Use `base_sha256` and `weights` in that packet. Alternatively, apply the public packet and then the private replacements to a fresh CPU model in memory. [LipReader](../../server/export_coreml.py) consumes the relative position layers during conversion. Give each export a fresh model.

Use [visual_weights](../../server/export_mlx.py) followed by [six-bit export](../../server/benchmark_quantization.py). The projection stays FP16. Q, K and V are concatenated in that order and packed in affine groups of 64 input channels. [MLXReader](../../LipSyncApp/Decoding/MLXReader.swift) accepts this layout directly. Keep weights local in a new owner-only directory. Record full reader digests with aggregate results. Clear intermediate artifacts when the comparison is complete.

For a native comparison use the isolated copy and dummy-label approach in [replay_tuned](../../server/prime/replay_tuned.py). Leave `LIPSYNC_STUDY_PROJECTION` and `LIPSYNC_STUDY_READER` unset so each staged reader supplies its own weights. Compare the parent, projection-only control, Q/V candidate and existing active reader on identical held clips. Keep width six and identical policy settings. Report raw top-one word errors, exact phrases, changed wins and losses, and latency. Score cleanup separately. A proposed gate is strictly fewer raw errors than each comparator with no loss in exact matches, followed by replication on different-session clips. Keep a tie or failed comparison out of deployment. Reused holds are regression checks.

For eventual deployment, [Quick and Research](../../LipSyncMac/ResearchReader.swift) are digest-pinned. A newly trained reader would need a separate verified loading path. A smaller future option is a digest-bound patch containing the FP16 projection and the packed Q and V rows, scales and offsets, about 11.72 MiB before metadata. Generate these rows from the folded FP32 parent and match the full export byte for byte before use. Avoid dequantizing and requantizing the old reader. The existing full export is sufficient for this experiment.
