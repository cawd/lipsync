"""Training-only CMUdict CTC supervision on a single masked visual forward.

Keep CMUdict and its LICENSE external. The pinned revision is
74790861f652b15e4ac49015a90074ad62a27690 from https://github.com/cmusphinx/cmudict.
Use frozen_states to train a fresh head on cached frontend features. Then
head.eval().requires_grad_(False) and joint_states(detach=False) let the
auxiliary loss train only the upstream visual layers. No inference dependency.
"""
from dataclasses import dataclass
from hashlib import sha256
from operator import index
from pathlib import Path
import re

import torch
from torch import nn
from torch.nn import functional as F
from torch.nn.utils.rnn import pad_sequence

if __package__:
    from . import finetune as ft
else:
    import finetune as ft

DICT_SHA256 = "81917843c7f44ce2b094ac63873c2c7a4cf802040792c455ba3ca406891c3d22"
LICENSE_SHA256 = "bd4ce8e44170a5f9f481310ca85c51de3c4f851a65e679b40e603b143bd3542a"
PHONES = tuple("AA AE AH AO AW AY B CH D DH EH ER EY F G HH IH IY JH K L M N NG OW OY "
               "P R S SH T TH UH UW V W Y Z ZH".split())
# Optional coarse control by lip closure, teeth contact, tongue location,
# rounding and aperture. A fixed heuristic, with no learned visual equivalences.
VISEMES = ("P B M", "F V", "TH DH", "T D N L", "S Z", "SH ZH CH JH", "K G NG HH",
           "R ER", "W UW UH", "OW OY AO", "IY IH Y", "EH EY AE", "AA AH AW AY")


def _checked(path, expected):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"Missing or linked CMUdict file {path.name}")
    data = path.read_bytes()
    if sha256(data).hexdigest() != expected:
        raise ValueError(f"Unverified CMUdict file {path.name}")
    return data


def _words(text):
    # Keep contractions, dotted acronyms and compounds intact. Leave digits,
    # unknown symbols and non-English text visible to the OOV check.
    text = text.lower().replace("’", "'").replace("‘", "'")
    return [w for w in re.split(r'[\s,;:!?"“”()\[\]{}…—–]+', text) if w.strip(".")]


@dataclass(frozen=True)
class Lexicon:
    entries: dict[str, tuple[int, ...]]
    classes: int

    def _lookup(self, text):
        return [self.entries.get(w) or self.entries.get(w.rstrip(".")) for w in _words(text)]

    def encode(self, text):
        """Unnumbered dictionary pronunciations, without stress or word separators."""
        words = self._lookup(text)
        if not words or not all(words):
            return None
        return tuple(i for seq in words for i in seq)

    def coverage(self, texts):
        count = covered = words = known = 0
        for text in texts:
            seqs = self._lookup(text)
            count += 1
            covered += int(bool(seqs) and all(seqs))
            words += len(seqs)
            known += sum(s is not None for s in seqs)
        return dict(utterances=count, covered=covered, words=words, known=known)


def load_dictionary(folder, visemes=False):
    folder = Path(folder)
    _checked(folder / "LICENSE", LICENSE_SHA256)
    raw = _checked(folder / "cmudict.dict", DICT_SHA256)
    groups = VISEMES if visemes else PHONES
    ids = {phone: i for i, group in enumerate(groups, 1) for phone in group.split()}
    entries = {}
    for line in raw.decode("utf-8").splitlines():
        word, *symbols = line.partition("#")[0].split()
        if re.search(r"\(\d+\)$", word):
            continue
        if word in entries or not symbols:
            raise ValueError("Invalid primary pronunciation")
        entries[word] = tuple(ids[s.rstrip("012")] for s in symbols)
    return Lexicon(entries, len(groups) + 1)


def make_head(classes, width=768):
    """Blank is class zero in both vocabularies."""
    if classes < 2 or width < 1:
        raise ValueError("Invalid phone head dimensions")
    return nn.Linear(width, classes)


def feasible(target, frames):
    """CTC requires one extra blank between each identical adjacent pair."""
    return (target is not None and len(target) > 0
            and len(target) + sum(a == b for a, b in zip(target, target[1:])) <= frames)


def _finite(value):
    if not torch.isfinite(value).all():
        raise ValueError("Non-finite phone training value")
    return value


def ctc_loss(head, states, targets, lengths):
    """Mean of length-normalized utterance costs over non-None rows only.

    Pass None for excluded utterances (including infeasible targets).
    Missing labels never remove a row from the main model's forward pass.
    """
    lengths = [index(n) for n in lengths]
    if (states.ndim != 3 or states.size(2) != head.in_features or not states.is_floating_point()
            or not states.size(0) == len(targets) == len(lengths)
            or not lengths or any(n < 1 or n > states.size(1) for n in lengths)):
        raise ValueError("Invalid phone state shape or lengths")
    keep = [i for i, t in enumerate(targets) if t is not None]
    if not keep:
        # Differentiable zero even if skipped rows contain non-finite padding.
        return head(states[:0].to(head.weight.dtype)).float().sum()
    seqs = [tuple(map(index, targets[i])) for i in keep]
    sizes = [lengths[i] for i in keep]
    if any(not feasible(t, n) or min(t) < 1 or max(t) >= head.out_features
           for t, n in zip(seqs, sizes, strict=True)):
        raise ValueError("Invalid or infeasible phone target")
    steps = torch.tensor(sizes, dtype=torch.long, device="cpu")
    counts = torch.tensor([len(t) for t in seqs], dtype=torch.long, device="cpu")
    labels = torch.tensor([j for t in seqs for j in t], dtype=torch.long, device=states.device)
    x = states if len(keep) == len(targets) else states.index_select(
        0, torch.tensor(keep, device=states.device))
    valid = torch.arange(x.size(1), device=x.device)[None, :] < steps.to(x.device)[:, None]
    x = x.masked_fill(~valid[..., None], 0.)
    with torch.autocast(x.device.type, enabled=False):
        logits = head(x.to(head.weight.dtype)).float()
        logp = logits.log_softmax(-1).transpose(0, 1).contiguous()
        costs = F.ctc_loss(logp, labels, steps, counts, blank=0, reduction="none")
        return _finite((costs / counts.to(x.device)).mean())


def _capture(video, features, block, forward, detach):
    if block not in (6, "final"):
        raise ValueError("Use block 6 or 'final'")
    if video.training or not features or any(x.ndim != 2 or not len(x) for x in features):
        raise ValueError("Expected eval-mode video and unpadded feature sequences")
    layer = video.encoder if block == "final" else video.encoder.encoders[5]
    captured = []

    def record(_layer, _inputs, output):
        x = output[0]
        if isinstance(x, tuple):  # Relative-position Conformer returns (states, positions).
            x = x[0]
        captured.append(x.detach() if detach else x)

    hook = layer.register_forward_hook(record)
    try:
        result = forward()
    finally:
        hook.remove()
    lengths = [len(x) for x in features]
    if (len(captured) != 1 or captured[0].ndim != 3
            or captured[0].shape[:2] != (len(lengths), max(lengths))):
        raise ValueError("Expected one frame-aligned encoder pass")
    x = captured[0]
    valid = torch.arange(x.size(1), device=x.device)[None, :] < x.new_tensor(
        lengths, dtype=torch.long)[:, None]
    x = x.masked_fill(~valid[..., None], 0.)
    if block == 6:
        # Fixed per-frame normalization keeps the auxiliary gradient out of
        # the final encoder's learnable affine parameters.
        x = F.layer_norm(x.float(), (x.size(-1),))
    return result, _finite(x)


def joint_states(video, batch, block=6, *, detach=False):
    """Return untouched main scalar and B,T,D states in the same batch order."""
    main, states = _capture(video, [x for x, _ in batch], block,
                            lambda: ft.joint_loss(video, batch), detach)
    return _finite(main), states


@torch.no_grad()
def frozen_states(video, features_list, block=6):
    """Compute head-pretraining features without decoder, labels or a grad tape."""
    def encode():
        x = pad_sequence(features_list, batch_first=True)
        lengths = x.new_tensor([len(f) for f in features_list], dtype=torch.long)
        valid = torch.arange(x.size(1), device=x.device)[None, :] < lengths[:, None]
        return ft.encode(video, x, valid[:, None, :])

    return _capture(video, features_list, block, encode, True)[1]
