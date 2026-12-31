# Silent and spoken dictation from iPhone to Mac

Earlier design, retained for future reference. The [current plan](local-dictation.md) focuses on lip reading alone.

Research recommendation · December 30, 2026 · English · One person using a USB-connected iPhone

**Build one dictation session with two independent ways to read words.** Use the iPhone microphone for spoken words and a small, stabilized image of the mouth for silent words. Keep both recognizers on the Mac. Use the new mesh to steady the image, detect intentional articulation and tell the reader when its view is poor. Test whether the mesh adds information about the words themselves once those pieces work.

Put a **Lip · Voice · Auto** selector beside the Mac transcript. Start with Apple’s on-device **SpeechTranscriber** for speech and the reference **Auto-AVSR** reader for lips. Compare the latter with and without the saved personal weights. The first useful release should offer continuous spoken dictation, editable silent drafts and quick recall of phrases the user has corrected. **Unrestricted silent dictation still needs review.** I found no released English sentence reader validated on this app’s fitted mesh alone.

**First milestone** — Show a sentence in a Mac window while the user turns away mid-speech. Then show a silent phrase from a real iPhone mouth crop with the microphone off. Combine the two in one session only after each works alone. Save automatic typing and model training for later.

[Experience](#what-it-should-feel-like) · [Prior results](#what-the-earlier-experiments-tell-us) · [Model choices](#which-models-to-put-on-this-mac) · [Data flow](#capture-and-routing-design) · [Evaluation](#first-experiment-and-release-criteria)

This is a source and evidence review. The current workspace contains the new viewer and the [archived prototype](../../Reference/docs/STATUS.md) from `6e01ccb`. The Mac reports an M3 Max, 48 GB unified memory and macOS 27.2.1. No model was installed, run or trained for this review. All measured results below come from earlier experiments or linked publications.

## What it should feel like

Use one three-way segmented control in the Mac dictation panel, in this order. Mirror the selected mode and sensor status on the phone. Keep Start/Stop separate so selecting a mode while idle never starts capture.

| Selected mode | iPhone sensors for dictation | Behavior |
| --- | --- | --- |
| **Lip** | Front camera and available depth. Microphone off. | Read visible articulation only. If the face disappears, pause and keep the draft. Never open the microphone as a fallback. |
| **Voice** | Selected microphone. Camera and face tracking off. | Start and continue dictation out of view. Camera permission and a face lock are unnecessary. |
| **Auto** | Camera and microphone while armed, with permission. | Choose the source for each phrase. Show a small **Using Lip**, **Using Voice** or **Waiting** indicator while the selector stays on Auto. |

I recommend starting in Lip on first use to preserve the current microphone-off expectation. Remember the last explicit choice for the next session. If a source is unavailable, show which one and offer the working mode. Never enable another sensor without permission.

**Changing the selector mid-sentence** should keep the document and draft in place. At the tap, stop any newly disabled sensor immediately and discard its unprocessed buffer. Preserve the visible unfinished words for review. Start the next segment with a fresh ID and ignore late results from the old one. Leave any sensor common to both modes running. Switching modes never submits text. A keyboard shortcut should change modes without stealing focus from the destination field.

**An Auto session.** Focus a text field and tap a shortcut once. Mouth *I can meet*, pause, then say *after lunch* while turning away. Return to view and mouth *on Friday*. The Mac should show one editable draft, *I can meet after lunch on Friday.* One more tap finishes the session. A hold shortcut can still serve short messages. A tap-to-start option lets the user walk away from the keyboard.

| What happens in Auto | What the Mac should do |
| --- | --- |
| Clear speech, with or without a face | Show live microphone text immediately. Keep the audio session and its history intact through face loss and return. |
| Clear articulation, useful camera view, no matching voice | Show a lip-reading draft. Offer alternatives when the words are uncertain. |
| Quiet speech or whisper with a visible mouth | Keep the audio candidate. Check agreement with the visible motion. Offer conflicting readings for review. |
| TV, another speaker, chewing, smiling or a swallow | Withhold ambiguous text. Voice detection alone cannot identify the speaker. |
| Face lost while mouthing | Preserve the last supported draft, mark the gap and ask for a repeat. Resume on a fresh track. |
| Neither source usable | Show which signal is missing. Leave the document untouched. |

In Auto, continuing an ongoing utterance as the face leaves view is easier to trust than a new voice starting off camera. Allow either to produce a draft, but review uncertain starts. A headset carried by the speaker is the best practical option to test for walking across a noisy room. A fixed phone still needs to hear the speaker. This design assumes the phone stays connected and its app remains in the foreground.

## What the new build and reference actually supply

| Existing component | Decision |
| --- | --- |
| [Phone capture](../../Phone/FaceCapture.swift#L84) and [face fitting](../../Shared/FaceFusion.swift#L28) see the original color buffer, camera geometry, optional depth and tracked face. Capture prefers 60 Hz and disables audio. | Extract the mouth image here, before mirroring, rendering or dropping frames. Keep the current viewer available on its own. |
| [FaceFrame](../../Shared/FaceFrame.swift#L4) and [LSF1](../../Shared/FaceWire.swift#L27) send time, tracking, pose, fitted vertices, coefficients and diagnostics. The Mac gets neither camera pixels nor sound. | A rendered wireframe cannot recover tooth edges, shading or visible tongue texture. The reference recognizer needs those real image sequences. |
| [OroSense](../../Shared/TipFit.swift#L15) searches near frontal tongue extension. [OralFit](../../Shared/OralFit.swift#L39) estimates a visible contour. The [tongue surface](../../Shared/TongueMesh.swift#L3) fills in modeled geometry. | Use only supported observations with freshness and visibility flags. Hidden tongue position and palate contact remain unknown. The rendered 365 vertices are derived from far fewer observations. |
| The [reference Mac session](../../Reference/LipSyncMac/Session.swift#L140) showed replaceable drafts, decoded the finished clip and could insert into the focused app. Its [MLX visual encoder](../../Reference/LipSyncApp/Decoding/MLXReader.swift#L40) worked with a Core ML attention decoder. | Reuse this behavior and compare the readers on the new phone feed. The current Xcode targets exclude the reference. |
| The old server’s [“Whisper” option](../../Reference/server/avsr.py#L91) used audio to rerank up to three visual guesses. Its [timeline](../../Reference/LipSyncApp/Timeline/FrameTimeline.swift#L43) required valid video and trimmed audio to match. | It could never produce a sentence missing from the visual list or follow a speaker out of view. Give the microphone a complete speech recognizer and an independent timeline. |

## What the earlier experiments tell us

Word error rate (WER) counts substituted, inserted and deleted words divided by the number of reference words. Lower is better. Exact messages matter because a single incorrect word can change an instruction.

| Historical test | Result | Consequence |
| --- | --- | --- |
| [17 repeatedly inspected personal Mac clips](../../Reference/docs/STATUS.md#L26) | Personal got **9/17** exact at 26.9% WER. Quick got **7/17** at 31.9%. Personal made 15 edits in 40 words on the five later messages. | Compare both. These familiar clips cannot predict results on new iPhone sentences. |
| [Genuinely silent public clips](../../Reference/docs/research/paired-5000.md#L11), [raw personal projection scores](../../Reference/models/results/paired-5000.json#L33) | SoniSpeech had 7,100 edits in 9,665 words, **73.5% WER**, 6/650 exact. TaL had 13,670 in 16,825, **81.2%**, 12/1,503 exact. | Different cameras and speakers expose transfer problems. Evaluate on the intended speaker and device. |
| [Saved phrases on repeated phone prompts](../../Reference/docs/research/reader-progress.md#L9) | With the complete library, exact messages rose from **41 to 136 of 309**. With a partial library, 25/74 known repeats were recovered automatically and 13 more offered. | Make “Save & learn” useful immediately. Keep new sentences and repeats separate in the scorecard. |
| [Non-speech controls](../../Reference/docs/research/reader-progress.md#L51) | Both readers still returned unwanted text on **9/12** whole swallows from other people after the quiet-motion check. | Require an armed session and allow the reader to return no text. Make this an early test of the mesh. |
| [Constrained language selection](../../Reference/docs/research/reader-progress.md#L116) | On the archived personal projection it changed 38,581 word errors to 38,579 over 75,114 words. | Keep punctuation and bounded selection. A fluent rewrite can hide an unsupported word. |

One result changes the choice of model. The [early review](../../Reference/docs/research/reader-frontier.md#L5) proposed testing FLARE with the full face. The [later dashboard](../../Reference/models/results/training.html#L606) contains that experiment. On **the same 200 silent SoniSpeech clips**, after 300 + 24 fitting examples, FLARE made 1,269 errors with lips alone and 1,212 with face and lips. Auto-AVSR made 1,176 errors in the same 2,866 words. The exact counts were 9, 9 and 12. Training methods differed and this was one speaker. That modest gain within FLARE gives little reason to stream a full face by default.

### What outside research adds

- **Mouthing changes the signal.** [LRS3](https://arxiv.org/abs/1809.00496) uses voiced TED talks. Removing sound at evaluation leaves the articulation unchanged. In a [ten-phrase study](https://www.isca-archive.org/interspeech_2023/kashiwagi23_interspeech.pdf#page=4), normal-only training gave 11.58% WER on normal speech and 22.55% on silent speech. Adding genuinely silent training examples reduced silent WER to 12.91%. The small vocabulary limits what those figures predict.
- **Depth deserves a controlled test.** [Watch Your Mouth, CHI 2024](https://www.hilab.dev/research/WatchYourMouth/WatchYourMouth.pdf#page=7) used iPhone TrueDepth point clouds, ten participants and templated sentences with five choices per word position. Within-person WER was 8.06% for depth and 13.02% for video. The [research implementation](https://github.com/hilab-open-source/WatchYourMouth) uses a different input and CUDA tooling. The present stream contains a fitted surface. [LipFormer](https://arxiv.org/abs/2302.02141) offers a precedent for learning from images and landmarks together.
- **Adding video can hurt clear speech.** [AVSRBench](https://arxiv.org/abs/2609.10366) found that gains varied by sound conditions and speaking style. [Chang et al.](https://arxiv.org/abs/2312.10088) tested missing video explicitly. Require a direct audio-only comparison during every walk-away test.

## Which models to put on this Mac

| Priority | Candidate and evidence | Decision |
| --- | --- | --- |
| First spoken baseline | [Apple SpeechAnalyzer and SpeechTranscriber](https://developer.apple.com/videos/play/wwdc2025/277/) accept audio buffers and produce revisable and final text with [timing and confidence](https://developer.apple.com/documentation/speech/speechtranscriber/resultattributeoption). | Native Swift, local inference and minimal integration on this Mac. Check hardware, locale and [installed assets](https://developer.apple.com/documentation/speech/assetinventory) before enabling Auto. Requires macOS 26+ while the project supports 15+. |
| First open-weight audio comparison | [FluidAudio](https://github.com/FluidInference/FluidAudio) with [Nemotron Speech Streaming EN 0.6B Core ML](https://huggingface.co/FluidInference/nemotron-speech-streaming-en-0.6b-coreml). | Start with the [560 ms variant](https://github.com/FluidInference/FluidAudio/blob/main/Documentation/ASR/Nemotron.md). It accepts live buffers and returns partial results. Apache-2.0 SDK, [NVIDIA Open Model License](https://huggingface.co/nvidia/nemotron-speech-streaming-en-0.6b) weights. Benchmark on the same audio as Apple. |
| Additional audio candidates | [Parakeet Unified EN 0.6B Core ML](https://huggingface.co/FluidInference/parakeet-unified-en-0.6b-coreml) offers 320 and 640 ms streams and offline decoding. [WhisperKit](https://github.com/argmaxinc/argmax-oss-swift) offers [Core ML Whisper weights](https://huggingface.co/argmaxinc/whisperkit-coreml/tree/main) including large-v3 turbo. | Try Parakeet if first words arrive too slowly and WhisperKit as a second opinion on completed difficult audio. The Parakeet conversion says CC BY 4.0 while [upstream](https://huggingface.co/nvidia/parakeet-unified-en-0.6b) lists NVIDIA terms. Resolve before distribution. Chunk size alone does not predict user-perceived latency. |
| First visual baseline | [Auto-AVSR](https://github.com/mpc001/auto_avsr#model-zoo) reports 20.3% visual WER on LRS3. The [reference inventory](../../Reference/docs/MODELS.md#L36) describes its six-bit MLX Mac path and Core ML decoder. | Recover the private `mac` and `personal` groups for later tests, about 705 MB together. The checkout has hashes and reports, no ready reader weights. Compare Personal and Quick with a genuinely stock control. The bundled projection already contains earlier personalization. |
| Visual alternatives | [FLARE Large](https://huggingface.co/Anony94/FLARE-checkpoints) uses face and lip images. The [paper, Table 2](https://arxiv.org/pdf/2610.19559#page=6) reports 15.9% LRS3 WER with both views. The [INT8 Auto-AVSR ONNX export](https://huggingface.co/eschmechel/auto-avsr-lrs3-vsr-int8-onnx) supplies only an encoder and a CTC prediction head. | Keep FLARE for an opt-in dual-image study. Its face input requires camera pixels. Use ONNX only as a lightweight comparison, since it lacks the full reference search and has research-only terms. |
| Noisy spoken comparison | [USR 2.0](https://github.com/ahaliassos/usr2#pretrained-models) supports audio, visual and combined inference. The [archived comparison](../../Reference/models/results/training.html#L621) tested its visual reader. | Evaluate combined inference offline on synchronized, noisy clips only after both single-input paths work. No verified native streaming path for this app. |

Preinstall the chosen assets, verify their versions and test with the network disconnected. If a model is missing, show what needs installing and leave the other available mode usable. Keep the private reader private. [Auto-AVSR’s code and weights have distinct terms](https://github.com/mpc001/auto_avsr#license), the [reference records dataset restrictions](../../Reference/docs/MODELS.md#L93), and [OroSense has conflicting license metadata](../../README.md#L38).

## Capture and routing design

### 1. Keep speech data independent of the viewer

The [phone sender](../../Phone/PhoneStream.swift#L94) overwrites pending frames and disconnects on an incoming byte. The [Mac viewer](../../Mac/Viewer.swift#L22) keeps the newest event and drops stale arrivals. That keeps animation responsive but can lose a lip closure or part of a word. Add a separately versioned, paired USB dictation channel with start, stop, cancel and acknowledgement. Branch before both preview queues. Move control of this channel out of the [camera lifecycle](../../Phone/CaptureApp.swift#L39) so Voice can start with the camera off.

| Data | Proposed format and rate | Payload per second |
| --- | --- | ---: |
| Mouth | 88 × 88 grayscale bytes × 25 frames | 193,600 B |
| Sound when enabled | 16,000 mono samples × 2 bytes | 32,000 B |
| Both additions | Excludes headers, timing and quality metadata | **225,600 B** |
| Current vertex positions for comparison | 1,220 × 3 floats × 4 bytes × 60 frames, nominal | 878,400 B |

- **Mouth.** Sample the original luma plane by capture time every 40 ms. Use the same-frame [camera projection](../../Shared/FaceFusion.swift#L50) to orient an upright, unmirrored crop. Match the [reference](../../Reference/LipSyncApp/Capture/MouthCropper.swift#L80) outer-lip center, eye angle, eye spacing of 54.3 output pixels and full-range intensity. Keep normalization in the reader. Compare this crop to the original Vision crop on identical frames. Check both landscape directions, rotation, framing and dropped samples. [Vision updates](../../Shared/FaceLandmarks.swift#L41) alone can arrive too slowly for 25 distinct frames per second.
- **Sound.** Use an independent [AVAudioEngine input tap](https://developer.apple.com/documentation/avfaudio/avaudioengine/inputnode) on the phone, outside the face guard. Convert to mono PCM16 in short packets off the capture callback. Adapt to the recognizer’s preferred format on the Mac. [ARKit audio callbacks](https://developer.apple.com/documentation/arkit/arsessionobserver/session%28_%3Adidoutputaudiosamplebuffer%3A%29) are a useful foreground experiment but tie capture to the AR session. Test audio interruptions and route changes on a real iPhone.
- **Timing.** Give every stream a session ID, sequence number, capture time and duration. Align audio sample positions and AR frame times on a verified phone clock. Check offset and drift with visible, audible events. Keep ordered, bounded queues for audio and crops. Mark gaps, prioritize audio and discard stale preview work first. Reset visual history on a changed `fitGeneration`. Never reset healthy audio with it.
- **Consent.** The [current disclosure](../../Phone/CaptureApp.swift#L153) promises no images or audio leave the phone. Preserve that option for mesh viewing. Before dictation, update the [camera purpose text](../../LipSync.xcodeproj/project.pbxproj#L231), request microphone permission only for voice-enabled use, verify the paired Mac and show both capture indicators. Keep buffers in memory while armed. Discard them on stop or disconnect. Save an example only by explicit choice, with deletion controls. Keep raw full frames and depth maps on the phone.

### 2. Give each stretch of speech one final text result

Keep a single ordered transcript on the Mac. Each segment owns a time range, a replaceable draft and at most one final result. Run voice detection and visual activity detection independently. Test [Apple’s SpeechDetector](https://developer.apple.com/documentation/speech/speechdetector) with [result reporting enabled](https://developer.apple.com/documentation/speech/speechdetector/init%28detectionoptions%3Areportresults%3A%29) against an ungated audio baseline, especially for whispers. Keep a short rolling buffer while armed so a late decision can recover the start of a word.

1. In Auto, prefer clear speech. Keep transcribing through face loss. Use matching mouth rhythm as supporting evidence when present. If distant audio conflicts with clear silent articulation, let the user choose or switch to Lip.
2. Let sustained articulation start a visual draft without waiting for sound. The [reference preview](../../Reference/LipSyncMac/Session.swift#L153) starts after 11 frames, updates after at least six more and keeps at most 160. Cancel stale predictions and decode the complete phrase at the end. For the first pilot, try 300 ms of pre-roll and a 400–600 ms pause to close a phrase. Tune on short words and natural pauses. The [reference reader](../../Reference/LipSyncApp/Timeline/FrameTimeline.swift#L24) caps clips at 375 frames, or 15 seconds. Split long visual runs near pauses and reconcile overlap by time.
3. Switch at phrase boundaries first. For a switch during a phrase, keep the uncertain span editable, retain candidates and align by time. Never append both interpretations of the same interval. Compare confidence on held-out examples for each engine before using it to select words. Raw scores from different readers have different scales.
4. Reuse the [reference destination checks](../../Reference/LipSyncMac/TextDestination.swift#L201). Commit reviewed text once to the original, unchanged, nonsecure field. On focus change, offer Copy. Cancel discards outstanding results. Preserve names, numbers and negation. Offer only alternatives supported by a reader or an explicitly saved phrase.

### 3. Learn what the mesh adds

First use motion to measure activity and crop quality. Send a synchronized subset of the lip rim, corners, jaw and cheeks with each recognition sample, independent of preview delivery. Measure opening, width, rounding, protrusion, asymmetry and their changes over time in face coordinates relative to neutral. Compare pre-filter and [display-stabilized motion](../../Shared/FaceFusion.swift#L86). Keep ordinary lip closures. [`mouthOccluded`](../../Shared/FaceFusion.swift#L43) can mean the lips just closed, which is useful evidence for sounds like *p*, *b* and *m*. They can look alike even with excellent tracking.

For a later experiment, freeze the visual reader. Train a small temporal model on those measurements to predict speech activity and rank the visual reader’s candidate sentences. Use the [optional signal accessor](../../Shared/FaceFrame.swift#L14) to distinguish missing measurements from zeros. Include fresh depth support, observed tongue contour, tooth-edge evidence and measured tip coordinates only where available. Exclude synthetic tongue curvature and display reach. Train with some inputs deliberately missing so the reader still works when depth or tongue evidence disappears.

Compare identical takes with **crops alone → crops with motion-based segmentation → added lip and jaw features → added cheeks and expressions → added depth → added visible tongue**. Hold crop, search and training budget fixed after the segmentation comparison. Separately compare fitting with depth corrections enabled and disabled, since fitted vertices already contain depth information. Score recognition and false starts separately. If motion helps timing alone, keep that benefit. If the right words rarely appear among the candidates, reranking has a ceiling. Only then test injecting the motion features earlier, alongside the [visual encoder features](../../Reference/LipSyncApp/Decoding/MLXReader.swift#L95).

If keeping **all images on the iPhone** is essential, evaluate running the reference visual front end there and sending timed features to the Mac. That adds phone compute and the features still deserve protection. With the exact mesh-only stream available today, start with a user-trained set of short, distinct phrases and an explicit “no match” option.

## First experiment and release criteria

**Prove the handoff before training a new model.** Start with a local transcript window. Replay the same consented inputs through competing readers. Keep document insertion off during this study.

| Trial | What to measure and decide |
| --- | --- |
| Mode selector | Test all six directed transitions between Lip, Voice and Auto, both idle and mid-phrase. Verify Lip emits no microphone samples and Voice starts with camera permission denied. Check sensor indicators, preserved drafts, stale results, cancellations and unchanged focus. |
| Spoken | Compare Apple and Nemotron on the same phone audio, close and across the room, quiet and noisy. Speak while turning away, start off camera, cover the camera and return. Replay identical audio with and without video. Require the same clear-speech transcript and zero camera-triggered audio resets, missing spans or duplicates. |
| Silent | Record 24 distinct genuinely silent calibration phrases, then reserve 100 new short messages across at least two later sessions. Include spontaneous messages transcribed by the user before seeing any guesses. Separately test 30 repeats and 30 near matches that change a name, amount or negation. Compare stock, Quick and Personal with memory off, then on. |
| Mixed and idle | Try 30 changes of mode, both directions, with and without pauses. Collect at least 30 minutes of armed negative controls including typing, drinking, background voices and TV. Measure missed first or last words, duplicate spans, false drafts per hour, and wrong insertions. Include USB loss, microphone denial, focus changes and cancel. |
| Experience | Report WER, exact messages, rejected attempts, the share offered for automatic acceptance and errors within that share. Count rejected messages as full deletions in overall WER. Track time to correct and accept a message versus typing it. Measure first draft and end-to-final latency at median and 95th percentile, both cold and warm, with the viewer running. |

Pilot targets are a first visible draft within one second and a final result within one second after the endpoint at the 95th percentile on a warm Mac. The reference’s [136 ms Personal and 149 ms Quick medians](../../Reference/docs/STATUS.md#L37) measured warm headless processing through cleanup. They exclude live capture, USB and insertion. Check sustained CPU, GPU, memory and phone thermal load during the longer trial.

Grow enrollment only from verified corrections. A user can mouth a sentence, then type the correction or explicitly switch on voice input and say it. Pair the approved label with the original silent take. Keep spoken and mouthed recordings labeled separately. Reserve whole sessions and prompt families before tuning. In a [one-speaker simulation](../../Reference/docs/research/stream-adaptation.md#L24), expanding from 24 to 192 distinct examples reduced later WER from 61.5% to 42.0%. Repeating the original 24 did little. Compare each update against the frozen reader and retain rollback.

Keep new silent sentences review-first. Before enabling automatic insertion for any category, run the proposed decisions without typing them. As an initial threshold, require zero wrong messages among 300 independent would-be insertions in that category, no sensitive substitutions and no inserts during negative controls. Even zero errors in 300 only bounds the error rate near 1% at 95% confidence under independent sampling. Track coverage so a reader that declines almost everything cannot appear useful. The smaller pilot above screens ideas and cannot establish that level of reliability.
