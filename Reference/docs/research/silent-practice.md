# Optional silent practice

## Short trial

The original speaker confirmed that all 24 calibration clips were mouthed completely silently. The mode question in the [independent review](opus-review.md) is resolved. The clips can be reused. No extra enrollment is required for ordinary dictation.

**Learning → Practice** saves 16 optional takes. The quick fit used 18 original and 10 new clips. The other six original clips form a frequently reused check. The last six new clips were scored separately. During replay the reader received numbered mouth frames only. No personal vocabulary, past corrections, prompt list or language cleanup entered the top-one scores.

| Frozen Mac reader | Original check, 38 words | New check, 41 words | New sentences exactly right |
| --- | ---: | ---: | ---: |
| Stock | 6 errors | 29 errors | 1/6 |
| Personal | 3 | 14 | 2/6 |
| Research | 13 | 27 | 0/6 |
| Quick | 4 | 11 | 3/6 |

Quick used the TaL epoch 3 encoder, a rank-16 projection update at 0.00125 and four passes. Mean joint loss fell from 1.206 to 0.483 on training examples. Quick improved on new phrases but regressed by one word on the original check versus Personal. This small test supports manual comparison only. New practice clips can come from a single recording session, and model performance may differ under other conditions. The app pins the exported file digest and keeps frozen encoders separate from live projection updates.

## Storage and transfer

On the Mac, accepted attempts live in `~/Library/Application Support/LipSync/Practice-v1/session-N/take-I`. Each atomic save contains the 88×88 grayscale sequence, the wider 128×128 observations and metadata with the prompt, landmarks and times. The app stores interrupted tracking and retakes separately. Redo moves the previous take aside. A normal quit waits for an in-progress save. Closing a window before release can cancel the unfinished hold. The directory is excluded from system backup. A second copy on this disk protects against accidental changes, not disk failure.

For the explicitly authorized quick experiment, only 28 numbered native crops and labels were sent encrypted to a temporary Magical-Test worker. The worker decrypted those inputs for fitting. The 12 check clips, wider frames, camera metadata and full-face video were excluded. The returned weights were encrypted and verified locally. The training inputs and output were removed and the sandbox deleted. There is no automatic upload from the app.

To reproduce with a separate disposable worker certificate, run from the repository root after building the Mac target. Keep outputs private. Never use a personal packet for a public evaluation.

```sh
umask 077
server/.venv/bin/python server/prime/practice.py --quick --recipient session.crt --output batch.cms
# On the authorized worker after decrypting into fit/ beside base.pth and tal.pt
python prime/silent_curve.py --authorized-practice --base tal --size 28
# On the Mac after securely returning personal.pt
server/.venv/bin/python server/prime/practice.py --quick --evaluate personal.pt --output scores.json
```

The optional extended schedule has 71 + 71 new training prompts including the first 16, plus two separate 40-prompt evaluation sessions. A full refit adds the 18 original training clips. The six Quick check clips from Practice become training examples in that design. They can never serve as independent evaluation for the full refit. Omit `--quick` and use size 160 for that study. Eligibility requires a 5-point error rate improvement over the best baseline, a positive paired 95% bootstrap lower bound and improvement in both evaluation sessions. No automatic activation occurs.

## Public silent dose trial

The [public packer](../../server/prime/curve_pack.py) sampled 2, 5 or 10 utterances from each of 16 SoniSpeech training sessions. Evaluation used 8 utterances from each of 10 other sessions of the same speaker. No matching video or normalized prompt crossed the split. The [worker](../../server/prime/silent_curve.py) used the same four-pass recipe and a 6-way attention beam with CTC rescoring. These are word errors out of 1,143 words in 80 phrases.

| Starting encoder | 0 examples | 32 | 80 | 160 |
| --- | ---: | ---: | ---: | ---: |
| Stock | 845 | 615 | 586 | 533 |
| TaL epoch 3 | 899 | 673 | 612 | 557 |

The first 32 examples produced most of the measured reduction on this one speaker. At 160, stock plus adaptation still got only 1 of 80 complete sentences right. Even selecting the closest whole hypothesis among three with access to the correct answer leaves 482 errors. More people and better visual evidence remain important. The public speaker's adapter was never installed.
