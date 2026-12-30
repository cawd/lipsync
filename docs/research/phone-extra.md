# LipType P7 tracking diagnostic

26 December 2026 · Local public-data research · Video only

**Apple Vision tracked 8 of 21 P7 takes. A bounded retry recovered ten more without changing any of the original eight crops.** This is one Android phone participant reading prompts already represented in the [867-clip benchmark](public-pool.md). Keep the cohorts separate. The diagnostic measures tracking coverage. Identifying the failure mode on P7 makes the retry exploratory. No recognition output informed selection, exclusions or preprocessing.

| Nominal references | Full takes / words | Native tracked | With retry | Still missing |
| --- | ---: | ---: | ---: | ---: |
| LRS | 14 / 87 | 7 / 44 | 12 / 72 | 2 / 15 |
| Everyday | 7 / 37 | 1 / 5 | 6 / 30 | 1 / 7 |
| All | 21 / 124 | 8 / 49 | 18 / 102 | 3 / 22 |

Use every reference for the primary result. Count absent tracks as empty predictions, as in the [original scoring policy](../../server/prime/liptype_score.py). That implies at least 75 deletions for native and 22 with retry, even given perfect recognition on all tracked clips. Report conditional performance separately. Never feed filenames, reference text or phrase lists into a reader. Keep this diagnostic out of training, enrollment and model selection.

## Source and exclusions

[Pandey and Arif, CHI 2021, §§6.4–6.7](https://www.asarif.com/pub/Pandey_CHI2021_LipType.pdf#page=9) describe Android front cameras and prompted articulation without sound. The release lacks independent per-take transcripts and a confirmed handset model for these takes. [Page 2](https://www.asarif.com/pub/Pandey_CHI2021_LipType.pdf#page=2) invites research and development. The [public ZIP](https://www.asarif.com/resources/LipType_Data.zip) has no separate dataset license or explicit redistribution terms in its README. Keep the files, crops and labels local. Only aggregate findings and reproduction code belong in the repository.

The [importer](../../server/prime/phone_extra.py) checked the pinned ZIP directory, README and prior inventory. It reproduced all 867 old IDs and nominal references unchanged. Across 4,320 MP4 members, it grouped by size and CRC32 before exclusions. Retain two or three identical copies only when participant, version and phrase agree. Reject empty files, GRID, keys with conflicting siblings and keys with over three filenames. The 71 surviving groups include 47 from IDs represented in the prior set. The remaining 56 members produced 24 unique files after every member passed a ZIP CRC and within-group SHA-256 comparison. All 24 decoded upright at 600 × 800, with no display rotation or mirroring.

* **P6 quarantined.** All 30 nonempty groups with conflicting nominal keys were under P6, including 25 with GRID conflicts. The three internally unanimous candidates lasted only 0.60, 0.84 and 0.80 s on the 25 Hz timeline. Each falls below the shortest prior tracked instance of the same prompt and below a third of its median. These facts leave too much uncertainty about completeness.
* **P7 retained as one group.** All 21 prompts recur in the prior benchmark. Nominal labels follow the [existing importer](../../scripts/liptype_eval.py), matching zero-based filename phrase numbers to one-based README positions within the same version. Only the release IDs and file membership are disjoint. Identity across other datasets and prior exposure of any pretrained model cannot be established.

The original benchmark used MediaPipe. This audit used the [offline native cropper](../../scripts/crop-evaluation.swift) and [production timeline](../../LipSyncApp/Timeline/FrameTimeline.swift). All 866 available old crops matched the pinned SHA-256 inventory. The new crops, including the quarantined three, had no exact matches to one another or the old crops. A secondary screen compared changes in 11 × 11 block means at 16 time points with global brightness removed, allowing mirroring and one bin of lag. Peak normalized correlation with an old crop was 0.353 originally and 0.365 with the retry. Within the candidate pool the maximum was 0.527. The 0.85 review threshold is a heuristic. Missing tracks cannot be compared this way, and different crops or edits could hide a match.

## What failed

A square-root brightness lift for landmark detection recovered none of the 13 failed takes. With native brightness, a separate diagnostic sampled the first slot and every tenth slot thereafter on these takes. Of 136 probes, 53 passed, three lacked a face detection and 80 would have placed the lower edge of the crop outside the image. The median overshoot on those 80 was 21 source pixels. Subsampling changes the previous frame used for smoothing, so these are diagnostic counts.

A temporary copy of [MouthCropper.swift](../../LipSyncApp/Capture/MouthCropper.swift) changed only two checks on the retry. For the axis-aligned square enclosing the rotated 88 × 88 crop, let `r = 43.5 * (abs(dx) + abs(dy))` in source pixels. Require `center.y + 0.75 * r < height - 1` and every outer lip landmark at least five source pixels above the bottom. The center uses a top-left origin. Vision contour points already use bottom-left source pixels, so the second check is `point.y >= 5`. Keep the side, top, eye-distance, face continuity and tracking-gap rules unchanged. The existing sampler repeats the last available edge pixel outside the image. The one-eighth limit refers to the enclosing square's **height**. The fraction of repeated output pixels varies with rotation. Landmark estimates can be wrong. This cannot reconstruct a missing lip.

Retry only after a native clip fails. Ten retries supplied all 931 sampled frames with genuine tracks and required no timeline fills. The original eight files remain byte-identical. No app files were changed. The separate smoothed patch renderer still enforces its own boundary check.

## Reproduction

Use a private work directory outside the repository on an Apple Silicon Mac with Swift and NumPy. Supply the existing 867-clip benchmark with its inventory. The initial run requests 14,736,275 bytes from the public ZIP, including member headers, directory and README. The utility decodes only the video track. Keep the work directory private because cached source members may contain other streams.

```sh
server/.venv/bin/python -B server/prime/phone_extra.py --public-data-only prepare "$WORK" --benchmark "$LIPTYPE" --edge
server/.venv/bin/python -B server/prime/phone_extra.py --public-data-only verify "$WORK/phone-extra"
server/.venv/bin/python -B server/prime/phone_extra.py --public-data-only verify "$WORK/phone-extra-edge" --edge
```

Both output folders include the identical 21-row manifest, a tracked-only manifest, a source notice and only the available gray tracks. The native archive is for local reuse. Preparation checks exact source and output hashes from macOS 27.4 build 26D5036l and Swift 6.4.4. A different Vision runtime or modified source may require a separate audit. Verification of an already-prepared directory needs only Python and the repository code.
