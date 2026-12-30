# Model snapshot

[Get the private release](https://github.com/ParkerSm1th/lipsync/releases/tag/snapshot-2026-12-30) · [Choose and restore readers](../docs/MODELS.md) · [What worked](../docs/STATUS.md)

Keep [manifest.json](manifest.json) and [SHA256SUMS](SHA256SUMS) with the matching source tag. The manifest records the expected destination, size and SHA-256 for every file. The ZIPs live on the private release. From the checkout root, `python3 scripts/restore_models.py --list` shows the available groups without a download.

## Evidence saved with the code

Open [training.html](results/training.html) locally for the historical loss curves and public experiments. It is a static snapshot. In the JSON reports, errors count word edits and exact counts whole messages. Use the cohort and unit in each report. Several experiments reuse the same recordings, so adding their sample counts would overstate the amount of independent data.

| Question | Archived reports | Method |
| --- | --- | --- |
| Does a personal projection generalize across video sources? | [5,000 paired clips](results/paired-5000.json), [cleanup decisions](results/cleanup-agreement.json) | [Input sources and scoring](../docs/research/paired-5000.md) |
| Do public training changes carry over to the Mac? | [Mac fit comparison](results/mac-priors.json), [base](results/base-depth-scores.json), [weighted](results/weighted-depth-scores.json) | [Native reader experiments](../docs/research/reader-progress.md) |
| Can we adapt to a different speaker? | [Development](results/base-dev-scores.json), [test](results/base-test-scores.json), [unit prediction](results/unit-scores.json), [feature scaling](results/hidden-units.json) | [Clean prior](../docs/research/clean-prior.md), [scaling study](../docs/research/visual-style.md) |
| Does each new confirmed example help? | [24 to 192 training prompts](results/stream-192.json) | [Streaming experiment](../docs/research/stream-adaptation.md) |
| What happens when a saved message changes? | [Previous policy](results/anchor-changes.json), [new name check](results/vocative-changes.json) | [Contrast pairs](../docs/research/contrast-pairs.md) |
| How sensitive is matching to the number of corrections? | Development [full](results/risk-vocative-dev-all.json) and [quarter](results/risk-vocative-dev-quarter.json), test [full](results/risk-vocative-test-all.json) and [quarter](results/risk-vocative-test-quarter.json) | [Memory safety](../server/prime/memory_safety.py) |

The aggregate reports do not include user recordings or a dump of saved phrases. The private release contains learned speaker weights. Treat access to the repository as access to those files.
