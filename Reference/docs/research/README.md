# What would improve LipSync on this Mac?

25 December 2026 · Apple M1 Pro · English · Video only

This page describes the first local comparison. See the [current snapshot](../STATUS.md) for the later Mac results, [model inventory](../MODELS.md) for recovery, [reader progress](reader-progress.md) for the native tests, [overnight log](overnight.md) for the run history and [stream adaptation](stream-adaptation.md) for the 192-prompt study.

**Keep the current Auto-AVSR reader and personal adapter for now.** The two new checkpoints lost to stock on the 24 calibration clips. The personal reader still misses many corrections before the app applies saved phrase matching. The next test should give approved names a place in the search early enough to compete, then measure false insertions on similar names. For general accuracy, train on more varied silent speech and evaluate on a different session.

The experiments ran in a separate Python process. They read the local recordings and wrote no new adapters, corrections or app settings. No recording, transcript or system vocabulary was sent to a provider. No accelerator rental was used.

## Local results

Each cell gives word edits divided by reference words. Lower is better. All four readers saw the same 88×88 grayscale mouth crop format at 25 fps. The [comparison script](../../server/compare_readers.py) uses six search paths and keeps up to three distinct guesses. Only the first guess counts in this table.

| Reader | 18 training phrases | 6 selection phrases | 13 past corrections |
| --- | ---: | ---: | ---: |
| Auto-AVSR, stock | 42/116 | 6/38 | 22/57 |
| Auto-AVSR, personal | 13/116 | **4/38** | **21/57** |
| FLARE Base | 50/116 | 12/38 | **21/57** |
| FLARE Large | 48/116 | 9/38 | 25/57 |

For a comparison **without personal training**, pool all 24 recordings. Stock Auto-AVSR made 48 errors in 154 words (31.2%), FLARE Large 57 (37.0%) and Base 62 (40.3%). The personal adapter has seen training phrases and was selected using the six other phrases. Its 4/38 result (10.5%) cannot estimate everyday accuracy. A single edit moves it by 2.6 percentage points.

The 13 saved corrections are a stress test of past failures. Some may have been used in adaptation. The comparison bypasses visual example matching, aliases, punctuation, the cleanup model and the app’s quantized Swift inference path. It measures the raw readers. CPU times during concurrent workloads do not establish which model would be fastest in the menu bar or on iPhone.

### Why cleanup misses names

For the personal reader, a perfect chooser with access to the answer could reduce 21 errors to 15 on the correction set. **Only one of 13 had the exact sentence anywhere in the top three.** None was exact at rank one. This ceiling applies to choosing among raw guesses. It does not apply to [saved corrections and visual examples](../../README.md#local-learning), which can supply new text.

[LocalCleanup](../../LipSyncApp/Decoding/LocalCleanup.swift) constrains model choices so it cannot invent arbitrary names. [The joint decoder](../../LipSyncApp/Decoding/CTCSearch.swift#L183) first shortlists nine candidate tokens per live path by attention and then scores alignment and keeps six paths. A personal word can disappear at either stage. One way to tackle this is to reserve candidate slots for the start of a known phrase, lend it a limited score bonus and withdraw that bonus if the match breaks. [Zhao et al.](https://www.isca-archive.org/interspeech_2019/zhao19d_interspeech.pdf) motivate this approach for audio recognition. Its effectiveness for visual speech needs testing.

## Personal vocabulary

- **Mac.** [NSSpellChecker.userReplacementsDictionary](https://developer.apple.com/documentation/appkit/nsspellchecker/userreplacementsdictionary) provides text substitutions. Apple also supports [exporting text replacements](https://support.apple.com/guide/mac-help/mchl2a7bd795/mac). Let the user preview and select expansions, remove them later, and avoid importing addresses, private snippets or codes by default.
- **iPhone.** A keyboard extension can request a [supplementary lexicon](https://developer.apple.com/documentation/uikit/uilexicon). [Apple’s keyboard guide](https://developer.apple.com/library/archive/documentation/General/Conceptual/ExtensibilityPG/CustomKeyboard.html) lists shortcuts, common words and separate given and family names. Never infer a full identity by joining unrelated entries. Keep vocabulary local and share only explicit selections with the containing app.
- **Scope.** Both calls type-checked against the installed SDKs. Neither was executed. Neither API promises a complete typing history or the personalized autocorrect model. An approved expansion supplies a spelling preference, with no paired visual evidence. Train only from a matching recording with a confirmed label. Keep a manual list available. Do not treat a typed abbreviation as something the user mouths.

### Giving a name a chance to survive the search

The [single-hint experiment](../../server/vocabulary_study.py) used the two-word name supplied in chat. Five of the 13 corrected clips contained that name. The hint was the same for the entire run, including every negative clip. All tests used the personal reader with no retraining. A separate control replaced the correct hint with a similar wrong name of the same token length and same surname, absent from the references.

| Hint strength | Correct name first, out of 5 | Correct name in top three, out of 5 | Word errors on all 57 words with right hint | Wrong name inserted in separate control, out of 13 |
| --- | ---: | ---: | ---: | ---: |
| Off | 0 | 0 | 21 | 0 |
| Moderate (8) | 4 | 5 | 15 | 0 |
| Strong (12) | 5 | 5 | 13 | 3 |
| Very strong (16) | 5 | 5 | 15 | 5 |

Splitting bonus scores of 4, 8 or 12 evenly over the five tokens did nothing. The table instead gives 65% of the bonus to the first token before pruning, spreads the balance across the remaining tokens and cancels partial credit on a mismatch. Units are score offsets before the decoder’s 0.9 weighting. The correct hint produced zero full-name insertions on the other 32 clips, including all 24 calibration clips. The wrong-hint control covered only the 13 corrections.

**Start with moderate hints and retain the unmodified guess.** At strength 8 the name was available in every relevant list of suggestions. At 12 even a wrong hint reduced total word errors while inserting the wrong identity three times. That makes name-specific testing essential. The strengths were explored on these same examples. This is one known name with five examples, not a blind test of new people or multiple simultaneous hints. A larger dictionary could crowd out ordinary words. Test competing names, corrections and ordinary phrases on a separate session before enabling automatic changes.

### Native follow-up

The Mac Release app now applies the moderate early hint in [Swift](../../LipSyncApp/Decoding/VocabularyBias.swift) during the final joint search. It uses smaller bonuses for single words, caps credit at one completed hint per utterance and requires a word boundary. The Python study above evaluated one supplied hint. The native test instead used the seven hints already available from local edits, on the quantized MLX reader with the active projection. Neither test used the app’s visual replay or cleanup.

[ModelCheck](../../LipSyncMac/ModelCheck.swift) replayed 13 previously corrected clips plus 24 calibration clips. Seven of the corrected sentences matched exactly with hints and zero matched without them. The target name ranked first in four of five relevant clips and appeared in all five top-three lists. It appeared in none of the 32 unrelated clips. A separate run supplying only a wrong name found zero such insertions across 37 clips. Calibration sentence matches stayed at 18/24. The corrections themselves supplied spelling hints, so these numbers measure recall of saved examples. Fresh clips in another session are still needed.

The installed Mac binary accepts `--check-vocabulary` and reads two lines on standard input, the target and a similar control phrase. It reads existing correction labels and a complete calibration set locally, then emits only aggregate counts and elapsed time. Keep inputs out of shell history.

## How much does another fine-tune buy?

The 24 clips contain 70.36 seconds of saved video. The original split provides 53.16 seconds for fitting and 17.20 seconds for selection. The archive does not independently establish whether each clip was silent, spoken or whispered.

The [adapter experiment](../../server/adapter_study.py) ignored corrections, the installed adapter and all six selection phrases. It split the other 18 distinct recordings into three groups spanning the lighting blocks. Each run used 12 for fitting and six for evaluation. Each phrase was scored once for each method. Both training methods started from stock using seed 42, four epochs of the [joint attention and CTC loss](../../server/train.py#L92), AdamW at 0.001 and a frozen base.

| Method | Fold 1 · 39 words | Fold 2 · 37 | Fold 3 · 40 | Total | Exact sentences |
| --- | ---: | ---: | ---: | ---: | ---: |
| Stock | 16 | 14 | 12 | 42/116 | 7/18 |
| Rank 8 projection, 10,240 trainable parameters | 15 | 15 | 11 | 41/116 | 8/18 |
| Rank 4 query and value updates in the last two encoder blocks, 24,576 parameters | 16 | 14 | 12 | 42/116 | 7/18 |

One edit across 116 words is weak evidence. The larger adapter supplied no measurable benefit at this sample size. This test measures transfer to different sentences in the same small collection. It cannot answer whether adding more silent footage, changing camera angle or moving to a new day would change the ranking.

## Why test FLARE?

The [Auto-AVSR release](https://github.com/mpc001/auto_avsr#model-zoo) reports 20.3% LRS3 word error for our 250M model. [FLARE Table 2](https://arxiv.org/html/2610.19559v1#S4.T2) reports 18.5% for Base and 15.9% for Large with a small decoder. The headline 13.2% uses a 7B language model and face plus lip inputs. On WildVSR with lips alone, the small-decoder scores are 41.1% and 36.9%. A model’s rank on recorded talks is a poor guarantee for someone silently mouthing messages on a laptop.

The [experimental port](../../server/flare_eval.py) loads [pinned fine-tuned checkpoints](https://huggingface.co/Anony94/FLARE-checkpoints/tree/4274a85d71186eda7ac425e13e0de27596b3265a) after SHA-256 verification. It follows the [released architecture](https://github.com/jxzhanggg/FLARE/tree/7c8f76c788a01f9270a3badfd2eeab45a979c44a/flare) with zeros for absent face and audio streams and a six-layer Transformer decoder. [Speechless](https://github.com/andytyler/speechless/tree/4daee8985574f964437d9e2fedc8a8fbed4e52a6/Engine/flare) provides an independent Apple implementation for comparison. The port has not been validated for numerical parity with upstream Fairseq. Different crop alignment, search settings and available inputs could change the result. The full-face and 7B variants remain untested.

See the [release and license review](deployable-models.md) for smaller ONNX, MLX, Core ML and streaming candidates. No verified replacement in this search combines open-ended English silent-mouthing results, native streaming and measured iPhone performance. The [silent speech review](silent-mouthing.md) covers SoniSpeech, TaL and which results transfer poorly to everyday speech.

## Next experiment

1. Preserve the 24 existing recordings. Add an opt-in way to save correct sentences alongside corrections. Log actual seconds and capture mode. Include different sessions, lighting and natural posture. Keep clips on the Mac.
2. Set aside a new session before choosing parameters. Include near-matching names, unrelated sentences, negatives and numbers. Keep that session out of visual memory, phrase rules and adapter fitting. Score both a raw reader and the complete app. Track name misses and false substitutions separately, plus first stable word and time from release to insertion.
3. Compare the current projection and deeper adapters at 5 and 15 minutes of actual silent footage. [Yeo et al., Table 4](https://arxiv.org/pdf/2409.00986#page=7) report average errors falling from 47.3% to 46.2% at one minute and 43.4% at five. Those are voiced-video results with a different model. They motivate checkpoints for measurement, with no guaranteed target. [Kashiwagi et al.](https://www.isca-archive.org/interspeech_2023/kashiwagi23_interspeech.pdf#page=4) found gains from genuine silent examples in a ten-phrase task.
4. If gains stall, test a teacher trained on paired silent and voiced footage with permission for the intended use. Compare the teacher with the current reader before distilling a smaller student. Check the [weight terms](https://github.com/mpc001/auto_avsr#license) and dataset permissions first. Keep the active model until gains repeat on unseen sessions without a rise in false corrections.

## Reproduce locally

The Python 3.12 environment and stock checkpoint come from `scripts/setup-model.sh` at the repository root. The following commands assume an existing local calibration folder with 24 clips, an adapter and optional corrections. Pass `--folder` to use another speaker directory. Snapshots can change when new corrections arrive. The two optional research downloads total 6.97 GB.

```sh
cd server
mkdir -p models/experiments
release=https://huggingface.co/Anony94/FLARE-checkpoints/resolve/4274a85d71186eda7ac425e13e0de27596b3265a
curl -fL --retry 3 "$release/exp_22_base/finetuned/checkpoints/checkpoint_last.pt" -o models/experiments/flare-base.pt
curl -fL --retry 3 "$release/exp_22_2_large/finetuned/checkpoints/checkpoint_last.pt" -o models/experiments/flare-large.pt
.venv/bin/python compare_readers.py --threads 3 personal stock flare-base flare-large
.venv/bin/python adapter_study.py
.venv/bin/python vocabulary_study.py 'Example Name'
.venv/bin/python vocabulary_study.py 'Example Name' --early
.venv/bin/python vocabulary_study.py 'Another Name' --early --corrections-only
LIPSYNC_TEST_MODEL=1 .venv/bin/python -m pytest -q
```

The study scripts report aggregate counts only. Choose a non-sensitive test hint because command arguments may appear in shell history. Personal recordings and model weights stay outside Git.
