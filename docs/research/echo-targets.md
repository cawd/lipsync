# SoniSpeech ultrasonic motion targets

This experiment asks whether a camera encoder can learn better mouth motion from an extra training signal. Only the training loss sees the ultrasonic targets. The deployed reader would still use only video. The preparation step does not fit a speech model or establish an accuracy gain.

## Scope and provenance

Ruidong Zhang, Jiacheng Liu, François Guimbretière and Cheng Zhang released [SoniSpeech at Cornell](https://doi.org/10.7298/xjjr-9m85) in 2026. See the [release README](https://ecommons.cornell.edu/server/api/core/bitstreams/2a42bd4c-dfc8-4326-88a5-a2242052d8b1/content) and [paper](https://arxiv.org/abs/2608.00803). The release including its processing code is **CC BY-NC 4.0**. Keep the generated SOURCE.txt with the derivatives and use them only for noncommercial research. The paper's ultrasonic recognition result cannot be attributed to a camera-only reader.

The [preparer](../../server/prime/echo_targets.py) accepts only the pinned [conversation study](../../server/prime/conversation_pack.py) plan and previously prepared training images. It checks their original SHA-256 fingerprints, references, clip order, frame counts and bytes. The first 21 planned sessions have 303 eligible cues. Two lost tracking, and one surplus successful cue falls outside the original 300. Those same 300 clips contain 2,461 words and 25,104 frames, ranging from 44 to 136 frames each. This is a single speaker. No public evaluation clips, other speakers, personal recordings or extra 300-clip regression set enter preparation.

* The plan digest is `2ab269d3865a677117ea1862f0b9a03e00f80138fcfc779e2e2c2e0f35f38b8e`.
* The ordered conversation dataset digest is `f38180cd91425693921f622aea17382bd715d5d828e1f00c45e9bae70b1bcb47`.
* The crop inventory digest is `f64235d3aadc49503ccca95c9da7c7675c9c9b664c868adb615487312dc83f4a`.
* The [archive index reader](../../server/prime/session_reserve.py) supplies the ZIP64 offsets and pinned digest of the nine 24,576-byte archive tails. Only the 21 matching `SoniSpeech_silent_train/session_NNN/audio.wav` members are read. All occur before session 141, where the release notes start listing duplicated receiver channels. The program also rejects identical channel data.
* The reference algorithm and transmitters are in [Cornell archive 01](https://ecommons.cornell.edu/server/api/core/bitstreams/9b5499c0-a6a3-45a4-b430-336651db7f84/content) under `echo_profiles/`. The verified SHA-256 of `echo_profiles.py` is `2e01f33305961f71fe53715b8d64cc0d94e8e09081fd6f268d45ca1a7f83c675` and that of `filters.py` is `5eca92a53e6ab5c234ab3d338f803337912ec91d41169ffc7dd6f1903e6aa901`. The new implementation does not execute downloaded programs. It checks the two original transmitter WAVs against the hashes in the script.

## Running the experiment

Use a disposable public worker with Python 3.11+, NumPy and SciPy. For a flat worker, include `echo_targets.py`, `conversation_pack.py`, `conversation_crop.py`, `session_reserve.py`, `curve_pack.py`, `speaker_split.py` and copies of `scripts/crop_replication.py` and `scripts/soni_scale.py` in its `prime/` directory. Those last two supply imported constants. No tracker, GPU or speech weights are needed. In the full checkout, run from `server/` with the scripts in their original locations.

Start with `plan.json` and the verified `conversation/` training directory extracted from `conversation.tar`. The commands accept `--plan`, `--conversation` and `--output` for different paths.

```sh
export OPENBLAS_NUM_THREADS=1 OMP_NUM_THREADS=1 MKL_NUM_THREADS=1
python -Bu prime/echo_targets.py --public-data-only inspect
python -Bu prime/echo_targets.py --public-data-only prepare
# Record receipt_sha256 from the final JSON in the experiment log.
python -Bu prime/echo_targets.py --public-data-only verify --receipt-sha256 "$RECEIPT_SHA256"
```

Only `prepare` uses the network. The expected response payload totals **2,589,365,771 bytes**, below the hard 2.60 GB cap per invocation. That includes 2,589,109,424 WAV bytes. The program reads one session at a time in at most 96 MiB HTTPS ranges, checks exact response bounds and verifies the stored member header, CRC32 and stereo PCM format. No raw WAV is written to disk. Allow roughly 3 GB of RAM and 5–12 minutes at 10–30 MB/s as a planning estimate. CPU speed and network stalls affect elapsed time. A failure leaves no published partial target directory. Repeating preparation incurs another transfer.

The program creates `echo-targets/` once. Each training ID has one contiguous little-endian float32 NumPy file of shape `[frames, 32]`. All 300 target arrays together contain about 3.2 MB before headers. The receipt binds their hashes to the ordered crop hashes and presentation times. It also records WAV digests, CRCs, per-session phase, versions, retained variance and diagnostics. Pin the receipt digest independently. A changed receipt must be treated as a different run, since floating-point details can vary by platform.

```python
from prime.echo_targets import load_targets
targets = load_targets("echo-targets", "conversation", "plan.json", receipt_sha256)
# targets[training_id] is [T, 32] in the original clip's unpadded order.
```

The loader runs offline, verifies the image pack, and rejects a wrong receipt digest, extra files, changed rows, malformed shapes or nonfinite values. Use the same time-index mapping as the video whenever training changes duration, and mask all padded positions. Remove the auxiliary prediction head at inference. Compare the original training schedule and data against an otherwise matched run with this additional loss. A time-shuffled auxiliary control can test whether alignment matters.

## Extraction and alignment

1. Normalize 100 kHz signed 16-bit stereo PCM and apply the published causal fifth-order Butterworth bandpasses at 17.5–28.5 and 28.5–39.5 kHz. Combine full-session absolute correlations over both transmitters and receivers to estimate one common 500-sample phase. This is a within-period chirp alignment, independent of the camera alignment.
2. At that phase, calculate the nonnegative lags of each 500-sample **linear** correlation. The FFT uses zero padding to prevent wraparound. Only periods completely inside each selected cue contribute. Take consecutive differences of correlation magnitudes, then pool the absolute change. This removes constant reflections and retains activity regardless of direction. The motion target is an experimental derivative of the published differential profiles.
3. Reproduce the [crop timeline](../../server/prime/conversation_crop.py) from the cue start and source frame count. Each 25 Hz slot inherits the original 30 Hz image timestamp the cropper selected. A 200 Hz difference is timed at the boundary of its two periods. Average within a 40 ms window centered on the selected timestamp, truncated to the cue. Keep lag indices 220 through 379 around the phase-centered direct path, grouping four adjacent lags. Four paths give 160 input features per video frame.
4. Divide each path by its session median activity, apply `log1p`, then subtract each feature's session median to suppress channel gain and fixed backgrounds. Compute a single covariance over all 25,104 training rows. Keep the top 32 principal components, fix the sign by the largest absolute loading, whiten with an eigenvalue floor of 1% of the largest eigenvalue and clip to ±6.

## Checks before training

Review `alignment` and each `sources[].alignment` in the receipt. The camera activity is the average of adjacent absolute mouth-region pixel changes per elapsed source tick, after brightness removal. The echo activity is the mean calibrated motion before PCA. Each clip uses identical interior camera positions for all offsets. Positive offsets compare the camera with later echoes. The report contains median per-clip Pearson correlations for 0, ±1, ±2, ±5 and ±10 camera slots. Constant traces contribute zero.

Look for a positive zero-lag correlation, a positive median advantage over the mean of ±5 and ±10 slots, and more than half of clips beating this distant-offset control. Inspect individual sessions if the peak is far from zero, or if a few sessions drive the result. Weak checks warrant investigating the clocks or representation before spending training time. The diagnostics never shift the data, exclude clips or select a training recipe. Motion correlation alone cannot establish recognition quality.

The [offline tests](../../server/tests/test_echo_targets.py) compare FFT calculations with direct time-domain correlation, test timing and intentional shifts, exercise calibration and verify the receipt boundary. Run `python -B -m pytest -q tests/test_echo_targets.py` from `server/` with NumPy, SciPy and pytest. The initial local checks used only synthetic signals and the pinned public metadata.

## Result on 26 December

The verified receipt was `37c7c389b5a80a6c183deab149c563ee676fb3a2377b59cd81709afb189c6e8c`. The 32 components retained 97.49% of training variance. Median activity correlation was 0.130 at zero lag and 0.558 at +2. We therefore checked every integer offset from −10 to +10 separately in each training session. The best offsets were +1 slot for four sessions, +2 for 13, +3 for two and +4 for two. The peaks ranged from about 0.57 to 0.74. We froze these offsets before fitting any reader.

The [controlled experiment](../../server/prime/echo_study.py) compared plain video training to a block-six head predicting an echo target for frame t at t plus the session offset. Invalid edges, temporal masks and padding contribute no targets. A timing control rotated the valid targets by half a clip. First-batch gradient calibration fixed the auxiliary factor at 8.124. Each fit started from the historical mixed model and ran four passes over the same 300 silent recordings, 200 updates total. The extra head never runs during decoding. All columns show word errors with exact messages in parentheses.

| Training | Same person, 200 messages, 2,866 words | Other sessions, 300 messages, 2,426 words | TaL dev, 97 messages, 761 words |
| --- | ---: | ---: | ---: |
| Starting reader | 2,006 (2) | 1,942 (3) | 435 (5) |
| Plain | 1,102 (14) | 1,097 (41) | 475 (1) |
| Aligned targets | 1,119 (13) | 1,110 (43) | 471 (1) |
| Rotated targets | 1,127 (13) | 1,101 (43) | 472 (1) |

Aligned echoes increased the primary word error count by 17 compared with plain video. Their two extra complete messages on the second set also appeared with rotated targets. The large within-person gain came from the 300 examples and coincided with a drop on other people. We retained the study outputs and left these specialist weights out of the app.
