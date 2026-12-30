<img src="assets/icon.svg" width="64" height="64" alt="">

# LipSync

Silent dictation for Mac and iPhone. Hold a shortcut or the keyboard bar, mouth a message and release to review or insert it. This is a private research prototype. Saved corrections help with repeats, and unfamiliar sentences still need review.

| Start here | Contents |
| --- | --- |
| [December 30 project status](docs/STATUS.md) | What works, which reader is selected, accuracy, limitations and the next experiments |
| [Model recovery](docs/MODELS.md) · [Private release](https://github.com/ParkerSm1th/lipsync/releases/tag/snapshot-2026-12-30) | Native exports, Personal and Quick weights, training checkpoints and per-file verification |
| [Training dashboard](models/results/training.html) · [Research notes](docs/research/) | Open the HTML locally for archived training curves. The notes explain splits, controls and unsuccessful experiments. |
| [Mac](#mac-menu-bar-app) · [iPhone and keyboard](#iphone-app-and-custom-keyboard) · [Server](server/README.md) | Setup, shortcuts, signing, permissions, training and local testing |

### First checkout

Use an Apple silicon Mac with full Xcode and its Metal toolchain. Sign in to GitHub with access to this private repository. The submodule pins Auto-AVSR. Model binaries are separate from Git.

```sh
brew install gh xcodegen
gh auth login
git clone --recurse-submodules https://github.com/ParkerSm1th/lipsync.git
cd lipsync
python3 scripts/restore_models.py mac personal
python3 scripts/restore_models.py mac personal --check
```

This stages a verified copy. No app opens and no profile changes. The [recovery guide](docs/MODELS.md#recover-the-optional-mac-readers) explains how to use the extra readers on a new Mac. Choose `iphone` for the mobile exports or `stock` for the Python training base. Keep the weights private.

## Mac menu bar app

On Apple silicon with macOS 15 or later, hold **Right Option** to mouth a message. Wait for the three bars to appear. They reflect visible motion across the center of the mouth. The visual reader sees the full grayscale crop, including the teeth and tongue when visible. The bars do not identify a tongue position. Live drafts start after 11 usable frames. At 17 frames the Mac switches to the sentence decoder with vocabulary hints, revising up to the latest 6.4 seconds. Brighter words match the prior draft. The remaining text can still change. Release to decode the full hold, clean up the text and insert it at the original caret. The camera stops on release or after 15 seconds. The microphone stays off.

When you are ready to install or update, quit any running copy of LipSync. With the Mac models restored, run this from the repository root.

```sh
./scripts/run-mac.sh
```

The launcher uses the restored six-bit MLX reader or quantizes a fresh export. It builds the Release app with XcodeGen, seeds the phrase dictionary from explicit server corrections when the Python environment is present, and opens `~/Applications/LipSync.app`. Quit the menu bar app before reinstalling. The launcher signs every Mac build with **LipSync Local Development**. The first run of `scripts/mac-identity.sh` creates a code-signing certificate and imports its non-exportable key into the login Keychain for use by codesign. It pins the public certificate fingerprint under `~/Library/Application Support/LipSync/Signing/`. If the pinned key disappears, the build fails instead of silently replacing the identity. No change to system trust is required. The Xcode target uses the same named identity. Run the launcher once before building from Xcode.

If updating from an ad hoc build, grant permissions once to the new copy in `~/Applications`. If a switch still shows an old grant, remove the stale LipSync entry and add the installed app again. Keep the same signing key, bundle ID and app location for subsequent updates. Apple's [Code Signing Guide](https://developer.apple.com/library/archive/technotes/tn2206/_index.html) explains how macOS identifies successive builds.

1. Click the lips in the menu bar. **Try Sample** previews a public mouth clip without using the camera or inserting anything. To check automatic insertion, focus an empty field, reopen the menu and choose **Test Insert** under **Sample**. Leave the field focused while the clip plays. This inserts the public transcript once.
2. Allow **Camera**. Choose **Allow…** beside **Input Monitoring** and turn on **LipSync.app** under **System Settings → Privacy & Security → Input Monitoring**. If macOS asks, choose **Quit & Reopen**. Click **Hold to type** to open the shortcut window. It shows **Global shortcut ready** once connected. Left Option is unchanged. Pressing another key during a Right Option hold cancels it. Click the shortcut button in that window to record a combination that includes Control, Option or Command. **Reset** restores Right Option. Registered combinations work without Input Monitoring.
3. Allow **Accessibility** for direct insertion, or uncheck **Insert on Release** for copy-only use. Focus the Helium new-tab address bar, a web text field, the T3 Code composer or another editor before holding the shortcut. Native fields use direct text insertion when supported. Chromium and Electron editors use a paced ⌘V, following [Hex’s Mac paste implementation](https://github.com/anomalyco/hex/blob/a37e2646ae5ada536ed1c14c1da9466aaa9a04cb/src/paste/macos.rs#L402). LipSync preserves the existing clipboard in memory and restores it after the paste unless you copied something else. It can wait up to two seconds for a slow editor to read the text. If the clipboard cannot be preserved, LipSync can type directly into a verified field.

   LipSync checks for focus or caret changes and avoids replacing selections except a fully selected URL in a recognized address bar. If no text appeared, focus the field and click **Paste** in the pill or menu. Check the field first if the app reports an uncertain paste. It never retries automatically or sends Return. **Copy** remains available.
4. Click the pencil in the pill or **Correct…** in the menu, pick an alternate from the dropdown or edit the phrase, then **Save & learn**. The replacement applies to future matches. Use **Paste** or **Copy** for the revised text if the previous text was already inserted. The app keeps only the latest result and mouth clip in memory for editing. Only explicit saves persist a clip. Existing Safari preferences are imported once, and later Mac changes stay local.

Recognition runs offline. The same Swift MLX encoder, Core ML attention decoder and Apple Foundation Models cleanup code serve the native apps. The Mac loads one compressed visual model. The cleanup pass can choose a constrained alternative or punctuation and falls back to basic filtering if unavailable or late. No camera frames go to the language model. Apple Intelligence requires a supported system and downloaded model.

### Trying the research checkpoint

When an experimental reader is installed, **LipSync → Model** offers **Personal**, **Research** and any available **Quick** checkpoint. Quick uses the multi-speaker model adapted on 28 silent examples. It stays frozen while ordinary corrections continue to train Personal. The selection persists after relaunch. Research uses the epoch 3 multi-speaker reader for drafts and release. Both readers can use saved vocabulary and phrase matches. **Save & learn** continues to train Personal. Switching rebuilds the in-memory matches for that encoder. If the experiment is missing or fails verification on launch, the app returns to Personal.

**One-session Mac preview.** Quit LipSync from its menu bar when you are ready. Double-click `Try LipSync.command` in the packaged preview folder under your home Applications directory. Leave the Terminal window open. The preview starts with **Personal**. Switching readers in this session keeps the installed app's selection intact. Saved corrections, training, and other preferences are shared. Quit the preview and reopen the regular LipSync app to go back. The preview verifies the installed signing identity and refuses to start alongside it. macOS controls whether permission prompts appear. See [what changed and how it scored](docs/research/reader-progress.md) for the new correction and quiet-hold checks.

To package an existing signed Release build without installing or opening it, run `./scripts/try-mac.sh --package`. The printed launcher also accepts `--verify-only` to check the archive and signature without launching the app.

The private test installation stores the six-bit reader outside the signed app in `~/Library/Application Support/LipSync/Research/multiview3.safetensors`. Its digest is pinned in [ResearchReader.swift](LipSyncMac/ResearchReader.swift). The [TaL source terms](https://ultrasuite.github.io/data/tal_corpus/) restrict this experiment to noncommercial use. Keep the weights out of distribution builds. Run the following on the test Mac to check both model paths with the bundled sample, without opening the camera or inserting text.

```sh
"$HOME/Applications/LipSync.app/Contents/MacOS/LipSync" --check-readers
```

[Personal training and Mac replay](docs/research/personal-transfer.md) covers model selection, the private GPU study, and why a lower training loss alone does not trigger an update.

### Optional silent practice

You can start dictating immediately. In **Learning → Practice**, keep the window focused, hold Right Option (or your shortcut), wait for **Mouth now**, silently mouth the prompt, then release. Each accepted take saves separately on this Mac. Stop whenever you want. The first 16 are enough for the [short research trial](docs/research/silent-practice.md). Extended sessions are optional. Practice does not insert text, activate a model or upload recordings automatically.

**Learning → Practice → Stabilize mouth tracking** is an optional experiment for ordinary dictation. During a hold, it uses the same Vision detections to align the final sequence over a window of up to 13 frames. Previews and Practice keep their existing crop. If the alignment becomes unreliable, the entire hold uses the original frames. The [six-session check](docs/research/crop-replication.md) used a public speaker and the stock model. The switch defaults off pending validation with personal readers.

The app stores grayscale mouth crops and tracking landmarks under `~/Library/Application Support/LipSync/Practice-v1`. It keeps missed and replaced attempts separate. A regular correction during dictation is another way to teach a phrase without doing a practice session.

### Local learning

The Mac can optionally run a small Core ML fluency check on longer messages after release. It ranks existing alternatives on the CPU and never changes live drafts. A 120 ms cutoff limits the extra wait. The optional model and vocabulary are generated by [the BERT Mini exporter](scripts/export-masked.py) and stored in `server/models` before building. The app still works without them.

On a Mac, a newly trained adapter has to beat both stock and the previous model on six held-out phrases. If it passes the initial training check, LipSync replays the six clips in the installed Mac reader before publishing it. This catches changes caused by compression. The second check uses the visual model alone. If the app fails to read the clips, the previous projection stays in place and the job can be retried.

#### Offline progress dashboard

The [overnight experiments](docs/research/overnight.md) compare enrollment, practice and saved-message results, paired teachers, alternative readers and latency.

The [public training and phone video study](docs/research/public-pool.md) compares four training runs on 6,803 clips, the separate LipType test, language cleanup and search latency on the Mac.

Read [the GPU pilot results](docs/research/prime-pilot.md) for same-speaker and unseen-speaker word error rates and the limits of transcript cleanup.

The [public training guide](server/prime/README.md) describes the separate GPU experiments, loss curves, Prime evaluation links and speaker-disjoint tests. The training dashboard lives next to the local progress report as `LipSync Training.html`. Neither dashboard needs a web server. The training page uses aggregate metrics and links to private Prime evaluations.

The [5,000-clip evaluation guide](docs/research/paired-5000.md) covers the paired benchmark, input attribution, checkpoint recovery and experimental rescoring. Use `./scripts/evaluate-5k.sh status` for the latest paired counts. Reload a dashboard opened before this update once to get the new controls.

Run these commands from the checkout to measure stock and personal performance in the installed Mac app and open the local report.

```sh
server/.venv/bin/python server/progress.py --benchmark
open "$HOME/Library/Application Support/LipSync/Learning/LipSync Progress.html"
```

The page includes only aggregate scores and counts. Once generated, it updates from the local training worker after each saved correction or confirmation. Reopen the file if your browser blocks local script updates. The lighting benchmark stays dated until you run the command again. It uses the same six calibration checks under five conditions, with playback memory and hints disabled. The Experiments tab records the December 25 research runs separately. No server is required.

#### Training and feedback

See the [local model comparison and vocabulary experiments](docs/research/README.md) for measured limits, research code and the proposed next tests.

The [silent speech and low-light benchmarks](docs/research/silent-benchmarks.md) include reproducible video imports, local adapter training and native Mac evaluation. Cleanup asks Apple Intelligence to choose the missing word from the decoder’s own alternatives. It retains the first reading when two candidates agree on the disputed words and allows a change of word boundaries only when the letters match.

When the transcript is right, click **✓ Save** on the pill or **Save as correct** in the menu. That saves the mouth video and displayed words for local training. Only use this when the whole phrase is right. If you spot an error afterward, correct that same hold to replace its label. Confirmations never create automatic text replacements. Ignoring the buttons keeps a hold out of the archive.

Open **Learning → Vocabulary** to add a name or short phrase, or use **Review Text Replacements…** to choose expansions from your Mac. The preview starts unchecked. LipSync keeps up to 24 selections on this device. It also derives up to 12 hints from edited words and introductions. **Mute** disables a hint while keeping its exact correction. Add it manually to restore it. The final reader considers plausible spellings before it drops weaker alternatives. A partial match loses its temporary bonus when it breaks. The Mac uses these hints for sentence drafts and the full release pass. Similar names can still be confused.

**Learning → Recordings** lists confirmed and corrected clips. It tracks actual mouth video toward 5 and 15 minutes, with a new session after a restart or 15 minutes between holds. These are collection milestones. They do not promise a particular accuracy or trigger cloud training. Silent mode means the Mac captured only video. Older clips without mode labels and the 24 calibration recordings remain available separately.

Click **Learning** in the menu bar panel. The searchable **Corrections** tab groups saved phrases with their original guesses, **Names** lists names from corrected introductions and **Calibration** shows the training and validation split. The counts show saved recordings. A saved example can help matching even when a training run leaves the active model unchanged.

Use **Learning → Recordings → Optimize** to try a complete-phrase fit without recording another clip. This takes four local passes with a learning rate of 0.0015. It refreshes the visual index for names without duplicating name fragments in the optimizer. Ordinary corrections still run the original joint sentence and name training pass. Both use the same six-phrase acceptance test. The check in the window uses the training model. The quantized Mac reader can make a different number of errors. See [the Mac tuning results](docs/research/mac-tuning.md).

**Save & Learn** briefly shows **Saved** beside the lips icon. The menu bar then shows progress, including the pass number, followed by a short result. Open **Learning** for the last decision and word errors, or to retry a failed update.

For corrected English sentences ending in “my name is …”, the Mac learns the one- to three-word name separately. The trainer uses CTC alignment to locate the name within the original frames and adds up to six supported name segments per run. It saves only hashes and frame ranges in `Learning/parker/name-spans.json`. The reader can compare an isolated name with these examples, carry a learned multiword correction into a new sentence, and keep the greeting and punctuation of a fresh introduction. Short names, competing names and new lighting or pacing can still cause misses. Check a result before sending, especially if another person has a similar name.

Saving a correction immediately adds the phrase and its visual example to the local reader. It compares the timing and shape of a completed hold against up to 96 recent corrected clips. A close match with a clear lead can restore a phrase even when the reader suggests different words. Uncertain matches fall back to the normal decoder and phrase dictionary. The visual index rebuilds in memory from saved corrections on launch or when the active projection changes. The public sample, live drafts and six-clip model check bypass visual matching.

Keep the original checkout and its Python environment for training. A saved edit is queued privately under `~/Library/Application Support/LipSync/Learning/`. The Mac worker copies the 24 calibration recordings, prior adapter and correction database from `server/data/parker/` on first use, then trains separately. It uses 18 training phrases plus up to 48 eligible feedback clips, including up to 24 confirmations. It reserves half the feedback slots for corrections and reuses unused confirmation slots for additional corrections. It scores against six reserved phrases. It excludes held-out text and identical test clips. A candidate must beat both stock and the prior adapter. The app loads the selected projection without restarting. This is a small repeated validation set, so a good score cannot guarantee accuracy on new conversations.

The worker caches features and baseline scores under `Learning/parker/training-cache/`. It checks the model, recordings and implementation before reusing them and evaluates each new candidate from scratch. The cache is disposable and contains sensitive derived features. See the [separate GPU training experiment](server/prime/README.md) for testing a smaller base model with licensed nonpersonal data. Saving a correction never launches a cloud job.

For a larger offline study, the following optional command makes a private snapshot in a **new** directory. It includes raw mouth crops, labels, a manifest, capture metadata where available, and grouped splits. Keep it private. The exporter keeps connected sessions and repeated phrases together, protects the existing selection prompts, and can omit a test split if there are too few independent groups. Clips used by the running adapter are unsuitable for independent testing of that adapter. Train from stock for a new controlled study.

```sh
server/.venv/bin/python server/export_dataset.py "$HOME/Library/Application Support/LipSync/Studies/$(date +%Y%m%d-%H%M%S)"
```

The Mac phrase dictionary is `~/Library/Application Support/LipSync/phrases.json`. Back up the entire LipSync Application Support folder privately to preserve learning. The independent Safari training archive stays in the checkout. If the checkout moves, rebuild the app from the new location. Use **Retry** in the menu or `./scripts/mac-learn.sh` to retry a failed job. To test speed or evaluate model size without activating a new adapter, run the following.

```sh
./scripts/test-mac.sh
./scripts/run-mac.sh --test
(cd server && .venv/bin/python benchmark_quantization.py --speaker parker)
~/Applications/LipSync.app/Contents/MacOS/LipSync --check-model "$PWD/server/data/parker"
# Optionally append the path to Learning/projection.bin to test that projection.
# Replay the name examples, excluding each source recording and its segment together.
~/Applications/LipSync.app/Contents/MacOS/LipSync --check-repeats
```

## iPhone app and custom keyboard

Mouth an English phrase on iPhone, release the keyboard bar, and review the text at your cursor. The app tracks the front camera. By default the app runs [Auto-AVSR](https://github.com/mpc001/auto_avsr) on iPhone. It works without a running Mac, network connection or token. The keyboard handles touch, text, and status only.

**Start with the app open.** Test the first phrase in LipSync, then try the keyboard in Notes. A physical iPhone running iOS 18 or later and an iOS 18+ SDK give the best chance of maintaining the camera in Picture in Picture. The deployment target is iOS 17 for foreground use.

## 1. Prepare the iPhone models

For the exact saved weights, run these commands in the checkout before generating the Xcode project.

```sh
python3 scripts/restore_models.py iphone
python3 scripts/restore_models.py iphone --check
```

To regenerate both exports from the local training configuration, use a separate checkout and the following commands. If Xcode already has the Metal toolchain, skip its download.

```sh
brew install uv xcodegen
xcodebuild -downloadComponent MetalToolchain
./scripts/setup-model.sh
./scripts/export-iphone.sh
```

The export creates two visual backends, a transformer decoder and a vocabulary in `server/models/`. They add about 832 MiB to the app. Only one visual backend is used at a time. Keep the generated weights private. They include the current speaker adapter if one was active at export time. Model files and personal recordings stay out of Git. Rerun the export and rebuild to deploy a newer adapter. With all 24 clips present, `./scripts/export-iphone.sh --verify` also checks Core ML outputs against PyTorch.

## 2. Build and install

Use Xcode 27.3 as tested here with an iOS SDK compatible with your phone. Launch Xcode once to finish installation and sign in under **Settings → Accounts**. Use a development team that can provision App Groups.

```sh
# If xcode-select points at CommandLineTools, use full Xcode for this shell.
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodebuild -version
cp -n Config/Local.xcconfig.example Config/Local.xcconfig
open -e Config/Local.xcconfig
```

Replace `YOUR_TEAM_ID` with your Apple developer team ID. Adjust the prefix if these bundle IDs are already taken. The untracked file should look like this.

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
BUNDLE_ID_PREFIX = io.parkersmith
APP_GROUP_ID = group.$(BUNDLE_ID_PREFIX).lipsync
```

Save, then run from the root.

```sh
xcodegen generate
open LipSync.xcodeproj
```

1. Select **LipSyncApp** and connect the iPhone. Trust this Mac and enable Developer Mode on the phone if prompted.
2. Check **Signing & Capabilities** on **LipSyncApp** and **LipSyncKeyboard**. Both use automatic signing and the same team. Verify the same App Group on both, by default `group.io.parkersmith.lipsync`. If provisioning fails, register the group and associate it with both App IDs in your developer account. The default IDs are `io.parkersmith.lipsync` and `io.parkersmith.lipsync.keyboard`.
3. Choose the iPhone as the run destination and press **⌘R**. The scheme embeds the keyboard and the shared framework. Regenerate after adding files or changing [project.yml](project.yml).

## 3. Set up the phone

1. Grant camera access and tap **Continue**. Local typing is silent. It does not need microphone permission.
2. Go to **Settings → General → Keyboard → Keyboards → Add New Keyboard → LipSync**. Open its entry and enable **Allow Full Access** for the shared App Group.
3. Leave **Use Mac for testing** off. **Include recent text** is optional and lets cleanup read up to 240 preceding characters on this phone. The local and Mac options are independent.

## 4. Try a message

- Tap **Start** in LipSync. Hold the phone upright, keep your face centered in good light, press **Hold to mouth**, mouth a short phrase naturally, then release. Tap Copy to use the foreground result.
- Tap the PiP icon on the preview or switch apps with automatic PiP enabled. Keep the floating camera visible. In Notes or a chat, select LipSync with the globe key. Wait for **Ready**.
- Hold the bar and release to insert. Slide off the bar to cancel. A clip is limited to 15 seconds. During the hold, a revisable draft shows the last four seconds of speech. Release runs the full clip through joint CTC and attention decoding and then cleanup. Only the final text is inserted. Up to two alternatives remain available. Review it before sending. Tap a chip to replace the insertion or the curved arrow to undo it. These controls require enough visible text to verify the last edit.
- Stop from the keyboard, close PiP, or press Stop in LipSync. Three idle minutes also stop the session. A screen lock or camera interruption can end it sooner.

**Cold start has an iOS limitation.** The keyboard’s **Start** requests `lipsync://start` and displays manual steps. [Apple documents extension URL opening](https://developer.apple.com/documentation/foundation/nsextensioncontext/open%28_%3Acompletionhandler%3A%29) for Today and iMessage extensions. Keyboard launches and automatic return to arbitrary chat apps are not guaranteed. Open LipSync manually or assign **Start LipSync** in Shortcuts to the Action button, then switch back to the chat. Custom URL launches ask for confirmation. Secure fields and some host apps disable third-party keyboards.

**PiP is device-dependent.** The app declares `voip` and `audio`, checks [multitasking camera support](https://developer.apple.com/documentation/avfoundation/avcapturesession/ismultitaskingcameraaccesssupported), and uses [AVKit’s video-call PiP API](https://developer.apple.com/documentation/avkit/adopting-picture-in-picture-for-video-calls). If background capture fails, use foreground capture and Copy. This is a personal experiment. [Apple’s review guideline 2.5.4](https://developer.apple.com/app-store/review/guidelines/#software-requirements) limits background modes to their intended purposes. Using VoIP for silent typing carries review risk, including for TestFlight.

## 5. Local recognition and corrections

On the iPhone, tap the keyboard’s book icon → **Preview iOS Words**, check the entries to use and save. Uncheck or clear and save to remove them. With the camera stopped, **Vocabulary** in the main app also supports manual additions and removal. Up to 24 approved entries stay in the protected App Group on the phone. The local final reader can also learn spellings from explicit corrections. The Mac testing server receives no vocabulary list. No automatic Mac-to-phone sync is enabled.

- The foreground app runs the visual encoder with MLX Swift and Metal. Picture in Picture, Simulator and fallback inference use Core ML on CPU. The final six-beam attention scorer runs locally with Core ML. Only the app loads the weights.
- The draft uses greedy CTC. The first preview is requested after about 0.7 seconds. Only one draft runs at a time. The interval increases in Low Power Mode or under thermal stress. The first prediction can take several seconds while the weights load.
- On supported iPhones with Apple Intelligence available, [Apple Foundation Models](https://developer.apple.com/documentation/foundationmodels/systemlanguagemodel) chooses among constrained edits. The original stays available after a change. Unambiguous text skips generation. A 450 ms deadline and a local repeated-word filter keep the app usable without a model response. The model never receives camera frames. Explicit corrections bypass cleanup.
- Tap **Correct → Save correction** to remember a whole-phrase replacement locally. The app stores the two strings in its protected Application Support directory, excluded from backup. It keeps no clips in this mode. Training new neural weights remains a Mac operation.

## Optional Mac testing and training

Choose **Use Mac for testing** in Home with the camera stopped. Use an Apple Silicon Mac, [Tailscale](https://tailscale.com/download) on both devices, and Homebrew. From the repository root, run these commands in Terminal.

```sh
brew install uv xcodegen
./scripts/setup-model.sh
./scripts/serve.sh
```

The setup script creates a Python 3.12 environment, checks out the pinned Auto-AVSR source, and downloads and verifies the English visual checkpoint (about 1 GB). These files are already installed in this workspace and are excluded from Git. On this Mac, check `launchctl list | grep io.parkersmith.lipsync` first. If the inference job is active, skip starting a second copy. Otherwise go straight to `./scripts/serve.sh`.

The launcher prints the address to use on iPhone and binds to the Mac’s Tailscale IPv4 address on port 8765. Leave it running. It creates a private bearer token on first use. In a second terminal at the repository root, copy the token for the phone.

```sh
pbcopy < server/data/server-token
```

Use Universal Clipboard or transfer it privately. If you set `LIPSYNC_TOKEN` yourself, use that value instead. Stop the server with Control-C.

- **Wi-Fi only** — Run `LIPSYNC_HOST="$(ipconfig getifaddr en0)" ./scripts/serve.sh` if en0 is the Mac’s Wi-Fi interface. Use the displayed private address. Plain HTTP exposes the token and recordings to the local network. Prefer Tailscale or HTTPS. Keep the service off the public internet.
- **No weights yet** — See the [demo server instructions](server/README.md#test-the-connection-without-weights). Demo mode returns fixed text labeled `[Demo]`. Calibration still saves real crops.
- **Optional features** — The [server guide](server/README.md) covers manual model downloads, whisper audio, an OpenAI-compatible cleanup endpoint, and data removal. The launcher inherits the same environment variables.

In the iPhone app enter the printed URL and token under **Server**, then **Test connection → Save**. For local use again, stop the session and switch off **Use Mac for testing**. Mac mode can upload recent text and whisper audio if separately enabled.

### Personalize recognition on the Mac

Choose **Calibrate** in Safari or **Calibration** in the app. Both read saved progress from the same authenticated Mac. Record 24 prompts in three groups of eight, changing lighting when prompted. Allow roughly 5–8 minutes. Resume anytime or retake just one phrase. If all 24 clips are already saved, you can reuse them.

Tap **Train on Mac**. The trainer fits a rank-8 LoRA adapter on 18 clips and checks word errors on six held-out sentences. It activates new weights only when they beat the stock model and any better prior adapter. Six test phrases give a limited comparison and cannot predict accuracy in general conversation.

### Correct a result

In Safari or the foreground iPhone app with Mac testing enabled, tap **Correct**, edit the prefilled phrase and tap **Save & learn**. In Safari you can tap a misread word to select it directly or pick an alternate before opening the editor. Correct the latest result before starting a new recording or stopping the camera. The keyboard and Simulator sample do not submit training examples.

The Mac remembers the edit right away for the same full prediction, ignoring capitalization and punctuation. It keeps the unedited wording as an alternate when the words differ. With all 24 calibration clips present, saving also starts background training or queues one follow-up if training is already running. Check **Calibrate** for progress. If the new weights lose, the phrase preference still works. You can also confirm a correct phrase unchanged.

For a separate local copy of the original 24 prompts and clips, run `server/.venv/bin/python server/archive.py save`. The [server guide](server/README.md#back-up-or-recover-calibration) explains verification and recovery on a fresh checkout.

## Data and implementation

- Vision tracks the lips on the phone and produces 25 fps, 88×88 grayscale mouth crops. Only Mac testing or Safari uploads crops. Whisper keeps the mic active during the warm session and sends synchronized 16 kHz mono PCM with each message. Calibration uploads only mouth crops.
- The phone stores the token in Keychain. Shared App Group files contain brief commands, status, and pending results. Draft text travels via expiring session status. Camera frames never enter the keyboard. [IPC details](CONTRACT.md) cover expiry and request matching.
- The server saves calibration samples, explicitly saved corrections and the adapter under `server/data/parker/`. Ordinary messages have no application-level archive. Large uploads can use temporary files. The optional Apple helper runs locally. An explicitly configured external LLM receives the hypotheses and any enabled context. The phone's own cleanup stays local.
- [LipDecoder](LipSyncApp/Decoding/LipDecoder.swift) isolates inference. The HTTP implementation requires explicit Mac mode. A local inference failure never enables it. The keyboard links only the shared framework and system UI libraries.

## Verify

```sh
# From the repository root
./scripts/test-swift.sh
./scripts/test-on-device.sh             # local model smoke test on macOS CPU
./scripts/test-integration.sh            # authenticated throwaway demo server
./scripts/test-integration.sh --model    # real visual checkpoint and upstream mouth sample
(cd server && LIPSYNC_TEST_MODEL=1 .venv/bin/python -m pytest -q)
node --test server/tests/*.cjs
xcodegen generate
xcodebuild -project LipSync.xcodeproj -scheme LipSyncApp -configuration Debug \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

The Swift wrapper runs `swift test` with a compatibility path for Command Line Tools distributions that ship Swift Testing separately. Integration tests use an ephemeral loopback port and disposable storage. The Python model tests use random weights to exercise audio fusion and training. The Swift `--model` test uses actual pretrained video weights. A device run is still needed to evaluate camera alignment, PiP continuity, keyboard memory, haptics, and recognition on your face.

### Compare local backends

On an Apple silicon Mac with the exported weights and saved calibration set, run `(cd server && .venv/bin/python benchmark_mlx.py --verify)`. It times warmed inference for the visual network and checks output agreement on several input lengths. Core ML CPU + Neural Engine failed a change from 75 to 74 frames on the development Mac. The benchmark reports the error and returns nonzero when that occurs. Use a physical iPhone to evaluate latency, memory and battery consumption for the actual keyboard workflow.

## Testing without iPhone signing

### Simulator

Install the iOS Simulator runtime in Xcode’s Components settings. Run `./scripts/run-simulator.sh` from the project root. It uses the bundled Core ML models without a server. The script chooses a booted iPhone or the newest available iPhone simulator. Set `LIPSYNC_SIMULATOR` to a specific simulator UDID to override this. It installs a Debug build, and places the upstream mouth sample in the app sandbox. Pass `--mac` to test against a running server and import its connection settings into Simulator Keychain.

Hold **Hold to test** to preview the recording. Release to decode the full 178-frame example. The simulator’s text field can host the keyboard after you enable it with Full Access. Switch back to the sample app if the session has stopped. This mode requires the `-LipSyncSample` launch argument and only exists in simulator Debug builds. Reopen the app normally for onboarding. Physical camera tracking and PiP require an iPhone.

### Safari test with the Mac server

For Apple Intelligence cleanup, run `./scripts/build-cleaner.sh` before starting the inference server. Check `server/models/LipSyncClean --available` for a zero exit status. The authenticated health endpoint reports `cleanup_backend` as `apple` when available. During a normal hold, Safari requests rolling drafts from the Mac, then sends the full clip on release for decoding and cleanup. Calibration clips skip drafts.

Run `./scripts/test-phone.sh` with the inference server already running. This helper uses Node/npm to install MediaPipe locally and Tailscale Serve to expose an HTTPS page on port 8766 to your tailnet only. Open its printed HTTPS URL in **Safari** with Tailscale connected. Run `pbcopy < server/data/server-token` on the Mac and paste the token on the phone. Tap **Start camera**. Hold the bar while mouthing a short phrase, then release.

This page uses MediaPipe on your phone for landmarks. It sends only 88×88 grayscale mouth crops over HTTPS, without audio or text context. The fine outline follows your lips. If the status says **Center your lips**, adjust the framing before recording. The overlay stays out of the uploaded crops. Safari also supports alternate guesses, Copy, **Correct → Save & learn** and **Calibrate**. The system keyboard and background camera require the native app. Keep Safari in the foreground. Switching away stops the camera.

To stop the test page and remove just its route, run these commands.

```sh
tailscale serve --https=8766 off
launchctl remove io.parkersmith.lipsync.phonetest
```

If the inference server was launched as a background job, stop it with `launchctl remove io.parkersmith.lipsync.inference`. If you started it in Terminal, use Control-C.
