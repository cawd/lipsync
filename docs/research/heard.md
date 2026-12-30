# HearD silent-webcam transfer check

[Stock](https://huggingface.co/eschmechel/auto-avsr-lrs3-vsr-int8-onnx/tree/9359b251b8d9b8e2d63bada99013bb92eee3b087) and [finetuned-v1](https://huggingface.co/eschmechel/auto-avsr-lrs3-vsr-int8-onnx/tree/397241eb133cae2ce692a8752eebc0f6359e936d) are matched ONNX exports of Auto-AVSR with dynamic int8 quantization. The [model card](https://huggingface.co/eschmechel/auto-avsr-lrs3-vsr-int8-onnx/blob/397241eb133cae2ce692a8752eebc0f6359e936d/README.md) restricts both to noncommercial research. Keep them outside app releases. The authors describe their source camera recordings as private. This comparison only uses their public model exports and separately licensed public test clips.

The authors adapted the model on one person's silently mouthed laptop recordings, with 143 training and 16 validation clips. They averaged the adapted and original parameters equally. They used the second speaker's results to choose the blend, so their reported improvement alone cannot establish generalization. The goal here is to measure both releases on identical public input from other speakers.

## Run on an isolated public worker

Use Python 3.11 or newer. Upload [heard_eval.py](../../server/prime/heard_eval.py) and mount a directory containing one JSON array of objects with `id` and `reference`, alongside `<id>.gray` clips. Each file is 5–500 frames of unsigned 8-bit grayscale pixels at 88 × 88 and 25 fps. No audio is read. An example with the [LipType importer](../../scripts/liptype_eval.py) follows.

```sh
python -m pip install numpy onnxruntime
python -u heard_eval.py --public-data-only --models /work/heard --download \
    --data /work/liptype/manifest.json --allow-missing \
    --json /work/heard-liptype.json --threads 4
```

The initial download is about 407 MB. The script verifies both model hashes and the shared vocabulary. Omit `--download` to run offline with that cache. The default CPU provider handles all int8 operations. A worker with `onnxruntime-gpu` can request `--provider cuda`. Unsupported operators may run on the CPU, and a failure to initialize the CUDA provider stops the run.

- The script feeds identical normalized pixels to both readers. It collapses repeats in each greedy CTC path, then removes blank and end tokens. It applies no hints, correction history or language model. The original crops may differ from HearD's documented face alignment.
- Full-manifest scoring with `--allow-missing` counts failed tracking as deleting all reference words. To measure recognition conditional on tracking, pass `--data /work/liptype/valid.json` and omit that flag. Results on these two populations are separate metrics.
- Each report includes a digest covering ordered IDs, references and pixels, provider details, word and sentence counts, and the number of clips helped and hurt. Positive `gain_pp` means fewer word errors per 100 reference words with the tuned model. `--predictions` adds public outputs by ID to the JSON for auditing. Report the repeated-prompt conditions separately from unconstrained speech.
- Compare these two models to each other first. Existing LipSync results with attention search or cleanup use a different decoder. The reported time covers replay calls and token decoding, including first-use overhead. It excludes camera startup and model load.
