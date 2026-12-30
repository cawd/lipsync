# Can the neighboring words pick a better short message?

**Keep this offline.** The contextual selector added two exact messages
on the 163 short continuation clips and removed three word errors. On
short reserve and TaL1 it tied stock. This missed the prespecified
criterion. Even perfect selection among eligible alternatives could
remove only eight of 85 avoidable errors on short continuation.

## Frozen design

The [first English scorer](../../server/prime/lm_fusion.py) influenced beam
search and the [cleanup trial](../../server/prime/cleanup_trial.py) asked a
generative model to choose. Here the selector only evaluates the disputed
words inside one reader's three saved alternatives. It can return a row
index. It cannot concatenate phrases or produce a new sentence.

The motivation comes from [Suhm, Myers and Waibel's work on contextual
repair](https://www.cs.cmu.edu/~cpof/papers/suhm_tochi.pdf#page=13), which
used surrounding words to constrain corrections. Their setting had new
input for the repair. Here even the context words are predictions, so
transfer is uncertain. Use [interpolated Witten–Bell smoothing](https://www.nltk.org/_modules/nltk/lm/smoothing.html#WittenBell)
to fall back from two neighbors to one and then to unigram counts.

### Rules fixed before running the probe

* Train on the 61 pinned silent training sessions left in the public
  [SoniSpeech plan](../../server/prime/conversation_pack.py) after removing
  **all** recording sessions in the continuation inventory, enrollment
  sessions and the session containing the known cross-split duplicate.
  Use all 50 prompts in each allowed session. No transcripts from other
  sessions enter the model. Require zero whole-utterance overlap after
  normalization in a separate scoring audit.
* Compare a saved alternative with the first choice only when they differ at
  one or two adjacent word positions and have equal length. Require both
  versions of each changed word to occur in at least three training sessions.
  Block changes to a fixed list of negations, quantity terms, pronouns,
  contraction fragments and tokens containing digits. This cannot protect
  every name or meaning.
* For each disputed word estimate its probability from the previous two
  words and separately from the following two, with sentence boundary
  markers. Average log probability ratios over changed words in each
  direction. Require both directions to favor the alternative, a geometric
  mean ratio of at least four, and at least twice the ratio supplied by
  unigram counts alone. Rank passing alternatives by mean log ratio, then
  original rank. Otherwise keep the first choice.
* Run two controls on the same eligible alternatives. One uses just the
  fourfold unigram ratio. The other repeats the full rule with training
  words shuffled within each sentence using seed 42. Also report the best
  available eligible and unrestricted top-three errors using references
  only after choices are fixed.
* Use the same [public packets](consensus.md) as the earlier replay.
  Stock-current with the 24-clip fit is primary. Run each clean reader
  separately as a sensitivity check. TaL80 development uses four clips
  and stays separate. Never load TaL80 test. Score on all clips and on
  the existing nested five-to-eight-word reference subsets. No reference
  length enters selection.
* Require fewer errors than unchanged stock and both controls with no net
  exact loss on each short SoniSpeech subset, and no regression in errors
  or exact count on TaL1 short. Treat the results as exploratory because
  these panels have been used for earlier experiments. No parameter search.

## Results on public predictions

Cells under a reader or control give **word errors / exact messages**.
The first table uses five-to-eight-word references. The short clips are
subsets of the full cohorts in the next table.

| Short subset | Clips/words | Stock | Context | Frequency | Shuffled |
|---|---:|---:|---:|---:|---:|
| TaL80 dev¹ | 31/222 | 192/1 | 192/1 | 194/0 | 194/0 |
| Reserve | 42/286 | 199/1 | 199/1 | 199/1 | 199/1 |
| Continuation | 163/1117 | 678/16 | 675/18 | 680/14 | 680/14 |
| TaL1 | 46/335 | 193/0 | 193/0 | 194/0 | 193/0 |

¹ TaL80 development has 10 speakers, with four examples each. The 24-clip
transfer checks use one SoniSpeech speaker across reserve and continuation
and a different TaL1 speaker. The rule is identical for every speaker.

On short continuation, 46 clips had an eligible alternative. Eleven first
choices changed. Five improved, two worsened and four tied on edit count.
Two became exact and none lost an exact answer. WER fell from 60.70% to
60.43%. The paired 95% interval for the change spans −0.71 to +0.19
percentage points. Both controls lost two exact messages. Short reserve and
TaL1 each had one change with no effect on edit count or exactness.

| All clips | Clips/words | Stock | Context | Better/worse/tied changes | WER change in points [95% interval] |
|---|---:|---:|---:|---:|---:|
| TaL80 dev¹ | 39/294 | 250/1 | 250/1 | 0/0/0 | 0.00 [0.00, 0.00] |
| Reserve | 200/2866 | 1435/6 | 1433/6 | 3/1/2 | -0.07 [-0.13, 0.00] |
| Continuation | 300/2426 | 1367/27 | 1364/29 | 7/4/11 | -0.12 [-0.32, 0.09] |
| TaL1 | 82/851 | 353/4 | 352/4 | 1/0/1 | -0.12 [-0.23, 0.00] |

The intervals resample whole speakers on development and individual
recording sessions within one speaker on each transfer cohort, using 10,000
paired draws with seed 42. Reserve and TaL1 each have only four sessions.
A zero upper bound from these small samples gives little evidence for a
population effect.

### Why so little improvement?

After scoring, I split the oracle into progressively restricted candidate
sets. Each cell gives **errors removable** from the short stock baseline.
The single-gap column adds candidates with just one inserted or deleted
word to the equal-length pool. Local permits one or two neighboring
substitutions. Eligible applies the training support and protection rules
as well. Only the final column uses the actual selector.

| Short subset | Any top three | Same length | Same or single gap | Local | Eligible | Actual |
|---|---:|---:|---:|---:|---:|---:|
| TaL80 dev¹ | 7 | 3 | 3 | 1 | 0 | 0 |
| Reserve | 22 | 6 | 6 | 2 | 2 | 0 |
| Continuation | 85 | 27 | 29 | 18 | 8 | 3 |
| TaL1 | 12 | 6 | 6 | 5 | 1 | 0 |

On continuation, 58 of 85 errors reachable by a perfect top-three selector
require a different-length alternative. Allowing one isolated missing or
extra word recovers only two of those 58. The larger opportunity involves
longer or mixed edits. A useful next test would compare the fit of those
spans to the video using cached alignment scores before allowing a language
prior to influence them. This experiment had no such visual scores.

<details>
<summary>Other readers, each scored separately</summary>

Each cell compares first choice → contextual choice in errors/exact.
In particular, the clean reader lost a correct TaL1 message and the
balanced reader regressed on full continuation.

| Cohort | Clean short | Balanced short | Clean all | Balanced all |
|---|---:|---:|---:|---:|
| TaL80 dev¹ | 152/0 → 152/0 | 161/0 → 161/0 | 191/1 → 191/1 | 198/1 → 198/1 |
| Reserve | 192/2 → 192/2 | 199/1 → 199/1 | 1397/9 → 1393/10 | 1465/5 → 1462/7 |
| Continuation | 670/14 → 666/14 | 681/15 → 681/15 | 1399/22 → 1394/22 | 1424/22 → 1427/22 |
| TaL1 | 141/1 → 142/0 | 147/1 → 148/1 | 268/4 → 269/3 | 282/3 → 283/3 |

</details>

## Isolation, cost and reproduction

The training source is [SoniSpeech](https://doi.org/10.7298/xjjr-9m85)
silent training text, CC BY-NC 4.0 for noncommercial research. The public
continuation clips also come from the training split. The loader removes
all 48 recordings in the continuation inventory before opening any training
text files. It also excludes the four enrollment recordings and the session
containing `train_01446`. Exclusions can overlap. The plan already selects
sessions using historical exclusions and cue availability. It supplies the
file hashes, not the text used to score any choice.

The remaining 61 recordings yielded 3,050 distinct prompts, 48,442 words,
3,218 word types and 38,923 directional contexts. Of those word types,
1,035 passed the session and protection filters. **Zero complete prompts
overlapped** after case folding and removing spacing and punctuation.
Subphrases can overlap and the SoniSpeech speaker and source are shared.
The check does not establish that the original readers' pretraining was
free of these texts. These are reused public cohorts. The TaL80 test
panel stayed closed.

One local CPU run over 582 cached stock lists took 3.2 µs median and
22.7 µs at the 95th percentile per selection. The timing includes guard
checks and early returns. It excludes training, file access, tokenization,
recognition and scoring. This gives no end-to-end app latency estimate.

Run the [probe](../../server/prime/context_probe.py) from `server/` with
Python 3.11+ and the pinned local public files under `/tmp/ls5k`. It
checks the baseline and top-three totals against the prior reports, freezes
choices before reading scoring keys, and emits aggregates only.

```sh
python -B prime/context_probe.py --public-data-only --study dev
python -B prime/context_probe.py --public-data-only --study transfer --timing
python -B -m pytest -q -p no:cacheprovider tests/test_context_probe.py tests/test_consensus_study.py
```
