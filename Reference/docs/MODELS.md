# Model inventory and recovery

[Private GitHub release](https://github.com/ParkerSm1th/lipsync/releases/tag/snapshot-2026-12-30) · [Exact files and SHA-256s](../models/manifest.json) · [Archive checksums](../models/SHA256SUMS) · [Accuracy and limitations](STATUS.md)

The December 30, 2026 release has **57 files in 15 ZIPs, 9.24 GB** plus two small verification files. A normal clone contains the code, hashes, results and documentation. Pick the packages you need. Keep this repository and its assets private. Several weights encode speaker-specific training, including the native app exports.

## Restore a checkout

Use an Apple silicon Mac with Git, Python 3 and the GitHub CLI. The CLI needs read access to this private repository. Sign in with `gh auth login` if necessary. The training source is pinned as a Git submodule. For an existing checkout run `git submodule update --init --recursive`.

```sh
git clone --recurse-submodules --branch snapshot-2026-12-30 https://github.com/ParkerSm1th/lipsync.git
cd lipsync
python3 scripts/restore_models.py --list
python3 scripts/restore_models.py mac personal
python3 scripts/restore_models.py mac personal --check
```

The tagged checkout is a frozen reference. Use `main` for development. The last two commands above restore and verify about 705 MB. For just the packaged Mac app, choose `mac` alone (348 MB). For the phone or the Python server add the relevant packages.

```sh
python3 scripts/restore_models.py iphone
python3 scripts/restore_models.py stock
```

To keep a complete second copy away from the working tree, choose a new directory on a local filesystem that supports hard links. Allow at least 12 GB of free space. These commands do not open the camera or change the installed app.

```sh
dest="$HOME/LipSync-2026-12-30"
python3 scripts/restore_models.py all --root "$dest"
python3 scripts/restore_models.py all --root "$dest" --check
```

The [restorer](../scripts/restore_models.py) checks the ZIP's size and SHA-256 against the **checked-in manifest**, requires an exact file list, verifies every member, then installs missing files. It refuses linked paths and conflicting files. On a mismatch keep the newer file and use a clean checkout or a different `--root`. Matching files are reused. A failed download can be retried with the same command. `--check` is local and read-only. For offline recovery download the original ZIPs once, then supply `--archives /path/to/zips`. Keep original names.

## Which reader is which?

| Reader | Exact source | Behavior |
| --- | --- | --- |
| Bundled Mac | `mac` + automatic `shared` | Six-bit MLX encoder, Core ML attention decoder, token data, optional masked-language ranking. |
| iPhone | `iphone` + automatic `shared` | FP16 MLX and Core ML visual backends, one active at a time. |
| Personal | Bundled Mac plus `personal` → `Learning/projection.bin` | Uses the saved full FP16 projection over the bundled encoder. New accepted corrections can update it. |
| Research | `personal` → `Research/multiview3.safetensors` | Frozen public multi-speaker encoder, pass three. The corresponding training checkpoint is in `multiview`. |
| Quick | `personal` → `Research/quick-20261225/MacReader.safetensors` | Research plus a projection fitted to 28 silent examples. Frozen reader selected on the original Mac. |
| Stock | `stock` | Original Auto-AVSR PyTorch video model for the local server, training and export. |

**Why `mac` alone gives different results.** Both bundled MLX files contain the earlier projection saved in `Learning/history/20261225-181156/`. Their projection bytes match that historical payload. The newer Personal overlay replaces it. Its digest begins `f74c4dc12aaf`, identical to the archived `eval5k/personal.bin`. Decoder version, search, context and saved examples also affect results. The base checkpoint is a separate file.

### Recover the optional Mac readers

The personal ZIP stages a copy under `model-recovery/LipSync/` inside the restore root. The live location is `~/Library/Application Support/LipSync/`. Keep the original profile if available. For recovery on a **new** Mac with LipSync quit, copy the following files into the same relative locations under that live folder. Create missing parent folders and leave any existing files alone.

- `Research/multiview3.safetensors` and `Research/quick-20261225/MacReader.safetensors` enable the two frozen choices. [ResearchReader.swift](../LipSyncMac/ResearchReader.swift) checks their SHA-256s at load time.
- `Learning/projection.bin` and `Learning/parker/adapter.pt` form the matching Personal projection and training adapter. Preserve them as a pair. Other dated packets and trial fits are research history.
- `model-recovery/server/parker/adapter.pt` belongs to the separate Python speaker store. Keep it separate from the Mac worker's adapter.

Follow the [Mac guide](../README.md#mac-menu-bar-app) for signing and installation. Select a reader under **Model**. The default on a fresh installation is Personal. To test installed readers without inserting text, run the executable with `--check-readers` as shown in the [reader guide](../README.md#trying-the-research-checkpoint).

This archive recovers learned parameters. Individual recordings, visual examples, named corrections, phrase libraries, private scores per recording, preference files, API keys and signing identities stay off GitHub. Restoring weights cannot recreate retrieval or retrain from the original examples. Preserve the original local LipSync Application Support folder and server speaker data separately. Reuse the original signing identity on the same Mac. A new Mac needs its own permissions and signing setup.

## Research packages

| Package | Contents and caveats |
| --- | --- |
| `multiview`, `pooled`, `specialist` | Public epoch 3 multi-speaker, epoch 4 mixed silent and voiced, and epoch 5 single-person SoniSpeech readers. Each has a training packet and six-bit export. The specialist's success is speaker-specific. |
| `varied`, `clean`, `balanced`, `short` | Variation trial, two TaL weighting schemes with exclusions, and a 300-message conversational continuation. |
| `auxiliary` | Camera front end, projection, pause and speech-unit probes, an experimental language model and the 48-example projection study. |
| `fit-trials`, `export-trials` | Isolated private fit and export comparisons. These were never selected as the live reader. |

The release preserves the retained checkpoints. Some experiments kept measurements only. In particular, the [192-message simulation](research/stream-adaptation.md) produced predictions and aggregate comparisons without saving a deployable model. [Results](../models/results/) contain aggregate evidence. Raw evaluation material and bulk datasets are separate.

## Reproduce the environment

The snapshot used Apple silicon, Xcode 27.3, XcodeGen 2.49.1, MLX Swift 0.33.1 and Python 3.12.13. The [XcodeGen spec](../project.yml) pins MLX Swift. The [Auto-AVSR submodule](https://github.com/mpc001/auto_avsr/tree/182b62837773ab01052d4ac21ef1d2203ea7d267) supplies the matching architecture and tokenizer. The video checkpoint is `vsr_trlrs2lrs3vox2avsp_base.pth` with SHA-256 beginning `fbf7cd70ff1c`. To use the Mac training worker install the Python dependencies too.

```sh
brew install gh uv xcodegen
python3 scripts/restore_models.py stock mac iphone personal
./scripts/setup-model.sh
uv pip install --python server/.venv/bin/python -r server/requirements-snapshot-mac.txt
(cd server && LIPSYNC_TEST_MODEL=1 LIPSYNC_EXPORT_SMOKE=1 .venv/bin/python -m pytest -q)
./scripts/test-swift.sh
./scripts/test-mac.sh
node --test server/tests/*.cjs
./scripts/test-integration.sh --model
./scripts/test-on-device.sh
```

The Node tests need Node.js. The pinned [Mac evaluation environment](../server/requirements-snapshot-mac.txt) includes optional SciPy, PyAV, OpenCV and MLX dependencies. The Python server alone can use the smaller [model requirements](../server/requirements-model.txt). For native builds install Xcode's Metal toolchain. Regenerating exports from a different local speaker store changes the result. Use a separate checkout for research.

The original Mac's [read-only verifier](../server/prime/verify_overnight.py) also checks historical data, the installed bundle, fit identities and the overlays. It needs the original local datasets. Use the restore script's `--check` on other machines.

## Provenance and restrictions

The [pilot guide](../server/prime/README.md), [source inventory](research/silent-transfer-sources.md), [public pool](research/public-pool.md), [clean training split](research/clean-prior.md) and [paired evaluation](research/paired-5000.md) document inputs, exclusions and attributions. The research uses [SoniSpeech](https://doi.org/10.7298/xjjr-9m85) and [TaL](https://ultrasuite.github.io/data/tal_corpus/) under noncommercial terms. Keep this copy private for research. Confirm the rights for each source and derivative before any distribution or commercial use. No third-party video collection is bundled.
