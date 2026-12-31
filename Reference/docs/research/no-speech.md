# Public non-speech controls

**The frozen-camera check passed every real non-speech recording through to recognition.** The measured outcome is whether [FrozenMouth](../../LipSyncApp/Timeline/MouthActivity.swift) blocked the frames. This test says nothing about whether a decoder would return words or a text field would receive them.

| Development control | People | Clips | Blocked at 0.5 luma levels |
|---|---:|---:|---:|
| Full prompted swallow | 12 | 12 | 0/12 |
| First and final second of each take | 12 | 24 | 0/24 |
| Visibly closed throughout the second | 10 | 20 | 0/20 |

These rows overlap. There are only 12 independent people. The [Swift replay](../../scripts/frozen_mouth.swift) compares 24 central block means with the first frame after removing a common brightness change. A single distinct frame lets the entire hold proceed. The replay blocked all corresponding copies made by repeating the first frame. When shortened to the central five frames, 1/24 edge windows and 0/20 closed windows triggered the check. A speech-absence check needs separate evidence.

## How the negatives were chosen

[Ribeiro and colleagues, Table 2 and §2](https://ultrasuite.github.io/papers/tal_corpus_SLT2021.pdf#page=2) describe a prompted swallow at the start of each TaL80 session, with other swallows later. The [release documentation](https://ultrasuite.github.io/data/tal_corpus/) distinguishes `swa` from `sil`, which **is** speech silently articulated. The spontaneous speech labels identify short segments. Their gaps have no ground truth for lip posture.

The [loader](../../server/prime/rest_hold.py) fixes one `001_swa` for each of the 12 original [development speakers](../../server/prime/speaker_split.py). All 12 prompt files say `[swallow]`. All 12 MP4s contain just the lip video. The files together with the prompts total 7,508,901 bytes. No motion metric, model output or detector score entered selection. Keep the corresponding test speakers unopened while developing a rule.

Before scoring, an assistant reviewed all 600 edge frames as shuffled contact strips without source identifiers, with five higher-resolution source checks per window. The secondary label requires visible lip contact throughout with no apparent opening, teeth or oral cavity. Two windows showed teeth. Two were obscured enough to leave uncertain. All four remain in the 24-window denominator. These are single-reviewer observations without independent adjudication. The task label establishes that no dictation was requested. It cannot establish exactly when someone swallowed or whether every instant was free of incidental articulation. Closed lips can move, and a head-mounted lip camera has different motion from a laptop webcam.

## Timestamps and reproduction

The 12 source movies span 4.06–6.82 seconds each, 60.047 seconds in total. [The existing TaL importer](../../scripts/tal_scale.py) samples at 25 Hz starting at zero, choosing the nearest original presentation time, earlier on a tie, up to but excluding the last source timestamp. It scales grayscale images to 88 × 66 and extends the top and bottom by 11 rows. The full takes contain 1,501 frames. Re-decoding the timestamps recorded in the index reproduced every frame byte for byte. Maximum sampling displacement was 8.32 ms.

Each `.gray` file is headerless 88 × 88 unsigned 8-bit grayscale in row-major order. The two windows use output frames `[0, 25)` and `[N−25, N)`. In `index.json`, each clip's `from_frame` is inclusive and `to_frame` is exclusive. For a frame index `i` in that range, the exact time in the original movie in seconds is `timing[take].source_pts[i] / timing[take].ticks_per_second`. A brief white mark early in several videos appears above the current detector's measurement area. Keep start and end counts separate when investigating metrics that use the entire frame.

From the repository root, use Python with PyAV 16.1.0 and NumPy 2.5.5 for preparation. The original public study archive supplies only `dev/manifest.json`. Use a new temporary folder for a fresh run. The [official subset instructions](https://ultrasuite.github.io/download/) support anonymous rsync. The generated paths request only the 24 development files.

```sh
umask 077
work="$(mktemp -d /tmp/ls5k/rest-hold.XXXXXX)"
mkdir "$work/raw"
python -B -m server.prime.rest_hold --public-data-only paths > "$work/dev.lst"
rsync -r --max-size=1000000 --files-from="$work/dev.lst" \
  rsync://ultrasuite-rsync.inf.ed.ac.uk/tal-corpus/TaL80/core/ "$work/raw/"
python -B -m server.prime.rest_hold --public-data-only --work "$work" prepare
```

For the existing cache use `work=/tmp/ls5k/rest-hold`. Verification requires only the Python standard library. It checks the index, attribution, exact file sets and SHA-256 of every crop. The index SHA-256 is `a4e7f0e60b83446e674eae60fafcdbb24dc8ff45ff0855ae32aa325dcf71b1f7`.

```sh
python -B -m server.prime.rest_hold --public-data-only --work "$work" verify
swiftc -O LipSyncApp/Timeline/MouthActivity.swift scripts/frozen_mouth.swift -o "$work/frozen"
"$work/frozen" "$work/dev/full" "$work/dev/edges" "$work/dev/closed"
```

Report the `blocked` field for original frames. The frozen copies and five-frame excerpts are separate synthetic and short-window checks. When comparing future rules, report genuine short silent-speech false rejections alongside non-speech passes. Count the people affected and keep the three overlapping denominators separate. Measure actual false text insertions with a decoder before claiming any improvement there.

## Source and handling

Manuel Sam Ribeiro, Jennifer Sanger, Jing-Xuan Zhang, Aciel Eshky, Alan Wrench, Korin Richmond and Steve Renals, [The Tongue and Lips Corpus](https://doi.org/10.1109/SLT48900.2021.9383619), 2021. The [corpus paper](https://ultrasuite.github.io/papers/tal_corpus_SLT2021.pdf#page=1) specifies [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/). Limit use to noncommercial research, preserve the credit, license and change notice in `SOURCE.txt`, and respect privacy rights. The derived filenames omit source identifiers and recording dates. Mouth images can still identify a person. Keep clips, path lists and any review images local, outside Git and app releases.
