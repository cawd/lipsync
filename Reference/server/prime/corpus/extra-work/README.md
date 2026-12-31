# Additional SoniSpeech public training clips

Source and transformation details are in the generated SOURCE.txt. Public noncommercial research under CC BY-NC 4.0 only.

select_sessions.py inspects the central directory of SoniSpeech_02_of_09.zip and selects the eight lowest-numbered silent_train sessions in this archive. It rejects any training session previously used in the 800 or 48 training subsets. grab.py uses HTTP ranges to fetch only the MP4 and transcript entry and checks the ZIP filename and CRC-32 checksums. The fetcher prints SHA-256 digests of the source ranges. build.py compiles the local project’s SoniSpeech native AVAssetReader script, MouthCropper and FrameTimeline. Extract.swift records the reader source. run.py checks IDs, normalized references and hashes of each cropped video against all earlier training and evaluation clips. verify.py independently verifies the generated IDs, references, lengths and crop digests.

To reproduce without touching existing results, copy the Python scripts to a separate scratch directory. Include a sibling prime-work/selected.json from the first 800 and choose an unused sibling prime-extra directory path. The previous manifests and crops under /tmp/ls5k/{soni,prime-train}, /tmp/ls-soni-test, /tmp/ls-soni-fit and /tmp/ls-fullface must be present. Set `LIPSYNC_REPO` to the absolute repository path. Run the commands below in the scratch directory on this Mac.

```sh
export PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=/tmp/ls-wild/python
PY="${LIPSYNC_REPO:?Set LIPSYNC_REPO to the absolute checkout path}/server/.venv/bin/python"
"$PY" select_sessions.py
"$PY" build.py
"$PY" grab.py
"$PY" run.py
"$PY" verify.py 400
```
