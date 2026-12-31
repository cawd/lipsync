# How many verified messages does a reader need?

This is a research simulation for an update **after explicit confirmation or correction**. There is no new request for practice. The [pinned chronological inventory](chronological-dose.md) uses the existing public SoniSpeech specialist training data. Its 1,248 silent recordings of **one** person have labels from prompts. The chronology is session number and cue start. These are not physical timestamps or errors a user elected to correct. The two test cohorts are previously examined, with separate recording sessions and whole prompts. Neither the Mac app nor user data participates.

## Fixed comparison

[Stream adaptation](../../server/prime/stream_adaptation.py) starts with the untouched stock model. Every incremental arm takes the first 24 silent examples in session order, with the existing projection plus query and value fit. The first 24 come from **one session**, unlike the earlier smoothed support across four. Features are precomputed in groups ending on 24-example boundaries using frozen batch statistics. Look at whole-group checkpoints. Later examples never change earlier weights, the epochs' order or a checkpoint's features.

Use four single-sample AdamW steps per added message, keeping optimizer state. Learning rates are 0.00125 for the rank-16 projection and 0.00025 for rank-four query and value updates across all twelve visual encoder blocks. Seed 42. The original decoder, joint CTC and attention loss, beam six, and output graph are fixed. No language cleanup, hints, memory or query adaptation.

* **Fresh** takes all four steps on the new message.
* **Replay** draws two different previous labels at random, then alternates earlier and new, ending on the new example.
* **Repeat** continues shuffling the original 24 over the same number of steps.
* **Refit** trains from stock on the entire prefix for four shuffled passes, using the same number of steps per checkpoint. Refitting every time would multiply total work.

First measure 24, 48, 96 and 192 fresh and replay. At 192 compare both with Repeat and Refit, including same-session and later-session contributions. The main test is Replay at 192 versus 24 and the repeated control. Require fewer errors than both without a net loss of exact phrases on both the 300 short and 200 other messages. Test whether replay also beats Fresh, and quantify the price of streaming compared with Refit. Do not claim any advantage for replay if the evidence only supports adding more data. Continue to 384, 768 and 1,248 only for a method that beats enrollment and the repeated control. Both sets are different sessions of the same speaker. Keep responses for each comparison paired. Require the same 24-example predictions from both schedules on the same hardware. Compare historical 1,248-specialist scores separately because the training layers and views differ.

## Scope

This is a best case for learning from ordinary use. Prompts, recording behavior, number of words per recording and frequency of confirmation all differ from everyday dictation. Measure error and exact rates, fit duration separately from end-to-end latency, and compare unaltered predictions on every clip. Do not send any held labels to the worker. A promising result warrants a separate private test in isolation before enabling an app update.

## Recovered results through 192 distinct examples

[Aggregate scores and paired comparisons](../../models/results/stream-192.json) from the stock model, one public speaker, seed 42, A100. Both schedules reproduced the same initial prediction set. Each entry shows **word errors (exact messages)**. Test recordings stay fixed as more training prompts arrive.

| Training prefix and policy | 300 later messages, 2,426 words | 200 other messages, 2,866 words |
| --- | ---: | ---: |
| Initial 24 | 1,492 (18) | 1,510 (4) |
| Fresh 48 | 1,365 (26) | 1,414 (8) |
| Replay 48 | 1,318 (24) | 1,272 (5) |
| Fresh 96 | 1,174 (33) | 1,157 (11) |
| Replay 96 | 1,159 (35) | 1,180 (11) |
| Repeat the first 24 for 768 steps | 1,496 (15) | 1,614 (4) |
| Fresh 192 | 1,158 (43) | 1,129 (15) |
| Replay 192 | 1,020 (40) | 1,100 (11) |
| Full refit on 192 | 1,012 (42) | 1,061 (15) |

Replay at 192 reduced WER from 61.5% to 42.0% on later messages and from 52.7% to 38.4% on the second set. Relative to the initial fit, 171 later messages improved, 52 worsened and 77 tied. The other set had 127 improvements, 39 regressions and 34 ties. More distinct verified examples helped on both panels. Reusing only the original examples with the same number of optimizer steps did not.

Both incremental schedules cleared the enrollment and repeated-example checks. Replay made fewer word errors than Fresh on both panels at 192, but Fresh got more whole messages right. The full refit achieved the fewest word errors. There is no clear universal winner. Keep the stronger offline comparison and check other speakers before changing the app. No deployable intermediate weights were retained for this simulation. The archived single-speaker epoch-five model came from a different training run.

### Reproducing the early comparison

The public-only [worker](../../server/prime/stream_adaptation.py) expects a prepared research directory with the pinned base and tokenizer, the [ordered training corpus](chronological-dose.md), and both blind query panels. Run these commands inside that directory on a CUDA worker with a fresh output directory as the working directory. Use the same device for both query sets. Each arm produces two JSON files.

```sh
export PYTHONPATH="$PWD/prime:$PWD" OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 MKL_NUM_THREADS=1
for arm in fresh replay repeat refit; do
  python -Bu prime/stream_adaptation.py --public-data-only --base stock --arm "$arm" --phase early
done
```

Bring the eight files to a new local folder and run the [scorer](../../server/prime/stream_scores.py) from the repository root. Set `PREDICTIONS` to that folder and `PUBLIC_CACHE` to the original benchmark root containing the held-out references. Keep those references off the worker.

```sh
server/.venv/bin/python -B server/prime/stream_scores.py --public-data-only \
  --base stock --folder "$PREDICTIONS" --root "$PUBLIC_CACHE"
```
