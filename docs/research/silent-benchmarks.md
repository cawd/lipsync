# Testing silent speech on the Mac

25 December 2026 · M1 Pro · release build · no microphone or network inference

The practical problem is still recognition. A language model limited to three candidate sentences cannot restore a word that is missing from all three. Replaying corrections separately is important because the user can save an exact example that the visual index will later recognize.

## What the measurements mean

The Mac study reads uncompressed 88 × 88 grayscale frames at 25 fps through the MLX encoder and the Core ML joint search. The external path bypasses personal vocabulary, replay and correction lookup. Reference words are used only to calculate scores after prediction. The bundled projection may contain earlier personalization. An explicit stock export provides the unadapted baseline.

An error is one insertion, deletion or substitution after lowercasing and splitting at every non-letter or non-number. This also splits contractions. Numbers below are local diagnostics, unsuitable for comparison with papers using other tokenizers. Best of three is the lowest error among the three outputs for each clip with access to the reference. It is an optimistic bound, unavailable to the app.

[WildVSR](https://github.com/YasserdahouML/VSR_test_set) supplies real-world footage of people speaking aloud. The study reads only video and center-crops the 96-pixel mouth clips. IDs 0000 to 0470 by tens formed a 48-clip development group. IDs 1600 to 2790 by tens formed the next 120. These are disjoint clips. The metadata does not establish speaker separation. The 120 were later examined to diagnose a cleanup regression and must now be treated as development data.

* In the first group the release search made 319 errors in 883 reference words. Mirroring and averaging encoder outputs cut that to 309 but raised the private lighting score from 14 to 19 errors. Changing the CTC weight to 0.02 or 0.3 resulted in 315 and 319 errors. Adding a 0.45 token reward yielded 316. No search change shipped.
* On 120 additional videos, the raw reader made 844 errors in 2,266 words, with 6 exact messages. The best of three still had 757 errors. On frozen beams, the revised cleaner saved one word and one sentence, with variability under GPU load. Earlier trials included a one-word regression where a word was split and respelled. Cleanup now requires identical letters when joining or splitting words, and preserves agreement between readings when the other alternative differs elsewhere.
* On [TaL80](https://ultrasuite.github.io/data/tal_corpus/) speaker 01fi the reader made 167 errors in 191 words. On 03mn it made 180 in 194. Each contributed 17 genuinely silent clips. The dedicated lip camera is a substantial change in input geometry. The importer pads the vertical edges and samples at 25 fps. The [research release](https://www.research.ed.ac.uk/en/publications/tal-a-synchronised-multi-speaker-corpus-of-ultrasound-tongue-imag/) is CC BY-NC 4.0.

## Low light and genuinely silent video

A separate group used the 48 darkest starts among 1,100 WildVSR videos with IDs 0500 through 1599, ranked by the average luma of the first five frames before loading transcripts. Mean full-clip luma was 65.4 for the playable subset and 114.2 for the earlier 120, on a 0 to 255 scale. The final build made 319 errors in 788 words (40.5%), with 8 exact messages. Cleanup had no net effect and the best of three still had 285 errors. One 395-frame video exceeded the app’s 375-frame limit. It counted as a full deletion.

The [SoniSpeech release](https://doi.org/10.7298/xjjr-9m85) includes full-face silent recordings. We used 48 training utterances from sessions 032, 044, 094 and 125. All 24 evaluation utterances from sessions 005, 008 and 011 came from the **same speaker**, with no shared normalized transcript or identical video across the two groups. The native Vision cropper tracked 6,284 of 6,285 sampled training frames and all 2,952 evaluation frames. Tracking a mouth successfully does not guarantee a correct reading.

Four fixed passes with a rank-eight projection adapter at a learning rate of 0.0015 reduced word errors from 268 to 217 out of 347 words (77.2% to 62.5%) on that speaker. Neither model read a complete evaluation sentence exactly. Cleanup had no effect on this comparison. The adapted model made 35 errors on the personal lighting check, versus 14 for the installed personal model. It stays separate from app weights.

We also started from that public speaker adapter and continued with the same four passes on 18 personal calibration clips and 14 earlier corrections. This staged fit made 31 errors before cleanup and 32 afterward in the 190-word lighting check. It improved the newer two-clip check by just one word. The installed model remained in place.

Credit goes to Ruidong Zhang, Jiacheng Liu, François Guimbretière and Cheng Zhang, 2026. The [noncommercial license](https://creativecommons.org/licenses/by-nc/4.0/) applies. The importer extracts timed video, resamples to 25 fps, aligns the mouth and converts to grayscale. Source attribution accompanies the test data and the research model.

## Personal checks

Six reserved sentences were scored in their original form and with simulated dim, bright, flat and side lighting. They contain **38 distinct word positions repeated five times**. The six have participated in model selection. Exposure simulation cannot reproduce sensor noise, motion blur or tracking loss. The native stock projection made 34 errors across the 190 positions. The active personal projection made 14 and got 24 out of 30 versions exactly right.

Three light-augmentation schedules were compared on a development subset of historical corrections before refitting on 18 training prompts and 14 earlier corrections. The selected candidate made 19 native errors across the five conditions, so it was rejected. Three parameter interpolations made 16, 18 and 18. Changing precision from six bits to eight or FP16 also failed to reduce the active model's 14 errors. A separate one- and two-pass refinement using all 16 feedback items tied or lost to the incumbent on the trainer's six-sentence gate. No new projection was activated.

The two newer feedback examples were separate from the original light study. The active model made 8 errors in 17 words before any replay or personal hints, getting one entire message correct and missing much of the other. Other configurations helped the difficult example at the expense of the lighting check. These two examples are now development data too. A future accuracy claim needs a new recording session.

With hints, visual memory and cleanup enabled, the final build read 19 of 24 calibration messages exactly and reproduced all 15 saved corrections. These are replay results. The separate name check excluded the tested recording from its own lookup and matched five of five introductions and five of five isolated names, with zero false matches in 72 unrelated windows.

## Reproduce

Use the existing model environment and signed Mac build described in the [main setup](../../README.md). The public datasets have their own terms. Keep the noncommercial experiments separate from released models. Do not commit video, labels or derived weights.

```bash
work=$(mktemp -d)
reader="$HOME/Applications/LipSync.app/Contents/MacOS/LipSync"
py="$PWD/server/.venv/bin/python"
uv pip install --target "$work/packages" av==19.1.0
export PYTHONPATH="$work/packages"
curl -fL 'https://drive.usercontent.google.com/download?id=1EUx-KffQSLQE5uc5MZaeHKQEZNeHdBwP&export=download&confirm=t' -o "$work/wild.zip"
"$py" scripts/import-wildvsr.py "$work/wild.zip" "$work/wild"
"$py" scripts/import-wildvsr.py --dim "$work/wild.zip" "$work/low"
LIPSYNC_POLICIES=original,blend,alignment,attention,length LIPSYNC_BENCHMARK="$work/wild/dev" "$reader" --study-reader
LIPSYNC_BENCHMARK="$work/wild/test" "$reader" --study-reader
LIPSYNC_BENCHMARK="$work/low/dim" "$reader" --study-reader
for id in 01fi 03mn; do
    mkdir "$work/$id"
    rsync -r --include='*_sil.mp4' --include='*_sil.txt' --include='*_xsil.mp4' --include='*_xsil.txt' --exclude='*' "rsync://ultrasuite-rsync.inf.ed.ac.uk/tal-corpus/TaL80/core/$id/" "$work/$id/"
    "$py" scripts/import-tal.py "$work/$id" "$work/$id-input"
    LIPSYNC_BENCHMARK="$work/$id-input" "$reader" --study-reader
done
"$py" scripts/import-sonispeech.py --test "$work/test"
"$py" scripts/import-sonispeech.py --train "$work/train"
"$py" server/silent_study.py "$work/train" "$work/test" "$work/weights"
for model in stock silent; do
    LIPSYNC_STUDY_PROJECTION="$work/weights/$model.bin" LIPSYNC_BENCHMARK="$work/test" "$reader" --study-reader
done
xcrun swiftc -O -parse-as-library LipSyncApp/Decoding/{LipDecoder,LocalCleanup}.swift scripts/check-cleaner.swift -o "$work/cleaner"
"$work/cleaner"
```

Each input directory pairs a JSON array in `manifest.json` with one `<id>.gray` file per row. Rows contain `id` and `reference`. A missing file counts as a complete deletion. The tool reports missing files and empty decoder outputs separately. Only the optional `LIPSYNC_PRINT_BEAMS=1` flag prints predicted text. Keep it off for personal data.

The [lighting study](../../server/light_study.py) needs the historical local calibration archive, the first fourteen feedback examples and a prior compatible model directory. It writes a private trial directory and aggregate report without publishing an adapter. The synthetic [cleanup check](../../scripts/check-cleaner.swift) presents each pair in both orders. That probes the chooser when the right answer is already available. The final standalone run corrected 7 of 12 errors with zero changes to 12 correct readings. An earlier run under heavy load corrected just 3. The model has 450 ms before the first reading wins by default.
