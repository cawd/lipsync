# LipSync

LipSync reads silently mouthed English on your Mac. Use a TrueDepth iPhone as the only camera. Hold the iPhone screen, click the floating pill, or hold the global shortcut. Both devices show a draft as you mouth a phrase. LipSync uses no microphone. The Mac saves finished phrases locally. Images and live drafts stay in memory.

## Run

1. Open [LipSync.xcodeproj](LipSync.xcodeproj) in Xcode 27.3 or newer. Run **LipSync Mac** on My Mac. For the full companion run **LipSync Phone** on a physical iPhone with Developer Mode enabled. The targets require iOS 18 and macOS 15 or newer. The phone scheme runs Release by default so camera processing can keep up. Use Debug for breakpoints. For the wireless App Clip preview, see below.
2. If **Allow Typing** is visible on Mac, open it and enable LipSync in System Settings. The app checks for the change automatically. For wireless use, choose **Use Wi-Fi with the full app** or **Connect Wirelessly**. In **LipSync** on the phone, choose **Use Wi-Fi** if shown, then tap **Connect to Mac**. Allow Local Network access on both devices and camera access on iPhone. For USB, connect a data cable, unlock the phone, trust the Mac and select **Use USB** on each device where offered.
3. Compare both groups of four digits. If they match, tap **Allow Lip Reading** on iPhone. For a new wireless pairing, also click **Pair** on the Mac. Either confirmation can come first. A saved pair reconnects with image sharing paused when the phone app is in the foreground. Existing USB pairs keep using USB until you switch. To change methods, choose **Connected → Disconnect** on the phone, choose **iPhone Setup** from the **Offline** menu on the Mac, and choose the same method on both devices. Switching methods can reuse the saved credential.
4. Face your iPhone with a relaxed expression in even light, roughly 40–50 cm from the front camera. At longer distances the app can reject inconsistent depth maps and continue with ARKit and image tracking. Turn off Portrait Orientation Lock for landscape. You can rotate either way during tracking.
5. Choose **Connected → Disconnect** or leave the iPhone app to stop capture. Losing sight of your face clears the mesh. After a manual disconnect, tap **Connect to Mac** to reconnect. Leaving the app or losing the connection ends the current reading.
6. On the Mac, hover over the green dot and click **Disconnect**. The Mac stays disconnected until you click **Reconnect** or set up a phone again. The window stays above ordinary windows while you type. Close it with the red window button to keep using just the pill.

The phone uses automatic signing. On another Mac, sign in to Xcode and choose your development team for **LipSync Phone**. You can keep machine-specific values in the ignored file `Config/Local.xcconfig` by setting `DEVELOPMENT_TEAM` and `BUNDLE_ID_PREFIX`. The generated bundle ID ends in `.lipsync.capture`. The Mac target uses the same team’s Apple Development identity so rebuilds have a consistent signing identity. For a local compile without a certificate, pass CODE_SIGN_IDENTITY="-" to xcodebuild. Ad hoc builds can require separate permission after each change.

If the viewer is waiting, keep a single instance of the Mac app running. For wireless, enable Wi-Fi and check Local Network access on both devices. For USB, check the cable and unlock the iPhone. The simulator cannot supply a TrueDepth face.

### Wireless App Clip preview

Use this development build for a cable-free session with one Xcode-paired iPhone. Use a trusted private Wi-Fi network that allows devices to talk to one another. The Clip supports the same swarm, hold, lock and live captions as the companion.

1. Build **LipSync Clip** on the development iPhone over Wi-Fi. Keep the full app uninstalled. The Clip must be cached on this phone.
2. Build and open the Mac preview with the commands below. Allow typing and Local Network access on the Mac when prompted.
3. Scan the code with the iPhone camera and tap **Open** on the local page. Allow camera access when prompted. If a code appears, check that it matches, click **Pair** on the Mac and tap **Allow Lip Reading** on the phone.
4. After pairing, open the Clip to reconnect. You can also use [Open LipSync Clip.command](Tools/Open%20LipSync%20Clip.command) on the development Mac. Leaving the Clip pauses capture. An interrupted phrase is discarded. After a manual disconnect, choose **Reconnect** if you disconnected on the Mac or **Connect to Mac** if you disconnected on the iPhone.
5. If a Wi-Fi address changes or iOS removes the Clip, restore the development Clip if necessary and choose **Show QR Code**. Both devices verify the remembered pairing before resuming. If either side lost its credentials, compare codes again.

```sh
xcodebuild -project LipSync.xcodeproj -scheme "LipSync Mac" -configuration Release \
  -destination 'platform=macOS' -derivedDataPath .build/Native \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) LIPSYNC_CLIP_PREVIEW' build
open .build/Native/Build/Products/Release/LipSync.app
```

The preview runs [ClipPreview.py](Tools/ClipPreview.py) from the checkout. Keep the QR private. Anyone on the same subnet with that link can request a fresh launch on the paired development phone. The HTTP listener closes after a successful launch, when you leave setup, or after 15 minutes. The phone’s browser supplies its address to the Mac. Xcode passes the Mac address and a temporary port to the Clip. The Mac initiates a direct TCP connection to the foreground Clip using [Apple’s incoming TCP exception](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy). The Clip accepts only that Mac address. Both devices save the route only after authentication. The QR service carries no camera or reading data.

This preview requires Xcode for initial launch. The App Store flow needs its own endpoint exchange for wireless pairing. The normal companion uses Bonjour. Test the preview page without opening a Clip with `/usr/bin/python3 -B Tools/test-clip-preview.py`.

### Test Apple's native Clip card over USB

1. For USB testing use the regular Mac scheme. Run `"Tools/Open LipSync Clip.command" --usb` on a fresh Clip process to override a remembered wireless route.
2. In iPhone **Settings → Developer → Local Experiences → Register Local Experience**, use `https://lipsync.example.com` as the URL prefix and the signed Clip’s bundle ID (`<BUNDLE_ID_PREFIX>.lipsync.capture.Clip`). Use **LipSync**, **Type with silent speech**, **Open**, and [the swarm header](docs/LipSync.jpg) or a photo. This one-time [local registration](https://developer.apple.com/documentation/appclip/testing-the-launch-experience-of-your-app-clip) lets the scanner match the URL to the cached Clip on that phone. The URL is only for local development.
3. Run the **LipSync Mac** Debug scheme in Xcode. For a local Release build, pass `LIPSYNC_CLIP_URL=https://lipsync.example.com` to xcodebuild. With USB attached, scan the code using **Code Scanner** in Control Center. Tap **Open**. Allow camera access if prompted and compare the digits before approving. A saved pair skips confirmation. To repeat the first pairing, choose **Forget iPhone** from the Mac’s pairing menu, then **Connect iPhone**.

For distribution, archive **LipSync Phone + Clip**, the [required iOS parent and embedded Clip](https://developer.apple.com/documentation/appclip/distributing-your-app-clip). Run `sh Config/check-clip.sh /path/to/LipSync.xcarchive` to check the bundle layout, privacy entries and unthinned size. Set the Mac build setting `LIPSYNC_CLIP_URL` to the verified App Clip experience URL. Release builds without that setting retain the manual connection choices.

## Read a phrase

On the Mac, install [uv](https://docs.astral.sh/uv/) and run the following once from this checkout. Setup downloads the pinned weights and converts FLARE for MLX. FLARE and 4-bit Qwen3.5-9B use about 6.8 GB, plus 4.85 GB for the FLARE source archive and space for the Python environment. The models and environment stay inside the ignored Engine folders.

```sh
uv run --project Engine --frozen Engine/prepare.py
```

1. Pair as described above. To return to setup after skipping it, click **Connect iPhone** on the Mac. Tap **Cancel** on the iPhone to decline a pairing. To disconnect between readings, tap **Connected to Mac** and choose **Disconnect**.
2. Face the iPhone. The moving digits turn into a wave that follows your lips, cheeks and visible tongue movements. When you move out of view, the digits return and the Mac stays paired.
3. **Hold anywhere to read** and release to finish. For hands-free reading, **slide up to lock**, lift your finger, then **tap anywhere to stop**. With VoiceOver, activate **Start hands-free reading** and **Stop reading**. The Mac receives face movement while connected and images only while reading.
4. On the Mac, click the pill once to start and again to finish, or hold **Control–Option–Space** and release to finish. Press Escape while holding the shortcut to discard a phrase. Mac-initiated readings finish automatically at 7.5 seconds. The phone can end a Mac reading with a tap.
5. The Mac decodes the images. Its draft appears under the swarm on the phone and just below the Mac toolbar. Words can change as you continue. The final phrase moves into **History** on the Mac, newest at the top. Scrolling down keeps your place as more phrases arrive. The phone displays the spoken words before text replacements. It keeps the latest text in memory until the next reading or disconnection. Use both updated apps together for captions.
6. Both devices remember the last approved pair in their local Keychains. When both apps are running and LipSync is in the foreground on the iPhone, the same pair reconnects using the last successful method after a relaunch or update. Updating from a build without saved pairing requires one more code check. Switching devices, losing Keychain access or changing the app’s signing identity may require another comparison.
7. To revoke automatic reconnection, right-click the Mac’s green dot or open the **Offline** menu, then choose **Forget iPhone**, or choose **Forget Mac** from the connection menu on the disconnected phone. Forgetting on either side requires a new code comparison.

### Use LipSync in other apps

LipSync stays running with a small floating pill and no Dock or menu bar icon. It starts at the bottom right. Drag it anywhere along a screen edge. It snaps near each corner and midpoint, turns vertical on the sides and remembers its position on each display. Hold Option while dragging for precise placement. With a text field focused, click the pill to start reading and click again to finish. If setup is needed, clicking opens LipSync. Right-click to open the window or quit. Closing the window keeps the session and loaded reader alive. A restored pairing never resumes an unfinished phrase.

1. On first use, click **Allow Typing** and grant LipSync access in **System Settings → Privacy & Security → Device Control and Data Access** (called **Accessibility** on earlier versions). You can also open this from the gear in LipSync.
2. Place the cursor in an editable field with no text selected. Hold **Control–Option–Space**, mouth a phrase, then release. The pill and iPhone gestures also target the focused field.
3. The idle pill shows a short line. It expands while reading, with the same swarm as on iPhone following your lip movements. It shrinks when transcription finishes. Mint indicates that the caret or document length advanced by the expected amount. Orange means to check the editor and the notice in LipSync. If the target changes or the field is protected, the app keeps the result in its window. Automatic typing never uses the clipboard or sends Return to submit text. Editors that do not expose an editable caret to macOS may not accept direct typing.

After replacing a development build, check **Settings → Type at cursor** in the running app. If it no longer shows **Allowed**, click **System Settings**. Use **Show LipSync in Finder** in the menu next to **System Settings** to identify the current copy to add if macOS still lists an older build. For a phone-initiated phrase, finish pairing first, click once in the destination editor, then start and finish on the iPhone. Stay in that field until the pill shrinks.

Use **Settings** (⌘,) to change the keyboard shortcut or check typing access. Expand **Face preview** to see the live mesh. It collapses when you close Settings.

In **Shortcuts**, click **+** or press ⌘N to add a row. Click the phrase on the left to edit it, or the two-line preview on the right to expand and edit the full replacement. Tab moves between fields. Press Return or click the checkmark to save, or press Escape to cancel. Each replacement matches a complete final phrase, ignoring case, whitespace and punctuation. Drafts are never expanded or inserted. Rules, keyboard settings and the pill position are stored locally.

**History** keeps the last 50 completed phrases, identifiers and timestamps in `~/Library/Application Support/LipSync/History.json`. Hover over a phrase or right-click it to copy or remove it. To remove all saved phrases, open **Settings → Clear History** and confirm.

The [local engine guide](Engine/README.md) explains how previews and finals work. This development build looks for Engine next to the Mac source folder. Rebuild after moving the checkout, or set `LIPSYNC_ENGINE` to its absolute path.

For the older green-mesh iPhone app that shows “Image sharing paused”, build **LipSync Mac** with `SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) LIPSYNC_MESH_PHONE'`. That phone finishes on Stop and disconnects if it receives Ready. Both versions send the same live pairing handshake. Use the default Mac build with the newer iPhone app, or initiate pairing from the newer phone when using the compatibility build.

## How the mesh moves

1. The iPhone starts with the full [ARKit triangle mesh](https://developer.apple.com/documentation/arkit/arfacegeometry). It tests which vertices face the camera and which are hidden by other triangles. The RGB and depth fits share a projection using camera intrinsics and the [lens calibration](https://developer.apple.com/documentation/avfoundation/avdepthdata) when available, before screen rotation or mirroring. [Eye transforms](https://developer.apple.com/documentation/arkit/arfaceanchor/lefteyetransform) direct the pupils. Eye surfaces, iris size and curvature are modeled inside the tracked lid openings.
2. **RGB** means the phone found supporting evidence in the [front camera frame](https://developer.apple.com/documentation/arkit/arframe/capturedimage). Small brightness patches follow visible surface texture. One [Vision request](https://developer.apple.com/documentation/vision/vndetectfacelandmarksrequest) covers the inner and outer lips, nose, eyelids and eyebrows up to 15 times per second. Matches must belong to the tracked face, agree geometrically, remain visible and be younger than 120 ms. Blinks suppress the affected eye’s landmark corrections. The solver combines estimates of the same residual and limits image-plane corrections to 3 mm.
3. **TrueDepth** means an additional [front depth map](https://developer.apple.com/documentation/arkit/arframe/captureddepthdata) supplied usable observations recently. ARKit owns the camera session. Unlike a separate [AVFoundation capture session](https://developer.apple.com/documentation/avfoundation/streaming-depth-data-from-the-truedepth-camera), this path uses the depth frames ARKit provides. They can arrive less often than color frames. The phone checks timestamps, accounts for pose changes, samples the rays suggested by image motion, subtracts shared distance error and rejects isolated spikes. Local depth corrections are limited to 5 mm. It can bridge a missed update for 140 ms and fades the correction by 200 ms. **ARKit** indicates fallback to the underlying face tracking for depth.
4. A weighted mesh Laplacian spreads corrections through connected triangles. The solver accounts for the apparent image shift from changing depth and preserves separate lip and eyelid boundaries. A [speed-adaptive filter](https://gery.casiez.net/1euro/) steadies the combined positions and rotation. The fit limits triangle inversion and crossings at the eyes and lips. Changing the face or losing tracking clears the filters and motion reference.

The approach draws on [Li et al. on combining depth and image features for facial animation](https://www.hao-li.com/publications/papers/siggraph2013RTFAOC.pdf) and [research on TrueDepth sensor variability](https://arxiv.org/abs/2201.10865). It approximates linked movement across visible skin. Internal forces and muscles are outside the model. Accuracy has not been measured against a reference capture system.

## Tongue tip and optional Core ML model

The optional [OroSense frontal model](https://huggingface.co/LucasTakanori/orosense_lat/tree/1db89e2503d4e26ea4e98c18311fd650c13b6f56) runs locally during near-frontal extension. Its mouth corners and upper lip must match the track. A prediction can refine a compatible visible contour or suggest where to look for a sideways edge. The phone checks the current color image for that edge and continuous tissue back toward the mouth. Results older than 95 ms expire. The [profile model](https://huggingface.co/LucasTakanori/orosense_side) expects a different viewpoint. The [UIC study notice](https://today.uic.edu/volunteers-needed-for-orosense-research-study/) describes a comparison with ruler measurements and gives no error bound for this app.

The weights are optional and ignored by Git. To reproduce this local build, run `sh Config/install-orosense.sh` before building the phone target. It downloads a pinned model revision, verifies all three files and places them in `Phone/OroSenseFront.mlpackage`. There are no runtime downloads. Xcode automatically includes the package when present. Without it, ARKit, Vision, color contours and depth continue to work. The model card lists Apache-2.0 and the embedded model metadata lists AGPL-3.0. Resolve that discrepancy before redistributing a build with weights.

Only a confirmed current edge supplies a measured image point. A **3D tip** additionally requires a fresh, high-quality absolute depth map within 5 ms, unfiltered depth, a complete coherent 3 × 3 neighborhood, and a plausible point in front of the lips. This can fail right at a silhouette. An isolated 2D detection has no measured Z. The display briefly fades any previous depth correction toward a modeled reach between observations. A visible interior contour alone cannot identify the physical tip.

## Read measurements locally

In Swift, read `viewer.frame.measurements` on the Mac for the current snapshot. Use `frame.signal("noseSneerLeft")` for one optional coefficient or `frame.shapes` for all original keys. The viewer’s `readout` updates less frequently. [FaceMeasurements.swift](Shared/FaceMeasurements.swift) defines the typed fields and their JSON names. Missing values are `nil` in Swift and omitted in JSON. A measured zero stays zero.

For another local process, quit any other Mac viewer, keep the phone tracking and launch the viewer from the project root with output enabled. This example builds the Mac app into a known directory.

```sh
xcodebuild -project LipSync.xcodeproj -scheme "LipSync Mac" -configuration Release \
  -destination 'platform=macOS' -derivedDataPath .build/Native build
.build/Native/Build/Products/Release/LipSync.app/Contents/MacOS/LipSync --measurements
```

The second command emits one JSON object per line on standard output. Pipe it to a local consumer. The stream is off by default and opens no additional ports or files. It contains sensitive face data. Slow readers can skip frames. The writer preserves a tracking loss before the next tracked frame.

| Field | Interpretation |
| --- | --- |
| `version`, `tracked`, `timestampSeconds`, `generation` | Schema version 1. Discard previous state on loss or generation change. The phone uses monotonic time. A local timeout has no phone timestamp. |
| `signals`, `poseColumns` | All transmitted coefficients and diagnostics, plus the four columns of the unmirrored pose matrix. Translation is in meters. |
| `eyes`, `mouth`, `nose` | Eye centers and gaze directions, inner lip opening and width, and left/right expression scores. Inner corners are the X extrema of the fitted rim and may change vertex IDs. Lip and nose `imageSpanFraction` values are fresh projected spans divided by the longer image dimension. They vary with pose and distance. A nose span alone cannot establish nostril flare. |
| `tongue.source` | The display uses `hidden`, `interiorContour`, `exteriorContour` or `coefficient`. The interior outline contains seven lower/upper pairs from negative to positive face X. Each pair is in fractions of the lip opening measured upward from the lower lip. A positive `interiorAgeMS` identifies briefly held evidence. |
| `tongue.outlineInLipGap`, `tongue.upperToothEdges`, `tongue.lowerToothEdges` | The phone’s contour before the renderer smooths sharp peaks. The optional Boolean arrays identify samples adjacent to a bright tooth-like region above or below. They describe image boundaries only. The renderer limits expansion at those samples. |
| `tongue.tipImageUV`, `tongue.measuredTipCameraMM` | A current tip in normalized native image coordinates from the upper left. Camera XYZ is present only with direct depth, with forward along negative Z. The separate `fittedOffsetMM` is the smoothed visualization estimate relative to the mouth center in X and lower lip in Y. |
| `tongue.tipDepth`, `tongue.modelMatched` | For a 2D tip, `tipDepth` identifies direct measurement or the failed depth check. For a recent inference, `modelMatched` indicates use of a compatible proposal. The optional `modelScore` is the detector score times keypoint visibility. It does not establish accuracy. |
| `tracking` | Depth state, timing, motion before and after stabilization, and support by region. Vision support is the fraction of eligible landmarks contributing to the fit. It is not a probability of correctness. |

Add `--include-mesh` after `--measurements` or use `FaceMeasurements(frame, includeMesh: true)` for the face and available tongue, eye and modeled mouth surfaces. Each surface supplies `verticesMeters` and zero-based `triangleIndices` in triples. In [face space](https://developer.apple.com/documentation/arkit/arfaceanchor), positive X is the wearer’s left, positive Y is up and positive Z points outward. Display mirroring leaves the numbers unchanged. Distances describe the fitted geometry unless marked as direct camera measurements.

## Data flow and privacy

- The iPhone selects a front TrueDepth format, preferring 60 fps, and tracks one face with [ARKit face tracking](https://developer.apple.com/documentation/arkit/arfacetrackingconfiguration). ARKit fits a [triangular face mesh](https://developer.apple.com/documentation/arkit/arfacegeometry) to the current expression. This is a fitted surface, distinct from a raw per-pixel depth map.
- Full camera frames and depth maps stay on the phone. Vision and Core ML may each hold one read-only color buffer while working. The fit keeps reference brightness patches and numeric state in memory for the current track. Neither app uses the microphone or uploads face data. The live reader processes crops in memory. Historical evaluation files remain separate from both apps.
- The detailed mesh stream contains a monotonic timestamp, tracking state, unmirrored head pose, expression coefficients, eye poses, diagnostics, tongue estimates and face-local vertices in meters. Triangle indices travel once per connection. Queues retain the latest frame under load. Optional `tipU` and `tipV` are normalized image coordinates from the upper left. If present, the three `tipCamera` fields decode to camera-space meters as `(2*X-1, 2*Y-1, -Z)`. Missing keys mean no measurement. The display-only `tongueReach` value is separate.
- The wireless companion advertises a random service name over Bonjour (`_lipsync._tcp`) during discovery. First use requires explicit setup. A remembered pair may reconnect while the phone app is active. The phone sends no wireless face data before approval. Authenticated tracking updates carry face presence and generation. Motion accompanies a reading. Opening **Face preview** or enabling measurement output requests the encrypted mesh. Closing preview ends that request unless measurements are active.
- In USB mode, the iPhone listens on `127.0.0.1:53741`. The Mac reaches it through the system [usbmuxd service](https://github.com/libimobiledevice/libusbmuxd). USB mesh packets are unencrypted. A new Clip withholds the mesh until pairing is approved. The full companion can stream it after **Connect to Mac**. Both support authenticated reconnection. Use trusted devices only. The Mac target runs outside App Sandbox and uses an undocumented daemon protocol. Treat this as a development build.
- The reading channel uses fresh session keys on every connection. After explicit approval, a separately derived credential in each Keychain authenticates the next live session with proofs bound to both fresh session keys and the sender’s role. No session keys or comparison codes are persisted.
- During a reading started on either device, the phone samples synchronized face and mouth images at 25 Hz. Each pair contains 15,488 grayscale bytes (88 × 88 per view). [ReadingWire](Shared/ReadingWire.swift) uses CryptoKit key agreement, a comparison code and authenticated encryption. Frames retain their order separately from the mesh preview. The phone stops after eight seconds unless the Mac renews an active phone gesture on a healthy stream. A release or tap ends that gesture immediately. The same paired channel returns draft corrections and final text, limited to the latest 4 KB per update. A lost track, incomplete transfer or stalled stream can discard a phrase. Only enable reading for a Mac you trust with face images.
- Both apps render with Metal. On iPhone, [LipMotion](Shared/LipMotion.swift) uses the inner lip gap for height and mouth, jaw, and visible tongue position for lateral movement. Changes in expression, cheek movement, tongue extension, and fresh tongue observations drive ripples that settle when you hold still. [SignalSwarm](Phone/SignalSwarm.swift) uses the last 0.6 seconds of motion levels to carry gestures through the particles. When unpaired or out of frame, the phone filters that same wave into monochrome digits. Reduce Motion freezes the drift and uses brightness for feedback. The Mac computes surface normals, applies the pose, and shades the mesh with triangle edges. The renderer smooths small changes in lighting independently of vertex positions. Larger expression changes get a faster lighting response.
- Run `swift test` and `swift test -c release` at the repository root for stream, optical flow, visibility, depth, surface, tongue framing and stabilization tests.
- Run `sh Tools/test-phone-loopback.sh` and then `sh Tools/test-nearby.sh` for pairing, reading, live captions, recovery and preview. With Metal and the reader models installed, run `sh Tools/test-direct-reading.sh` to exercise the Clip transport, real inference, reconnection and interruption handling with synthetic frames. Run these scripts one at a time because they share a loopback port.
- To check the camera and wireless connection on a device, unplug the iPhone, open the Clip, mouth a phrase and check the captions and cursor insertion. Restart the Mac app with the Clip open and repeat without scanning again.

## Scope

This build supports visual-only English transcription. It has no voice mode or personal training. [Reference](Reference/) preserves the original prototype. Neither app builds that code. The MLX tests use the archived PyTorch runner for numerical comparisons.
