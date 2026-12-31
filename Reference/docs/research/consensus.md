# Cross-reader word voting

**Keep the single-reader baseline.** Word voting reduced word error rate (WER)
against stock in all three transfer cohorts. It lost exact messages on two of
them, and clean alone was better on both metrics on TaL1. None of the four
cross-reader rules met the decision criterion. This replay gives no reason
to pay for running three readers in the app.

## Protocol frozen before scoring

Can readers with different initial weights correct one another on new messages?
The same rule runs for every person. The readers themselves have already seen
each person's support clips. There is no training or reader selection here.

Use only the matched stock-current, unbalanced clean and balanced clean attention
runs in that order. On transfer each gets the same 24 support clips per person
and the same adaptation budget. Use the TaL80 development panel first as a
separate four-clip check. Keep SoniSpeech reserve, SoniSpeech continuation and
TaL1 later days separate. The first two reuse one speaker. These public panels
have prior results, so this is exploratory even on the other corpus. Never open
the TaL80 test panel.

1. **Primary, vote 1.** Align the three first choices to stock's first choice
   with unit-cost word edit distance. Break backtrace ties by diagonal, deletion
   from stock, then insertion. Vote on each stock word, including deletion as
   an option. Vote on each intervening insertion as a complete sequence,
   including the empty sequence. Change stock only with a strict majority.
2. **Vote 3.** Repeat with each reader's first three distinct normalized choices.
   Split one vote per reader in rank proportions 4, 2, 1, renormalized when
   fewer choices exist. Keep stock without a strict majority.
3. **Medoid 1 and 3.** Choose a real candidate minimizing summed word edits
   against the corresponding votes above. Break ties by rank then reader
   order. Include an unweighted medoid of stock's own top three as a control.
4. **Oracles.** For each clip take the fewest edits among the three first
   choices, each individual top three, or all three lists together. These
   bounds use answers after the decisions. Report added exact matches and
   losses against stock separately from oracle coverage.

Compare total word errors and exact utterances with every single-reader first
choice. Count improved, worsened and tied changed utterances against stock.
To recommend the primary rule for further validation, require fewer word
errors and at least as many exact matches as each constituent in **each**
24-clip cohort. Report all prespecified alternatives regardless of outcome.
Do not fit constants, change the anchor or pick a rule per domain.

## What the rules actually produced

Each cell gives **WER in percent / exact utterances**. WER divides total
word edits by reference words. Exact means zero edits after the same case
folding and word extraction as [the evaluator](../../server/prime/evaluate.py).
Reserve has 200 clips and 2,866 reference words,
continuation has 300 and 2,426, and TaL1 has 82 and 851.

| Method | TaL80 dev¹ | Reserve | Continuation | TaL1 |
|---|---:|---:|---:|---:|
| Stock | 85.03 / 1 | 50.07 / 6 | 56.35 / 27 | 41.48 / 4 |
| Clean | 64.97 / 1 | 48.74 / 9 | 57.67 / 22 | 31.49 / 4 |
| Balanced | 67.35 / 1 | 51.12 / 5 | 58.70 / 22 | 33.14 / 3 |
| Stock medoid | 89.12 / 1 | 50.00 / 6 | 57.42 / 22 | 42.30 / 4 |
| **Vote 1** | 69.73 / 2 | 48.64 / 7 | 55.85 / 26 | 32.67 / 3 |
| Vote 3 | 70.41 / 3 | 48.57 / 7 | 55.65 / 23 | 32.90 / 3 |
| Medoid 1 | 65.31 / 2 | 49.69 / 7 | 56.31 / 26 | 31.37 / 3 |
| Medoid 3 | 69.05 / 1 | 48.50 / 8 | 56.80 / 24 | 30.90 / 5 |

¹ The four-clip TaL80 development check has 39 utterances, 294 words and
10 speakers. Its two stock prediction tables matched. All other columns
use the 24-clip fit. Clean means the unbalanced clean prior.

Vote 1 made 1,394, 1,355 and 278 word errors across the three transfer
cohorts, respectively. Against clean alone it saved three errors on reserve
but lost two exact messages. On continuation it saved 44 errors against
clean but lost one exact message against stock. On TaL1 it made ten more
errors and lost one exact message against clean. Medoid 3 beat clean on
TaL1 by five errors and one exact message. On continuation it made 11 more
errors and got three fewer messages exactly right than stock.

### Paired regressions

Only normalized changes against stock count in the first two columns.
The last two columns show Vote 1 minus a reader in WER percentage points
with 95% paired bootstrap intervals. Negative values favor voting.

| Cohort | Improved / hurt / tied | Exact gained / lost | vs stock | vs clean |
|---|---:|---:|---:|---:|
| TaL80 dev¹ | 24 / 3 / 6 | 1 / 0 | -15.31 [-23.20, -9.06] | 4.76 [0.00, 11.22] |
| Reserve | 56 / 44 / 39 | 2 / 1 | -1.43 [-3.42, 0.56] | -0.10 [-1.41, 0.95] |
| Continuation | 48 / 42 / 52 | 1 / 2 | -0.49 [-2.11, 1.08] | -1.81 [-3.38, -0.16] |
| TaL1 | 32 / 5 / 14 | 0 / 1 | -8.81 [-13.21, -6.19] | 1.18 [0.00, 2.74] |

Intervals use 10,000 paired draws with seed 42 and retain reference word
weighting. They resample people on development and sessions on transfer
(4, 26 and 4 sessions). These last intervals describe variation within one
person each. Four sessions give very little resolution. The SoniSpeech
cohorts share a speaker and have disjoint clip IDs. One session number occurs
in both splits, where it indexes different training and evaluation recordings.
TaL1 checks a different speaker and corpus. There is no fresh independent
replication here.

## How much did the lists contain?

These **oracle** scores assume a perfect choice after seeing the reference.
A synthesized vote can exceed that bound because it can create a new sequence.

| Method | TaL80 dev¹ | Reserve | Continuation | TaL1 |
|---|---:|---:|---:|---:|
| Stock top three | 81.63 / 2 | 44.52 / 11 | 50.12 / 40 | 38.07 / 6 |
| Clean top three | 59.86 / 1 | 43.72 / 10 | 50.21 / 36 | 27.03 / 8 |
| Balanced top three | 61.22 / 1 | 45.18 / 11 | 51.48 / 31 | 27.03 / 11 |
| Three first choices | 55.78 / 2 | 41.91 / 10 | 48.76 / 32 | 28.08 / 6 |
| All three lists | 51.02 / 2 | 36.88 / 13 | 41.88 / 49 | 22.91 / 14 |

A three-slot review menu could use the first choice of each reader. Compared
with the three stock options, even an oracle choosing from that menu loses
11 available exact answers on continuation while adding three. Combining all
lists offers more possibilities at a substantially larger review budget.

| Cohort | Three firsts vs stock three, improved / hurt | Exact gained / lost | Mean distinct firsts / full pool | Full pool vs stock three, errors saved / exact added |
|---|---:|---:|---:|---:|
| TaL80 dev¹ | 22 / 2 | 0 / 0 | 2.74 / 7.82 | 90 / 0 |
| Reserve | 57 / 49 | 1 / 2 | 2.50 / 7.26 | 219 / 2 |
| Continuation | 58 / 60 | 3 / 11 | 2.22 / 6.57 | 200 / 9 |
| TaL1 | 41 / 8 | 2 / 2 | 2.41 / 7.09 | 129 / 8 |

Vote 1 created sequences outside all three lists on 67 reserve, 48 continuation
and 19 TaL1 clips. **None was exact**. In each cohort just one of those new
sequences had fewer edits than the best listed candidate. This leaves a
testable question about identifying the right existing candidate from the
video. Agreement alone recovered little of that potential.

<details>
<summary>Nested five-to-eight-word subsets</summary>

These reuse 31/222, 42/286, 163/1,117 and 46/335 clips/words in column
order. They provide no additional independent trials. Cells again give
WER in percent / exact utterances.

| Method | TaL80 dev¹ | Reserve | Continuation | TaL1 |
|---|---:|---:|---:|---:|
| Stock | 86.49 / 1 | 69.58 / 1 | 60.70 / 16 | 57.61 / 0 |
| Clean | 68.47 / 0 | 67.13 / 2 | 59.98 / 14 | 42.09 / 1 |
| Balanced | 72.52 / 0 | 69.58 / 1 | 60.97 / 15 | 43.88 / 1 |
| **Vote 1** | 72.07 / 1 | 68.53 / 1 | 59.44 / 15 | 44.78 / 0 |
| Vote 3 | 73.42 / 1 | 67.83 / 1 | 58.55 / 14 | 45.37 / 0 |
| Medoid 1 | 68.92 / 1 | 68.53 / 1 | 60.07 / 15 | 42.39 / 0 |
| Medoid 3 | 73.42 / 0 | 68.53 / 1 | 59.09 / 15 | 41.49 / 1 |
| Three first choices | 58.56 / 1 | 60.14 / 2 | 49.96 / 21 | 38.21 / 2 |
| All three lists | 54.95 / 1 | 48.95 / 4 | 42.17 / 36 | 31.34 / 7 |

</details>

## Reproduce locally

Run from `server/` with Python 3.11+ and the pinned public packets under
`/tmp/ls5k`. The [replay](../../server/prime/consensus_study.py) uses the
standard library. The [development](../../server/prime/clean_panel.py) and
[transfer](../../server/prime/clean_transfer.py) attention runs all use four
passes, seed 42 and beam six. The replay verifies SHA-256 pins, query order,
support budget and the previous first-choice and top-three counts on each
full and short subset. It constructs decisions before opening the reference
keys for scoring and emits only aggregates. It runs no inference and
measures no device latency.

```sh
python -B prime/consensus_study.py --public-data-only --study dev
python -B prime/consensus_study.py --public-data-only --study transfer
python -B -m pytest -q -p no:cacheprovider tests/test_consensus_study.py
```
