# What the GPU pilot changed

The experiment compares model outputs with written references. Word error counts include substitutions, insertions and deletions. Lower is better. Results from different decoders and recording conditions are separate comparisons. The app's personal weights did not enter the GPU experiments.

## Speaker transfer

| GPU test | Reference words | Stock errors | Tuned errors | Stock exact | Tuned exact |
| --- | ---: | ---: | ---: | ---: | ---: |
| SoniSpeech, same speaker, 650 clips | 9,665 | 7,141 | 3,394 | 1 | 28 |
| TaL, one clip each from 82 other speakers | 933 | 755 | 791 | 0 | 0 |
| TaL, 101 clips from 12 reserved speakers, multi-speaker training | 812 | 701 | 595 | 0 | 0 |

All three rows use greedy CTC. The first two use the same checkpoint, trained on 1,248 silent clips from one speaker. It helped substantially on new sessions from that speaker. Error increased on the TaL sample. The data also differ in camera placement, framing and prompts, so this comparison cannot isolate speaker identity as the cause.

The second study restarted from the original stock model. We reserved the 82 earlier pilot recordings and excluded their prompts. From the remaining material, 555 clips from 58 speakers went into training. Another 97 clips from 12 different speakers were used to select among three schedules. The last 101 clips are from 12 other speakers. No video, speaker or normalized prompt crossed these three splits. The source recordings also appear in the 5,000-clip benchmark, which used different models.

On the 101-clip test, 65 clips improved, 10 got worse and 26 were unchanged. Word error fell by 13.1 percentage points. A paired bootstrap over the 12 speakers gives a 95% interval of about 10.2 to 16.3 points of improvement conditional on this sample. Absolute error remained high. With six-way attention beam search and CTC rescoring on the same inputs, the stock and selected model made 765 and 608 errors respectively. The selected model got one full sentence right. Choosing the best whole candidate among the top three using the true answer would still leave 575 errors. A ranker alone has limited room to help here.

## Choosing a checkpoint

[Stock](https://app.primeintellect.ai/dashboard/evaluations/azym3p3c5kpts7b486iwjibm) made 593 errors on 761 development words. [Standard training](https://app.primeintellect.ai/dashboard/evaluations/xb46yfomnsx39tmdkjmsaijm) reached 476, [expected word error training](https://app.primeintellect.ai/dashboard/evaluations/vhubt9lno4s2m24zh7l8ofep) reached 481 and [mirroring plus time masking](https://app.primeintellect.ai/dashboard/evaluations/fv94ob1uwlr8v236br40qiyy) reached 473. The last trial also used a higher learning rate, so the gain cannot be attributed to augmentation alone. Averaging the best weights from two or three trials gave 476 errors. The selected checkpoint was the third pass of the mirrored trial. Later passes kept reducing training loss and increased validation errors.

The Prime links require access to Magical-Test. They score external predictions with partial credit. Each clip receives one minus the proportion of word errors, floored at zero. The mean of those rewards gives equal weight to short and long clips. Corpus word error rate weights by reference length. Model choice used total word errors with validation loss as a tie-breaker.

## Transfer from silent pretraining

The [fourth trial](https://app.primeintellect.ai/dashboard/evaluations/z7hjh8r16aqn1ncq1d7qwz8r) initialized all 12 blocks and the projection with the selected SoniSpeech checkpoint. The original 1,248 training prompts had no normalized matches with the TaL validation or test prompts. Its best pass made 485 errors on 761 development words. It missed the 473-error cutoff and did not run on the reserved speakers.

This study cannot tell us how reliably the model handles messages from a laptop webcam. The strongest next test would use naturally silent messages from multiple laptop-camera sessions with full sentences and names kept out of training. Switching from audible speech to silent mouthing also changes how people articulate, as reported in [Petridis et al.](https://arxiv.org/abs/1802.06399).

## Mac release

The independent Mac benchmark verified 5,000 paired clips, 75,114 reference words. Stock made 38,716 errors after the original cleanup. The frozen personal projection made 38,579. In a separate replay of the personal output, the optional fluency scorer eliminated 28 additional errors and added four exact sentences. It helped 36 clips and hurt 12, averaging 6 ms over all clips. This is a small change. These public results do not estimate a specific user's silent dictation accuracy.

The Mac retains the personal projection. The release includes the bounded local fluency check and native validation before publishing a new adapter. The research data and GPU weights stay outside the app. See the [training guide](../../server/prime/README.md) for data sources, permissions, scoring and replay steps.
