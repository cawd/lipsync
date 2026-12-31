# SoniSpeech research subset

Public noncommercial research only, licensed CC BY-NC 4.0. See the generated SOURCE.txt for credit, source, transformations and session IDs.

The 16 selected sessions are the silent_train sessions in Cornell's SoniSpeech_01_of_09.zip excluding 032, 044, 094 and 125. Those four sessions were previously sampled for the 48-clip training pilot. The original scratch file `tail` contained the compressed directory index. The selected.json rows contain the uncompressed MP4 start offset and length, transcript length, and the MP4 and transcript CRC-32 values from the ZIP index. grab.py fetches only the MP4 and following transcript entry via byte ranges, verifies both CRCs, and checks the embedded ZIP filename for the correct training partition. It does not fetch session audio. The fetcher prints SHA-256 digests of the fetched ranges.

To reproduce in a separate scratch directory, copy grab.py, build.py, run.py, verify.py and selected.json into a subdirectory named prime-work alongside an unused output path named prime-train. Set `LIPSYNC_REPO` to the absolute repository path. Run the following from the new prime-work directory on this Mac. Required exclusion manifests and crops are in /tmp/ls5k/soni, /tmp/ls-soni-test, /tmp/ls-soni-fit and /tmp/ls-fullface. build.py uses the installed project’s native cropper and timeline. The archived Extract.swift contains the exact video reader used.

```sh
export PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=/tmp/ls-wild/python
PY="${LIPSYNC_REPO:?Set LIPSYNC_REPO to the absolute checkout path}/server/.venv/bin/python"
"$PY" grab.py
"$PY" build.py
"$PY" run.py
"$PY" verify.py 400
"$PY" run.py remainder
"$PY" verify.py 800
```

The first pass selects the 405 shortest eligible utterances as a quick pilot. The remainder fills the same manifest with all eligible utterances across the selected sessions. verified-405.json and verified-800.json are snapshots whose .gray filenames resolve in the sibling prime-train directory. All samples come from the same public speaker.
