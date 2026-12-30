# Crop replication on six new public sessions

2026-12-25. The smoothed mouth crop met the adoption rule. Silent word errors
fell from 1,335 to 1,235 of 1,808, or 73.8% to 68.3%. All six sessions
improved. Aloud errors also fell. Silent reading is still unusable for this
speaker with the stock reader: one prompt of 120 was exact with either crop.

## Rule and sample

The [script](../../scripts/crop_replication.py) fixed these before any score was read.

- SoniSpeech evaluation sessions 2, 3, 4, 7, 9 and 10. Sessions 1 and 6 were
  the pilot. Earlier studies used 5, 8 and 11.
- 20 evenly spaced silent prompts per session, and 10 of the same prompts aloud.
- Adopt if silent errors fall in at least 4 of 6 sessions, the session-bootstrap
  95% interval for the silent change is below zero, and aloud error rises by no
  more than 1 point.

## Results

Word errors with the stock projection, before cleanup:

| Session | Silent words | Native | Smoothed | Change | Aloud words | Native | Smoothed | Change |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 2 | 333 | 227 | 203 | -7.2 pts | 167 | 58 | 51 | -4.2 pts |
| 3 | 303 | 220 | 210 | -3.3 pts | 150 | 36 | 36 | 0.0 pts |
| 4 | 321 | 218 | 194 | -7.5 pts | 164 | 54 | 43 | -6.7 pts |
| 7 | 280 | 206 | 200 | -2.1 pts | 153 | 59 | 56 | -2.0 pts |
| 9 | 298 | 241 | 231 | -3.4 pts | 155 | 72 | 57 | -9.7 pts |
| 10 | 273 | 223 | 197 | -9.5 pts | 121 | 54 | 53 | -0.8 pts |
| **All** | **1,808** | **1,335** | **1,235** | **-5.5 pts** | **910** | **333** | **296** | **-4.1 pts** |

| | Silent | Aloud |
|---|---:|---:|
| 95% interval, resampling sessions | -7.6 to -3.5 | -6.8 to -1.5 |
| 95% interval, resampling clips within sessions | -8.4 to -2.8 | -6.9 to -1.3 |
| Exact sign-flip test over sessions | p = 0.031 | p = 0.062 |
| Clips better / worse | 58 / 24 | 26 / 9 |
| Exact clips, native / smoothed | 1 / 1 of 120 | 4 / 7 of 60 |

With six sessions, 0.031 is the smallest p value the sign-flip test can give.
Of the 100 silent errors removed, 63 were substitutions, 35 insertions and
2 deletions. The smoothed crop does not win by dropping words.

The pilot, scored separately, had the same silent change: 825 to 760 of 1,175,
or -5.5 points. It showed no aloud change (387 to 388), so the aloud gain here
is less certain than the silent gain.

On the 60 prompts recorded both ways, silent speech had 682 native errors and
aloud speech 333, of 910 words. Smoothing changed these to 646 and 296. It does
not close the gap between silent and aloud speech.

## What was compared

Both crops come from the same decoded frames and Apple Vision landmarks request.
The native arm is the app's own `MouthCropper.swift`. Both use the unchanged
`FrameTimeline.swift` for 25 fps timing and detection gaps. All 180 clips
succeeded in both arms, with equal frame counts.

| | Native | Smoothed |
|---|---|---|
| Smoothing | 2 frames | Up to 13 centered frames, fewer near clip ends |
| Scale and rotation | Eye centers | Fit to four eye corners and two mouth corners |
| Center | Current outer-lip centroid | Smoothed lip centroid plus current whole-face motion |

This tests the whole bundle. It does not show which difference helps. The
smoothed arm approximates Auto-AVSR preprocessing. It omits upstream's nose
points and robust fit.

Scoring used a private copy of the installed app and its Core ML and MLX reader,
so rebuilds could not change it mid-run. References were hidden from the app.
Both crops of each clip ran in the same app process.

## Limits

- SoniSpeech has one speaker, one camera setup and read prompts. Six sessions
  show repeatability for that person, not across people.
- Parker's personal projection was trained on native crops. This study used only
  the stock projection. A crop swap could make the personal reader worse.
- Smoothing needs six future frames, about 0.24 s. That is harmless when reading
  starts after recording, but a live preview cannot show the final crop.
- The study kept a luma patch per frame. Memory and stop-to-text time in the app
  were not measured.

## Recommendation

Adopt the smoothed crop as the candidate for silent mode. Do not switch the
installed reader on this result alone.

1. **Now, in the capture flow:** the new 128 × 128 training capture saves eye
   centers, nose and lips, but not two inputs the smoothed crop needs. Add the
   four eye corners and the mean of `allPoints` to `WideFrame.Landmarks`. Without
   them, saved clips cannot be converted to the tested crop. Recropping from
   128 × 128 pixels samples the image twice and has not been tested.
2. **Then:** build the smoothed crop in Swift behind a research switch. Check it
   against this extractor's bytes and measure memory and stop-to-text time.
3. **Switch only after a personal test:** train the projection on smoothed crops
   and compare it with the native projection on native crops, on the same
   held-out silent clips. Never pair a projection with the other crop.

The expected gain is about 5 points of word error. Matched silent data remains
the main priority.

## Reproduce

```sh
server/.venv/bin/python scripts/crop_replication.py /private/tmp/crop-study prepare
server/.venv/bin/python scripts/crop_replication.py /private/tmp/crop-study score
```

`prepare` downloads one video of about 80 MB at a time, crops it at low priority
and deletes it. `score` took 2 min 16 s here. Both steps resume. The
[extractor](../../scripts/crop_replication.swift) compiles against a saved copy of
the current production cropper, so later edits to that file change the native arm.
Per-clip counts are in `report.json` in the work folder.

SHA-256 of the scored inputs:

| Input | Digest |
|---|---|
| App executable | `15358befacfd06410401af867e9f98b487e9b336e2df8b844a501787c8f0c06a` |
| MacReader.safetensors | `0b92f8ffc044fbc16a9350fbdf6d3f317c7b5e5da3277ec1c732b1b5141a607b` |
| LipRanker weights | `d7ef5f0a13239262addd3c593d8d86018a5a11091fcc6d60c3e6eebac046998f` |
| Stock projection | `8dd66d2c68f01c0f512a669c6b65429b24de411867892b65f079d68913c6cced` |
| MouthCropper.swift | `9c5f1f36fee3f160907d04b62fa3ab28dc96651597ee88d0d341fd20b638a213` |
| crop_replication.swift | `73ead371d5d13cea4110ef45749236038b0a817d5fb8af9e0b777134cb42e4fd` |

`MouthCropper.swift` was edited four minutes after the extractor was compiled, to
add the wide capture. The earlier version's digest was not saved. The digest above
is the edited version. Rebuilding with it and repeating sessions 2 and 10 gave
byte-identical crops in both arms for all 60 clips. The script now compiles and
records saved copies of its sources.

The executable was a newer build than the one in the frozen evaluation. Its reader
weights match that evaluation. No private clip, cloud account or training was used.

Data: Zhang et al., [SoniSpeech](https://doi.org/10.7298/xjjr-9m85), 2026,
CC BY-NC 4.0. Reference face: [Auto-AVSR](https://github.com/mpc001/auto_avsr).
