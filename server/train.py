"""Train a visual speaker adapter and gate replacement on held-out word errors."""

import argparse
import os
import random
import unicodedata

from cleanup import words
from samples import FRAME_BYTES, atomic_writer, load_samples, speaker_dir, validate_frames

MAX_CORRECTIONS = 48


def word_errors(reference, hypothesis):
    target = words(hypothesis)
    row = list(range(len(target) + 1))
    for i, expected in enumerate(words(reference), 1):
        previous, row = row, [i]
        for j, actual in enumerate(target, 1):
            row.append(min(previous[j] + 1, row[-1] + 1, previous[j-1] + (expected != actual)))
    return row[-1]


def split(samples):
    # Two unseen sentences per lighting setup. Never optimize on this list.
    train, test = [], []
    for i, sample in enumerate(samples):
        (test if i % 4 == 3 else train).append(sample)
    return train, test


def _phrase_key(text):
    # Ignore case, accents, spacing and punctuation when protecting the test set.
    normalized = unicodedata.normalize("NFKD", text.casefold())
    return "".join(c for c in normalized if c.isascii() and c.isalnum())


def _fits_ctc(labels, steps):
    tokens = labels.tolist()
    # Neighboring repeats require a blank frame between the two tokens.
    return bool(tokens) and len(tokens) + sum(a == b for a, b in zip(tokens, tokens[1:])) <= steps


def prepare_training(model, samples, corrections, cache=None, *, name_sources=None, confirmations=()):
    """Split calibration first. Cache features and targets once for all epochs."""
    def extract(phrase, clip):
        return cache.features(model, phrase, clip) if cache is not None else model.features(clip)

    base, test = split(samples)
    held_out = [(phrase, extract(phrase, clip)) for phrase, clip in test]
    training = []
    for phrase, clip in base:
        labels = model.labels(phrase)
        features = extract(phrase, clip)
        if not _fits_ctc(labels, features.size(1)):
            raise ValueError("A calibration clip is too short. Retake the complete sentence.")
        training.append((labels, features))

    excluded = {_phrase_key(phrase) for phrase, _ in test}
    seen = {clip for _, clip in samples}
    def add(pool, limit, *, confirmed=False):
        added = 0
        for phrase, clip in pool:
            key = _phrase_key(phrase)
            if not key or key in excluded or clip in seen:
                continue
            try:
                validate_frames(clip)
            except ValueError:
                continue
            labels = model.labels(phrase)
            # Reject unalignable corrections before running the expensive frontend.
            if not _fits_ctc(labels, len(clip) // FRAME_BYTES):
                continue
            features = extract(phrase, clip)
            if not _fits_ctc(labels, features.size(1)):
                continue
            training.append((labels, features))
            seen.add(clip)
            if not confirmed and name_sources is not None:
                name_sources.append((phrase, clip, features))
            added += 1
            if added == limit:
                break

    # Reserve half the budget for corrections and let them fill unused slots.
    # Invalid or duplicate entries do not consume either class's allowance.
    corrections = reversed(corrections)
    add(corrections, MAX_CORRECTIONS // 2)
    add(reversed(confirmations), MAX_CORRECTIONS // 2, confirmed=True)
    remaining = MAX_CORRECTIONS - (len(training) - len(base))
    if remaining:
        add(corrections, remaining)
    return training, held_out


def evaluate(model, held_out, adapter):
    errors = 0
    for phrase, features in held_out:
        guesses = model.hypotheses(features, adapter)
        errors += word_errors(phrase, guesses[0] if guesses else "")
    return errors


def joint_loss(video, encoded, labels):
    """Auto-AVSR's CTC and teacher-forced attention loss for one unpadded clip."""
    import torch
    from espnet.nets.pytorch_backend.transformer.add_sos_eos import add_sos_eos
    from espnet.nets.pytorch_backend.transformer.mask import target_mask

    targets = labels.unsqueeze(0)
    lengths = torch.tensor([encoded.size(1)], device=encoded.device)
    ctc, _ = video.ctc(encoded, lengths, targets)
    inputs, expected = add_sos_eos(targets, video.sos, video.eos, video.ignore_id)
    logits, _ = video.decoder(inputs, target_mask(inputs, video.ignore_id), encoded, None)
    attention = video.criterion(logits, expected)
    # Weight each sentence comparably even when its number of subwords differs.
    return (video.ctc_weight * ctc + (1 - video.ctc_weight) * attention) / len(labels)


def selection_report(total, stock, prior_errors, adapted, has_prior, native):
    """A new adapter must win strictly in training and, on Mac, in production."""
    training = dict(stock=stock, previous=prior_errors, candidate=adapted)
    scores = native if native is not None else training
    selected = "previous" if has_prior and (native is not None or prior_errors < stock) else "stock"
    if (adapted < min(stock, prior_errors)
            and scores["candidate"] < min(scores["stock"], scores["previous"])):
        selected = "new"
    return dict(words=total, stock=scores["stock"], candidate=scores["candidate"],
                active=scores["candidate" if selected == "new" else selected], selected=selected,
                **({"training": training, "native": native} if native is not None else {}))


def train(speaker: str, epochs: int, progress=print, *, cache_dir=None, whole_phrases=False, native_check=None):
    import torch
    from avsr import ProjectionAdapter, Recognizer
    from corrections import training_samples

    progress("Preparing calibration and labeled clips")
    samples = load_samples(speaker)
    torch.manual_seed(42)
    shuffle = random.Random(42)
    model = Recognizer(training=True)
    cache = None
    if cache_dir is not None:
        from mac_training_cache import TrainingCache
        try:
            cache = TrainingCache(cache_dir, model, split(samples)[1], MAX_CORRECTIONS)
        except OSError:
            pass  # Fall back to normal training if a fingerprint cannot be read.
    name_sources = [] if cache_dir is not None else None
    confirmed = training_samples(speaker, kind="confirmed") if cache_dir is not None else ()
    training, held_out = prepare_training(model, samples, training_samples(speaker), cache,
                                         name_sources=name_sources, confirmations=confirmed)
    print(f"Using {len(training) - len(samples) + len(held_out)} labeled clips.", flush=True)
    if name_sources is not None:
        from name_training import examples
        progress("Checking corrected introductions for name clips")
        extra = examples(model, name_sources, samples, speaker_dir(speaker) / "name-spans.json")
        # The whole-phrase trial still refreshes isolated visual name matches.
        # Only the optimizer omits derived slices, to avoid weighting names twice.
        if not whole_phrases:
            training.extend(extra)
        print(f"Aligned {len(extra)} name examples.", flush=True)

    def score(adapter, *, fresh=False):
        if cache is None:
            return evaluate(model, held_out, adapter)
        return cache.errors(adapter, lambda: evaluate(model, held_out, adapter), fresh=fresh)

    total = sum(len(words(text)) for text, _ in held_out)
    progress("Checking the stock model on six held-out phrases")
    stock = score(None)
    print(f"Stock WER {stock}/{total} ({stock/total:.1%})", flush=True)
    if whole_phrases:
        # Match the independently scored transfer study's initialization.
        torch.manual_seed(42)
    adapter = ProjectionAdapter(model.video.proj_encoder)
    optimizer = torch.optim.AdamW(adapter.parameters(), lr=0.0015 if whole_phrases else 0.001)
    for epoch in range(epochs):
        progress(f"Training on your Mac · Pass {epoch + 1} of {epochs}")
        shuffle.shuffle(training)
        for labels, features in training:
            optimizer.zero_grad(set_to_none=True)
            encoded = model.encode(features, adapter)
            loss = joint_loss(model.video, encoded, labels)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(adapter.parameters(), 1, error_if_nonfinite=True)
            optimizer.step()
        print(f"Epoch {epoch + 1}/{epochs}", flush=True)

    progress("Comparing results on the six held-out phrases")
    # Every candidate must be freshly tested, even if its weights match a prior run.
    adapted = score(adapter.eval(), fresh=True)
    print(f"Candidate WER {adapted}/{total} ({adapted/total:.1%})")
    path = speaker_dir(speaker) / "adapter.pt"
    prior = model.adapter_for(speaker)
    prior_errors = score(prior) if prior else stock
    if cache is not None:
        cache.prune()
    native = None
    if native_check is not None and adapted < min(stock, prior_errors):
        progress("Checking the candidate in the Mac app")
        native = native_check(split(samples)[1], model.base_id, prior, adapter)
    report = selection_report(total, stock, prior_errors, adapted, prior is not None, native)
    if report["selected"] == "new":
        with atomic_writer(path) as out:
            torch.save({"base_id": model.base_id, "weights": adapter.state_dict()}, out)
        print(f"Activated {path}. The next request will use it.")
    elif report["selected"] == "previous":
        print(f"Keeping the existing adapter ({report['active']}/{total}).")
    else:
        if prior is not None:
            path.unlink(missing_ok=True)
        print("No improvement. Using stock weights.")
    return report



if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--speaker", default="parker")
    parser.add_argument("--epochs", type=int, default=4)
    args = parser.parse_args()
    if args.epochs < 1:
        parser.error("Use at least one epoch.")
    if not os.getenv("LIPSYNC_MODEL"):
        parser.error("Set LIPSYNC_MODEL to a visual checkpoint before training.")
    train(args.speaker, args.epochs)
