# Lip reading on the Mac from an iPhone

December 30, 2026 · English · Genuinely silent mouthing · Earlier research

**Current implementation** uses [FLARE-LLM Large on MLX](../../Engine/README.md) with paired face and lip crops. The research below predates that choice.

**Use the mesh to find and stabilize the mouth. Let the existing Mac reader decode real mouth images.** The first experience should be simple. Hold a shortcut, mouth a short message, release and see an editable draft with up to two alternatives. Keep the microphone off. If tracking fails, offer a retry.

The smallest useful experiment needs **no new model training and no live USB changes**. The reference already contains a video cropper and a Mac command that prints candidate sentences. Try that pair on new silent iPhone clips before integrating the stream.

## Can the updated mesh go straight into a reader?

The new [Mac measurements](../../Shared/FaceMeasurements.swift#L24) expose lip opening, width, inner corners, expression scores, tongue contour, tooth-edge estimates and tracking quality. [`--measurements --include-mesh`](../../README.md#L42) adds the surfaces. This is enough to study motion now. The [exporter](../../Shared/MeasurementStream.swift#L36) can skip intermediate frames, and the [wire format](../../Shared/FaceWire.swift#L27) still carries no camera pixels.

**Detection answers “where are the lips?” Recognition answers “what words did they form?”** The phone already locates the lips. Adding [MediaPipe Face Landmarker](https://huggingface.co/litert-community/MediaPipe-FaceLandmarker) would supply another set of points and expressions. A format conversion can change coordinate systems or vertex order. It cannot recover the original appearance of teeth, lip boundaries and the inside of the mouth from a fitted surface. Rendering the mesh as an 88 × 88 image would satisfy the dimensions while changing what the reader sees.

I found research on landmark-only sentence recognition, but no downloadable English reader validated on this 1,220-vertex ARKit stream. Two direct comparisons explain why I would keep the pixels. Lower word error rate (WER) is better.

| Study and benchmark | Points alone | Video alone | Video plus points |
| --- | ---: | ---: | ---: |
| [SyncVSR, Table 4](https://arxiv.org/pdf/2406.12233#page=4), LRS2 | 74.6% | 30.7% | — |
| [PV-ASR v2, Table 1](https://arxiv.org/pdf/2507.18863v2#page=3), LRS2 | 72.2% | 17.1% | 16.0% |
| Same PV-ASR study, LRS3 | 66.4% | 17.3% | 20.3% |

These experiments used MediaPipe landmarks and videos of people speaking aloud. PV-ASR used 117 points around the lips and jaw. Adding them helped on one benchmark and hurt on another. [Watch Your Mouth](https://www.hilab.dev/research/WatchYourMouth/WatchYourMouth.pdf#page=7) achieved 8.06% within-person WER from iPhone depth, but used raw point clouds and templated sentences with five choices per position. None of these scores estimates accuracy for silent messages on this phone.

That distinction matters even for the same person. In the [reference’s paired study](../../Reference/docs/research/crop-replication.md#L49) the reader saw only video of the same speaker saying the same 60 sentences. It made 333 word errors when they spoke aloud and 682 when they mouthed them silently, over 910 words in each condition.

## What to reuse, in order

1. **Test the reference unchanged.** The [offline crop tool](../../Reference/scripts/crop-evaluation.sh) accepts local video, reads the video track only and writes a [headerless `.gray` file plus tracking metrics](../../Reference/scripts/crop-evaluation.swift#L116). The [Mac replay path](../../Reference/LipSyncMac/ReaderStudy.swift#L433) already reads that format. Start with the [private Mac package](../../Reference/docs/MODELS.md#L19) in an isolated reference build. Its weights are absent from this checkout. The 348 MB download includes an earlier personalized projection. The roughly 705 MB combined recovery adds Personal and Quick. Compare them separately.
2. **Use the mesh for alignment on the phone.** [FaceFusion](../../Shared/FaceFusion.swift#L50) has the camera image, face transform and sensor projection together. Project stable eye and outer-mouth anchors onto the same frame. Use [Vision’s outer lips](../../Shared/FaceLandmarks.swift#L276) to check alignment. The new [inner corners](../../Shared/FaceMeasurements.swift#L59) are moving extrema and cannot substitute directly for outer landmarks. Reuse the [reference six-point fit and sampler](../../Reference/LipSyncApp/Capture/MouthCropper.swift#L160). Stabilize head motion while preserving lip opening and rounding. Keep closed-lip frames even when [`mouthOccluded`](../../Shared/FaceFusion.swift#L43) is set.
3. **Send only the small crop for recognition.** Use upright, unmirrored, full-range grayscale at 25 Hz, sampled by phone timestamp. Each [clip](../../Reference/LipSyncApp/Decoding/LipDecoder.swift#L3) contains 5–375 frames of 88 × 88 bytes. That adds about **194 KB/s** before headers. The [native encoder](../../Reference/LipSyncApp/Decoding/MLXReader.swift#L40) normalizes the bytes internally. Keep crop order and report gaps before the [preview queue](../../Phone/PhoneStream.swift#L121) drops frames. End a take on tracking loss or generation change. Require explicit consent and a verified Mac before sending crops, since [current privacy text](../../Phone/CaptureApp.swift#L156) excludes image transfer.

**The existing replay interface.** For a clip named `0.gray`, the benchmark directory also needs `manifest.json` containing `[{"id":"0","reference":"hidden"}]`. The [reference evaluator](../../Reference/server/eval5k.py#L69) sets `LIPSYNC_BENCHMARK` to that directory and `LIPSYNC_PRINT_BEAMS=1`, then launches the reference executable with `--study-reader`. Its output array contains the ID, cleaned text, then raw candidates. Score the first raw candidate against a separately held transcript. Disregard the internal score against “hidden.” For live use, keep the decoder warm in the Mac app.

## December 2026 model shortlist

| Option | What is available and when to use it |
| --- | --- |
| **[Auto-AVSR](https://github.com/mpc001/auto_avsr#model-zoo) · first choice** | The reference already has Swift MLX inference, Core ML search and personal weights. Its upstream model family reads mouth pixels. [Code and weight terms differ](https://github.com/mpc001/auto_avsr#license). Keep the private build for research. |
| **[USR 2.0](https://github.com/ahaliassos/usr2#pretrained-models) · public Mac fallback** | [visual-speech-swift](https://github.com/jborkowski/visual-speech-swift#usr-20-models-and-offline-video) offers an MLX command for 25 fps mouth video at 88 × 88 or 96 × 96. Convert the fine-tuned weights and supply a video file. Its greedy decoder may differ from the authors’ 17.6% LRS3 Huge result. Its [depth experiment](https://github.com/jborkowski/visual-speech-swift#fine-tune-the-lip-depth-adapter-locally) requires training and different sensors. |
| **[FLARE](https://huggingface.co/Anony94/FLARE-checkpoints) · accuracy comparison** | [Table 2](https://arxiv.org/pdf/2610.19559#page=6) reports 15.9% LRS3 for Large and 13.2% with a large language decoder using face and lip images. The latter scored 34.3% on WildVSR with lips alone. The same table lists LP-Conformer at 12.8% LRS3 with 100,000 training hours. I found no ready ARKit reader behind those numbers. |
| **[HearD](https://huggingface.co/eschmechel/auto-avsr-lrs3-vsr-int8-onnx) and [SilentWhisper 3.5](https://huggingface.co/alisharjeell/SilentWhisper3.5) · small public tests** | Both accept 88 × 88 grayscale at 25 Hz and carry noncommercial restrictions. The [reference already tested both](../../Reference/docs/research/overnight.md#L39). On 761 silent TaL words they made 575 adapted and 566 errors respectively, versus 435 for the prior mixed reader. Decoding methods differed. |

The strongest reason to stay with the existing reader comes from [the archived full-face trial](../../Reference/models/results/training.html#L606). On 200 silent clips after 300 + 24 fitting examples, Auto-AVSR got 12 sentences exactly right, FLARE lips alone got 9 and FLARE face plus lips got 9. This was one speaker with differing training recipes. A larger model alone offers little assurance of cleaner silent text.

## The decision test

Use 20 new, naturally mouthed short messages on each of two days. Include names, numbers and negations. Add ten separate repeats of confirmed phrases and ten non-speech holds such as smiles and swallows. Keep new prompts out of training and phrase memory. Type the intended words before viewing predictions.

First use the offline clips to judge the reader. Only a subsequent iPhone capture can test mesh alignment. Produce both crops from the **same camera frames** and compare them with a frozen reader. Use the mesh for every selected frame because [Vision updates at most 15 times a second](../../Shared/FaceLandmarks.swift#L71). Count exact messages, WER including rejected attempts, unwanted text during non-speech and release-to-draft time. The [previous alignment study](../../Reference/docs/research/crop-replication.md#L19) reduced silent WER from 73.8% to 68.3% but still got only 1/120 messages exactly right. The [personal replay](../../Reference/docs/STATUS.md#L26) got 9/17 on frequently inspected examples. Neither tells us how this new setup performs.

Keep mesh guidance if it improves unseen messages or tracking across both days without increasing false drafts. If only repeats work reliably, start with [confirmed phrase recall](../../Reference/docs/research/reader-progress.md#L9). If images must stay on the phone, the smallest mesh-only experiment is timed matching of a few enrolled phrases using the new measurements, with a “no match” outcome. That would cover a limited vocabulary.

*Verification* — I reviewed the current Swift sources and archived results and successfully type-checked the offline crop extractor on this Mac. I did not download weights, run recognition, train a model or change app code.
