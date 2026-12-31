"""One approved vocabulary hint, evaluated locally before ESPnet beam pruning."""
import argparse
import json
import os
from pathlib import Path
from unittest.mock import patch

import torch

from cleanup import words
from compare_readers import MODELS, groups
from train import word_errors


def credit(scores, prefix, hint, budget, early=False):
    """Advance a partial match, refund abandoned prefixes, pay at most once."""
    n = len(hint)
    if any(prefix[i:i+n] == hint for i in range(len(prefix)-n+1)):
        return
    match = next((i for i in range(n-1, 0, -1) if prefix[-i:] == hint[:i]), 0)

    def amount(k):
        if early and k and n > 1:
            return budget * (0.65 + 0.35 * (k-1) / (n-1))
        return budget * k / n

    scores.sub_(amount(match))
    scores[hint[match]] += amount(match+1)
    if match and hint[match] != hint[0]:
        scores[hint[0]] += amount(1)


def contains(text, phrase):
    tokens = words(text)
    return any(tokens[i:i+len(phrase)] == phrase for i in range(len(tokens)-len(phrase)+1))


@torch.inference_mode()
def main():
    from avsr import Recognizer
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("hint", help="One short word or phrase supplied independently of the evaluation labels")
    parser.add_argument("--folder", type=Path, default=Path.home()/"Library/Application Support/LipSync/Learning/parker")
    parser.add_argument("--early", action="store_true", help="Lend 65% of the bonus on the first token")
    parser.add_argument("--corrections-only", action="store_true")
    args = parser.parse_args()
    torch.set_num_threads(3)
    os.environ["LIPSYNC_MODEL"] = str(MODELS / "vsr_trlrs2lrs3vox2avsp_base.pth")
    os.environ["LIPSYNC_DATA"] = str(args.folder.parent)
    reader = Recognizer(training=True)
    adapter = reader.adapter_for(args.folder.name)
    if adapter is None:
        raise ValueError("Missing personal adapter")
    hint = reader.labels(args.hint).tolist()
    phrase = words(args.hint)
    if not phrase or not hint or reader.ids["<unk>"] in hint or hint[0] in hint[1:]:
        raise ValueError("Use a recognizable phrase with a unique starting token")
    dataset = groups(args.folder)
    if args.corrections_only:
        dataset = {"corrections": dataset["corrections"]}
    original = reader.beam.score_full
    for group, samples in reversed(dataset.items()):
        encoded = [(text, reader.encode(reader.features(clip), adapter)) for text, clip in samples]
        for budget in ([0, 8, 12, 16] if args.early else [0, 4, 8, 12]):
            def biased(hyp, x):
                scores, states = original(hyp, x)
                if budget:
                    for row, prefix in zip(scores["decoder"], hyp.yseq.tolist()):
                        credit(row, prefix[1:], hint, budget, args.early)
                return scores, states

            errors = positives = hits = false_hits = exact = hits3 = 0
            # Each budget must see the identical encoded video. Only change decoder scores.
            with patch.object(reader.beam, "score_full", biased), patch.object(reader, "encode", lambda h, _: h):
                for target, h in encoded:
                    guesses = reader.hypotheses(h) or [""]
                    distance = word_errors(target, guesses[0])
                    errors += distance
                    exact += distance == 0
                    positive = contains(target, phrase)
                    positives += positive
                    hits += positive and contains(guesses[0], phrase)
                    hits3 += positive and any(contains(g, phrase) for g in guesses)
                    false_hits += not positive and contains(guesses[0], phrase)
            print(json.dumps(dict(group=group, early=args.early, clips=len(samples), budget=budget, errors=errors, exact=exact,
                                  positives=positives, hits=hits, hits3=hits3, false_hits=false_hits)), flush=True)


if __name__ == "__main__":
    main()
