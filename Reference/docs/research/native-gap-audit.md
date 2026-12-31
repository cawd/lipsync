# Native gap audit for free-form silent typing

26 December 2026 · Source review and synthetic CPU probes · Auto-AVSR `182b62837773ab01052d4ac21ef1d2203ea7d267` in `server/vendor/auto_avsr`

**Fix the release decoder’s second stop rule first.** With the Mac’s six paths, actual 5,049-symbol vocabulary and 0.1 CTC weight, Swift returned “Please wait” one call before “Please wait for the bus here” would have won. The two policies compared in the overnight timing study both failed this synthetic case. Changing only that rule in a temporary copy recovered all four dropped words. This happens before cleanup, without hints, saved phrases or a second model.

These are constructed counterexamples. They establish how errors can occur. Their incidence and effect on real word error rate (WER) remain unknown. I used no camera, recordings, personal data, model weights, neural inference, network or cloud services. Upstream links refer to the local vendor checkout. The audited `CTCSearch.swift` had SHA-256 `ab2123d9db84c4eac25fd2bfbacfe0e8d7a2b13d79b6150de099e7c926c4657a`.

## 1. The release search can throw away its best sentence

[Session.swift:154–164, 179–208](../../LipSyncMac/Session.swift#L154-L208) limits a **draft** to the last 160 frames, cancels it and decodes the finished hold separately. [CoreMLDecoder.swift:340–366](../../LipSyncApp/Decoding/CoreMLDecoder.swift#L340-L366) uses the 0.1 CTC weight on release. Neither draft truncation nor the 96-step ceiling explains a failure after six calls on 75 frames.

[CTCSearch.swift:286–335](../../LipSyncApp/Decoding/CTCSearch.swift#L286-L335) contains two independent exits.

1. Lines 312–331 check whether three distinct formatted completions beat **every** live path, including possible remaining hint credit. This check correctly declines to stop in the probe.
2. Lines 332–335 then compare the best end-of-sentence (EOS) score this step with the best end so far. Whenever even one EOS survives, `stepEnd.isFinite ? stepEnd : live[0].score` ignores the best continuing sentence. After three steps more than 10 log units behind, search exits anyway. [Line 344](../../LipSyncApp/Decoding/CTCSearch.swift#L344) discards all live paths if any completion exists. Low scores for *ending here* can indicate strong evidence to keep going.

[ReaderStudy.swift:345–349](../../LipSyncMac/ReaderStudy.swift#L345-L349) sets only `stopWhenSettled = false` for `exhaustive`. [quick_latency.py:40–43, 109–110](../../server/prime/quick_latency.py#L40-L110) compares its ordered raw strings with `original`. Thus the [17-clip agreement](overnight.md#L275-L284) tests the new bound relative to a shared heuristic. It cannot establish that either policy preserves the best three through the budget. [CTCSearchTests.swift:159–169](../../Tests/DecodingTests/CTCSearchTests.swift#L159-L169) exercises weak completions in attention-only search. The [joint test at 297–323](../../Tests/DecodingTests/CTCSearchTests.swift#L297-L323) finishes in at most three calls.

### Controlled result

All runs used identical finite logits, no boosts, zero token reward and a fixed six-path beam. “Full budget” retains the same per-step pruning and disables both early exits. This isolates the effect of stopping within the same beam.

| Search on 75 synthetic frames | Ranker calls | First choice | Full phrase among first three |
|---|---:|---|---|
| Current Swift release | 6 | Please wait | No |
| Current Swift `exhaustive` | 6 | Please wait | No |
| Swift with only the three-completion bound | 7 | Please wait for the bus here | Yes |
| Swift full budget | 75 | Please wait for the bus here | Yes |
| Vendored ESPnet `BatchBeamSearch` at width six | 8 | Please wait for the bus here | Yes |

I checked each ending independently with PyTorch `ctc_loss(reduction="sum")` on the exact token sequence and summed log-softmax attention probabilities **including EOS**. The joint score is `0.9 × attention log probability − 0.1 × CTC loss`. Ending after “wait” scores −1.770. The next three endings score −16.070, −15.970 and −15.870. The complete sentence scores **−0.470**, a 1.30-unit win. Raising those three intermediate EOS logits from −17 to −10 makes the current decoder keep going and recover the full sentence. The failure also reproduced with background logits of −14 and intermediate EOS of −13.

The upstream [beam loop:349–372](https://github.com/mpc001/auto_avsr/blob/182b62837773ab01052d4ac21ef1d2203ea7d267/espnet/nets/beam_search.py#L349-L372) calls [end_detect:17–47](https://github.com/mpc001/auto_avsr/blob/182b62837773ab01052d4ac21ef1d2203ea7d267/espnet/nets/e2e_asr_common.py#L17-L47) on completed sequence lengths `i, i−1, i−2`, including start and end symbols, with zero-based step `i`. It considers those endings later than Swift. It too is a heuristic. The upstream [default width is 40](https://github.com/mpc001/auto_avsr/blob/182b62837773ab01052d4ac21ef1d2203ea7d267/lightning.py#L126-L158). I matched [LipSync’s width six](../../server/avsr.py#L55-L59) and supplied synthetic scores directly to the actual upstream search.

**Remove the older heuristic from joint release.** Use the three-completion bound where its prerequisites hold. Otherwise continue until no path remains or the budget runs out. Keep draft behavior separate. Give the study a fixed-width reference that disables **both** stopping rules. Merely using `max(stepEnd, live[0].score)` still fails to protect second and third place or future hint credit.

I also compared the temporary change against running to the budget on 256 deterministic synthetic cases. The ordered top three agreed in all 256. The bound saved calls in 66 cases. I used 9–16 frames, a 17-symbol test vocabulary with equivalent spellings and repeated pieces, widths 3, 6, 12 and 24, and overlapping hints on half the cases. The 3,192 versus 3,614 calls are counts of six-row stub invocations, with no latency inference.

### Two more boundary cases

- **Strong evidence for an empty result can become an insertion.** In 75 frames set blank to 0, every other CTC logit to −24. For every history set attention EOS to 0, YES to −8, NO to −9 and the rest to −24. Greedy and beam CTC both returned no text. Upstream ranked empty first (−0.0004), then “Yes” (−9.1691). Swift joint search returned “Yes”, “No”, “Yes yes”. [CTCSearch.swift:290–293](../../LipSyncApp/Decoding/CTCSearch.swift#L290-L293) discards EOS on the initial prefix. [MouthActivity.swift:3–6](../../LipSyncApp/Timeline/MouthActivity.swift#L3-L6) only drives feedback, and [Session.swift:218–234](../../LipSyncMac/Session.swift#L218-L234) can insert the result. Preserve the empty score as an abstention candidate. Distinguish abstention from ranker failure so [CoreMLDecoder.swift:358–366](../../LipSyncApp/Decoding/CoreMLDecoder.swift#L358-L366) cannot retry an intentional abstention through the fallback. Test false inserts on still holds and false rejects on genuine short utterances before setting a margin. A blank greedy path alone is insufficient evidence of silence.
- **A sequence that fills the budget has no EOS call.** [Training appends EOS](../../server/prime/finetune.py#L258-L263), while [CoreMLDecoder.swift:432–437](../../LipSyncApp/Decoding/CoreMLDecoder.swift#L432-L437) budgets `min(frames, 96)` calls including termination. For five frames with alternating A/B targets, target 0, blank −1 and others −24, give the matching next token 0, EOS −5 and others −24, then EOS 0. Swift picked three tokens at five calls and all five at six. With 96 alternating targets then 279 blank frames, it picked 76 tokens at 96 calls and 96 at 97. These stress cases are deliberately dense. Allow `frames + 1` up to the [exported history limit of 96](../../server/export_ranker.py#L18). At the hard ceiling, flag unresolved competitive prefixes as incomplete and avoid silently inserting a weaker early ending. A 97th call requires a compatible ranker export.

## 2. Make the first cleanup pass protect meaning

[MacCleanup.swift:11–24](../../LipSyncMac/MacCleanup.swift#L11-L24) runs `LocalCleanup` first. [LocalCleanup.swift:189–198](../../LipSyncApp/Decoding/LocalCleanup.swift#L189-L198) marks a changed answer with `original`. That skips the second pass, whose [FluencyGuard.swift:6–25](../../LipSyncApp/Decoding/FluencyGuard.swift#L6-L25) protects more terms than [LocalCleanup.swift:250–307](../../LipSyncApp/Decoding/LocalCleanup.swift#L250-L307). The local spelling rule allows two edits in a five-letter word. That includes opposites.

I called `LocalCleanup.choose` with one alternative, empty context and a stub returning `"B"`. A second run delayed the same reply 30 ms against a 5 ms test budget. No language model ran.

| Top choice and alternate word | Immediate reply | Late reply | `FluencyGuard.accepts` |
|---|---|---|---|
| The train goes **north → south** today | south | north | false |
| The price will **increase → decrease** tomorrow | decrease | increase | false |
| We **havent → have** made the payment | have | havent | false |
| We **haven't → have** made the payment, ASCII apostrophe | haven't | haven't | false |
| The train leaves at **five → nine** | five | five | false |

**Check meaning before either scorer can pick an alternative.** Share a normalized check on changed words for negation, direction, polarity, dates and quantities. Keep safe homophones and case formatting separate. Test both directions and timeouts. [MacCleanup.swift:11–17](../../LipSyncMac/MacCleanup.swift#L11-L17) sets a 450 ms deadline and allows the second pass up to 120 ms of the remaining time. The [first timing study](overnight.md#L149) and [signed replay](overnight.md#L282) observed variable cleanup on identical beams. The cause of those particular changes remains unverified. Record which stage changed text, bypassed scoring, timed out or failed, without recording text.

## 3. Preserve the last real crop and the crop used for learning

**A final 40 ms slot can disappear with perfect tracking.** Append identical 88 × 88 bytes to fresh `FrameTimeline` and `HoldFrames` instances at `123456.0 + Double(i)/30` for `i = 0...21`. [FrameTimeline.swift:28–39](../../LipSyncApp/Timeline/FrameTimeline.swift#L28-L39) rounds elapsed microseconds first, yielding slot 17.5 → 18 and 19 frames. [MacCamera.swift:315–323](../../LipSyncMac/MacCamera.swift#L315-L323) recomputes `elapsed × 25` as 17.49999999992724, keeping 18 frames. In a ten-second sweep, checking after callbacks 10 through 299, **40/290** release positions were one short, including 20/241 callbacks that supplied a new slot. At the same origin 25 fps and 30000/1001 fps lost none. The counts depend on the synthetic clock origin and sampling phases.

Have [FrameTimeline.finish:43–48](../../LipSyncApp/Timeline/FrameTimeline.swift#L43-L48) optionally return its existing unpadded frames **after** the normal validity checks. The Mac can then trim only actual trailing misses and preserve the last accepted slot. Keep the padded default for synchronized audio. Exercise different clock origins, half-slot ties, internal misses and trailing losses. [The crop study:113–137](../../scripts/crop_replication.swift#L113-L137) uses `FrameTimeline` directly, so it could not catch this extra Mac trim.

**Opt-in stabilization changes saved training inputs too.** [MacCamera.swift:100–102](../../LipSyncMac/MacCamera.swift#L100-L102) excludes practice from smoothing. [Lines 341–385](../../LipSyncMac/MacCamera.swift#L341-L385) keep drafts native and resolve final frames to smoothed pixels or fall back to native for the whole hold. [Session.swift:246](../../LipSyncMac/Session.swift#L246) retains that resolved clip for [confirmation or correction](../../LipSyncMac/Session.swift#L386-L416). [Learning.swift:107–115](../../LipSyncMac/Learning.swift#L107-L115) records only `mode = silent` for capture type. [The worker:118–132](../../server/mac_learn.py#L118-L132) and [training query:100–103](../../server/corrections.py#L100-L103) have no way to separate the crops. A projection can thus be fitted on mixed geometries even after the switch is turned off. [Quick stays frozen](../../LipSyncMac/Session.swift#L428-L432). The risk concerns future Personal fits. I did not inspect any existing training data.

Carry the **resolved** crop version into saved feedback and adapter metadata. Treat historical untagged crops as unknown. Until matching training and validation exist, keep native bytes for native learning or exclude incompatible feedback from that fit. [Crop replication:53–99](crop-replication.md#L53-L99) and [overnight:129–139](overnight.md#L129-L139) support matched comparisons on one public speaker. The upstream [landmark processing:90–117, 147–193](https://github.com/mpc001/auto_avsr/blob/182b62837773ab01052d4ac21ef1d2203ea7d267/preparation/detectors/retinaface/video_process.py#L90-L193) also interpolates missing landmarks and robustly fits eight points including the nose. [MouthCropper.swift:196–251](../../LipSyncApp/Capture/MouthCropper.swift#L196-L251) uses six points. [FrameTimeline.swift:34–40](../../LipSyncApp/Timeline/FrameTimeline.swift#L34-L40) repeats crops across brief gaps.

## 4. Separate the public screening decoder from the native release gate

[The public evaluator:24–74](../../server/prime/attention_eval.py#L24-L74) keeps six **attention-only** paths including completions, caps search at 72 steps, then rescores those survivors with CTC. [The front-end study:101–115](../../server/prime/frontend_study.py#L101-L115) and [few-shot study:84–103](../../server/prime/fewshot_study.py#L84-L103) use it through [paired_report.py:21–30](../../server/prime/paired_report.py#L21-L30). [Native search:235–282](../../LipSyncApp/Decoding/CTCSearch.swift#L235-L282) considers nine attention candidates per live row at width six, includes EOS, scores CTC prefixes **before** pruning and stores completions separately. This distinction can change which sentence is even reachable.

I ran `attention_eval.read` on CPU with identity features and stub logits. First-step attention for NO, WAIT, GO, STOP, LATER, TODAY, YES, I, YOU was 0, −0.1, …, −0.8, then EOS 0. In 25 CTC rows, blank won at 0 except frame 12, where YES was 0 and the other eight labels and blank were −6. All unspecified logits were −24. Swift width six picked **Yes**. The public width-six search picked **No**, eliminating YES before scoring the visual advantage. Public width nine recovered Yes. Reducing the CTC gap to four made both width-six searches pick No. This isolates pruning without any quantization difference. Keep public scores as screening results. Require matched native decoding of finalists before promoting a model.

**Checks that narrowed the investigation.** [MLXReader.swift:40–59, 95–109](../../LipSyncApp/Decoding/MLXReader.swift#L40-L109) uses the same 88 × 88 input size and normalization constants as [Auto-AVSR validation:99–105](https://github.com/mpc001/auto_avsr/blob/182b62837773ab01052d4ac21ef1d2203ea7d267/datamodule/transforms.py#L99-L105) and [local training:69–78](../../server/avsr.py#L69-L78). A CPU reproduction of the [MLX index calculation:230–244](../../LipSyncApp/Decoding/MLXReader.swift#L230-L244) matched [ESPnet’s actual `rel_shift`](https://github.com/mpc001/auto_avsr/blob/182b62837773ab01052d4ac21ef1d2203ea7d267/espnet/nets/pytorch_backend/transformer/attention.py#L131-L151) on integer index tensors at every supported length 5–375, all 17,648,470 query/key pairs per head. [Batched training:176–183, 236–247](../../server/prime/finetune.py#L176-L247) zeros padded pixels after normalization and masks the convolution input after the gate. These checks cover indexing and masking logic. They do not establish pixel or numerical equivalence of trained models.

## Verification before deployment

First compare legacy, bound-only and full-budget search with the **same** width, hints, model and inputs, observing raw output before any cleanup. Count stop reasons, ranker calls, lost final words, empty decisions and hard limits. Require identical ordered top three between bound-only and the full-budget control. Then score raw and inserted text separately on previously unseen conversational prompts and sessions, with all training and lookup overlap excluded. Keep short phrases, pauses, still holds and tracking failures in the appropriate denominators. Report word substitutions, deletions, insertions, whole-phrase accuracy, false insertions per still hold, and median and p95 release-to-insertion latency. The [reused exploratory cohorts](overnight.md#L11-L25) and [earlier tuning replays](mac-tuning.md#L25-L41) are useful regression checks. No real-world accuracy gain or model switch follows from this audit.

## Reproduce the four Swift stopping policies

Run from the repo root on a Mac with Swift and the vendored public vocabulary. This creates a temporary comparison copy of the search without the weak exit. No model bundle or app launch is needed.

```sh
(
  set -eu
  d=$(mktemp -d)
  trap 'rm -f "$d/main.swift" "$d/OnlyBound.swift" "$d/check"; rmdir "$d"' EXIT
  src=LipSyncApp/Decoding
  sed 's/CTCSearch/OnlyBound/g; /if weakSteps >= 3 { break }/d' \
    "$src/CTCSearch.swift" > "$d/OnlyBound.swift"
  cat > "$d/main.swift" <<'SWIFT'
import Foundation
let file = "server/vendor/auto_avsr/spm/unigram/unigram5000_units.txt"
let units = try String(contentsOfFile: file, encoding: .utf8).split(separator: "\n")
let vocab = ["<blank>"] + units.map { String($0.split(separator: " ")[0]) } + ["<eos>"]
let ids = [3571, 4876, 2176, 4575, 1059, 2461], eos = 5048
precondition(vocab.count == eos + 1)
func row(_ k: Int, _ alt: Int = 0, _ logit: Float = -24) -> [Float] {
    var r = [Float](repeating: -24, count: vocab.count)
    r[alt] = logit
    r[k] = 0
    return r
}
let ctc = (0..<75).flatMap { t in t % 12 == 6 ? row(ids[t/12], 0, -1) : row(0) }
for weak in [true, false] {
    for bound in [true, false] {
        var calls = 0
        let predict: ([[Int]]) -> [Float] = { histories in
            calls += 1
            let i = histories[0].count - 1
            let end: Float = i < 2 ? -24 : i == 2 ? -1 : -17
            let r = i < ids.count ? row(ids[i], eos, end) : row(eos)
            return Array(repeating: r, count: 6).flatMap { $0 }
        }
        let run = weak ? CTCSearch.attentionSearch : OnlyBound.attentionSearch
        let out = try run(vocab, 75, ctc, nil, 0.1, 0, false, 6, bound, predict)
        print("weak", weak, "bound", bound, "calls", calls, out)
    }
}
SWIFT
  swiftc "$src/CTCSearch.swift" "$src/LipDecoder.swift" "$src/PersonalNames.swift" \
    "$src/PersonalVocabulary.swift" "$src/VocabularyBias.swift" \
    "$d/OnlyBound.swift" "$d/main.swift" -o "$d/check"
  "$d/check"
)
```
