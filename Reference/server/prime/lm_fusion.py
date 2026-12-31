"""Frozen English LM shallow fusion on the public TaL split, research only.

Use the reviewed /work sources and vendor/auto_avsr, base.pth, prior.pt,
the extracted public study.tar with SOURCE notices and the intact authors'
lm_en_subword.zip (Drive 1g31HGxJnnOwYl17b70ObFQZ1TSnPvRQv). No downloads,
remote code, fitting or app integration. Run with CUDA and PyTorch 2.7.1.

    python -Bu prime/lm_fusion.py --public-data-only

Add --regression to evaluate one development winner on the previously used
TaL test split in the same process. No test-only mode or manual override.
Results are JSON lines. This uses attention_eval's beam six and final CTC
rescoring, unlike the authors' beam 40 with prefix CTC.

Architecture and token mapping from mpc001/Visual_Speech_Recognition_for_Multiple_Languages
at 5e1405db0ae816509fb312f9a578724c2e0de0c7, pipelines/model.py,
configs/LRS3_V_WER19.1.ini and espnet/nets/pytorch_backend/lm/transformer.py.
"""
import argparse
import hashlib
import io
import json
import math
import os
from pathlib import Path
import re
import sys
from types import SimpleNamespace
import zipfile

import torch
from torch import nn

if __package__:
    from . import align_transfer as public
else:
    import align_transfer as public

paired, beam, ft = public.paired, public.beam, public.ft
WIDTH, BATCH, VISUAL_TOP, LM_WEIGHT = 6, 6, 9, .3
OUT = Path("lm-fusion")
ESPNET = "3fafe4fb1ecfd42dc84a000f3f5eab3a940e9a98adb359db4f9a9e510fefecac"
ARCHIVE_SIZE = 200534038
ARCHIVE = "40154e6f2fa068380ac82a3eb3c6d5039ec83706773f89482d7bca39cc0b1060"
CONFIG = "6e2d2004e4066af3e5a3d74c53b0d648fd53904da07178671d1cbe28a206d548"
WEIGHTS = "c75aa39020dec98f432c8689b145d3f4cc407d4daa90a0c64202386c34f83c18"
EXPECTED = dict(model_module="transformer", backend="pytorch", n_vocab=5049,
                embed_unit=128, att_unit=512, head=8, unit=2048, layer=16,
                pos_enc="none", tie_weights=False, train_dtype="float32",
                dropout_rate=0., emb_dropout_rate=0., att_dropout_rate=0.)


class Block(nn.Module):
    """One causal Transformer block. The checkpoint uses ESPnet's 1e-12 epsilon."""

    def __init__(self, dim, heads, hidden):
        super().__init__()
        self.heads = heads
        self.self_attn = nn.ModuleDict({f"linear_{k}": nn.Linear(dim, dim)
                                        for k in ("q", "k", "v", "out")})
        self.feed_forward = nn.ModuleDict(dict(w_1=nn.Linear(dim, hidden), w_2=nn.Linear(hidden, dim)))
        self.norm_mha = nn.LayerNorm(dim, eps=1e-12)
        self.norm_ff = nn.LayerNorm(dim, eps=1e-12)

    def forward(self, x, previous):
        # Each query is the last position. Only this position and its ancestors
        # are present, so no causal triangle or padding mask is needed.
        z = self.norm_mha(x)
        q, k, v = (self.self_attn[f"linear_{name}"](z).view(len(x), self.heads, 1, -1)
                   for name in ("q", "k", "v"))
        kv = torch.cat((k, v), -1)
        if previous is not None:
            kv = torch.cat((previous, kv), 2)
        k, v = kv.chunk(2, -1)
        weights = (q @ k.transpose(-2, -1) / math.sqrt(q.size(-1))).softmax(-1)
        x = x + self.self_attn.linear_out((weights @ v).reshape_as(x))
        ff = self.feed_forward
        x = x + ff.w_2(torch.relu(ff.w_1(self.norm_ff(x))))
        return x, kv


class EnglishLM(nn.Module):
    """One token per call. Parameter names match the frozen checkpoint exactly."""

    def __init__(self, vocab=5049, embedding=128, dim=512, heads=8, hidden=2048, layers=16):
        super().__init__()
        self.embed = nn.Embedding(vocab, embedding)
        self.encoder = nn.Module()
        # Input projection uses torch LayerNorm (1e-5), followed by ReLU.
        # pos_enc=none means *no* sinusoid and no sqrt(dim) input scaling.
        self.encoder.embed = nn.Sequential(nn.Linear(embedding, dim), nn.LayerNorm(dim), nn.ReLU())
        self.encoder.encoders = nn.ModuleList(Block(dim, heads, hidden) for _ in range(layers))
        self.encoder.after_norm = nn.LayerNorm(dim, eps=1e-12)
        self.decoder = nn.Linear(dim, vocab)

    def forward(self, token, cache=None):
        x = self.encoder.embed(self.embed(token))
        layers = self.encoder.encoders
        if cache is None:
            cache = [None] * len(layers)
        updated = []
        for block, previous in zip(layers, cache, strict=True):
            x, kv = block(x, previous)
            updated.append(kv)
        return self.decoder(self.encoder.after_norm(x)).log_softmax(-1), updated


def verified_state(model, packet):
    expected = model.state_dict()
    if not isinstance(packet, dict) or packet.keys() != expected.keys():
        raise ValueError("Wrong language model keys")
    for key, tensor in packet.items():
        if (type(tensor) is not torch.Tensor or tensor.dtype != torch.float32
                or tensor.layout != torch.strided or tensor.shape != expected[key].shape
                or not torch.isfinite(tensor).all()):
            raise ValueError("Invalid language model tensor")
    model.load_state_dict(packet, strict=True)
    return model.eval().requires_grad_(False)


def load_lm(path):
    # The pins are full-file hashes measured on the authors' public release.
    # Verify the bytes that will actually be loaded. Never extract the ZIP,
    # dynamically import a model_module or relax the weights-only loader.
    if (path.is_symlink() or not path.is_file() or path.stat().st_size != ARCHIVE_SIZE
            or ft.public_path(path) != path.absolute()):
        raise ValueError("Expected the local English LM archive")
    with path.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != ARCHIVE:
            raise ValueError("Wrong English LM archive digest")
        with zipfile.ZipFile(stream) as archive:
            conf = archive.read("lm_en_subword/model.json")
            data = archive.read("lm_en_subword/model.pth")
    if (hashlib.sha256(conf).hexdigest() != CONFIG or hashlib.sha256(data).hexdigest() != WEIGHTS):
        raise ValueError("Wrong English LM component digest")
    config = json.loads(conf)
    if any(config.get(key) != value for key, value in EXPECTED.items()):
        raise ValueError("Unexpected language model architecture")
    packet = torch.load(io.BytesIO(data), map_location="cpu", weights_only=True)
    return verified_state(EnglishLM(), packet)


class FusionDecoder:
    """Pass both caches through the existing beam's parent selection."""

    def __init__(self, decoder, lm):
        self.decoder = decoder
        self.lm = lm

    def forward_one_step(self, ids, causal, memory, valid, cache):
        depth = len(self.lm.encoder.encoders)
        visual_cache, language_cache = (None, None) if cache is None else (cache[:-depth], cache[-depth:])
        visual, visual_cache = self.decoder.forward_one_step(ids, causal, memory, valid, visual_cache)
        language, language_cache = self.lm(ids[:, -1], language_cache)
        if language.shape != visual.shape:
            raise ValueError("Unaligned language and visual vocabularies")
        # Limit every extension to visual evidence before looking at LM scores.
        # Blank and unknown have IDs 0 and 1. SOS=EOS cannot terminate at step 0.
        visual = visual.float().clone()
        visual[:, :2] = -torch.inf
        if ids.size(1) == 1:
            visual[:, -1] = -torch.inf
        values, indices = visual.topk(VISUAL_TOP, dim=-1)
        # beam.read multiplies the accumulated score by .9 and subtracts .1
        # times the unpadded CTC cost. Effective LM coefficient must remain .3.
        values += (LM_WEIGHT / .9) * language.gather(1, indices)
        if not torch.isfinite(values).all():
            raise ValueError("Nonfinite fused scores")
        scores = torch.full_like(visual, -torch.inf).scatter_(1, indices, values)
        return scores, [*visual_cache, *language_cache]


def with_lm(video, lm):
    # Keep the original model and the standard beam code unchanged.
    return SimpleNamespace(encoder=video.encoder, proj_encoder=video.proj_encoder,
                           decoder=FusionDecoder(video.decoder, lm), ctc=video.ctc,
                           blank=video.blank, sos=video.sos, eos=video.eos)


def verify_tokens(tokens, video, units):
    rows = [row.split() for row in units.read_text().splitlines()]
    if (len(rows) != 5047 or any(len(row) != 2 or row[1] != str(i)
                                for i, row in enumerate(rows, 1))
            or tokens != ["<blank>", *(row[0] for row in rows), "<eos>"]
            or tokens[1] != "<unk>" or len(set(tokens)) != 5049
            or (video.blank, video.sos, video.eos, video.odim, video.ctc_weight) != (0, 5048, 5048, 5049, .1)):
        raise ValueError("Wrong decoder or English subword IDs")


def visual_model():
    vendor = ft.SERVER / "vendor/auto_avsr"
    root = vendor / "espnet"
    # Stock 182b62837773ab01052d4ac21ef1d2203ea7d267, before importing avsr.
    digest = hashlib.sha256()
    for source in sorted(root.rglob("*.py")):
        if source.resolve() != source:
            raise ValueError("Linked vendor source")
        digest.update(source.relative_to(root).as_posix().encode() + b"\0"
                      + hashlib.sha256(source.read_bytes()).digest())
    if digest.hexdigest() != ESPNET:
        raise ValueError("Unexpected Auto-AVSR sources")
    base, prior = Path("base.pth"), Path("prior.pt")
    spm = vendor / "spm/unigram"
    units = spm / "unigram5000_units.txt"
    for path, expected in ((units, public.UNITS), (spm / "unigram5000.model", public.TOKENIZER),
                           (base, paired.BASE), (prior, paired.PUBLIC_PRIOR)):
        if ft.public_path(path) != path.absolute() or paired.digest(path) != expected:
            raise ValueError("Unexpected base, prior or vocabulary")
    os.environ.update(AUTO_AVSR_ROOT=str(vendor), LIPSYNC_MODEL=str(base.resolve()))
    sys.path.insert(0, str(vendor))
    from avsr import Recognizer

    model = Recognizer(training=True)
    verify_tokens(model.tokens, model.video, units)
    params = ft.configure(model.video, SimpleNamespace(layers=list(range(12)), train_projection=True))
    origin = ft.initialize_public(params, prior, paired.PUBLIC_PRIOR, paired.BASE)
    if origin in (paired.SPLIT, public.TEST):
        raise ValueError("The prior cannot come from an evaluation split")
    model.video.eval().requires_grad_(False).cuda()
    return model


def cohort(model, split):
    fingerprint, n, words = {"dev": (paired.SPLIT, 97, 761), "test": (public.TEST, 101, 812)}[split]
    folder = public.checked_folder(split)
    # ft.dataset checks the ordered frame and text hashes and label alignment.
    # Drop all labels before *any* frontend, encoder, beam or language scoring.
    rows, actual = ft.dataset(SimpleNamespace(data=folder, limit=None), model)
    if actual != fingerprint or len(rows) != n:
        raise ValueError("Unexpected evaluation set")
    manifest = json.loads((public.checked_folder(split) / "manifest.json").read_bytes())
    labels = {row["id"]: row["reference"] for row in manifest}
    rows = sorted([(length, path, sha, None) for length, path, sha, _ in rows], key=lambda row: row[0])
    ids = [row[1].stem for row in rows]
    groups = [paired.speaker(key) for key in ids]
    refs = [labels[key] for key in ids]
    counts = [len(beam.ev.words(ref)) for ref in refs]
    if len(set(groups)) != 12 or sum(counts) != words or set(ids) != labels.keys():
        raise ValueError("Wrong public split or speaker alignment")
    inputs = []
    for start in range(0, n, BATCH):
        chunk = rows[start:start + BATCH]
        features = ft.frontend(model.video, chunk, "cuda")
        # Preserve attention_eval's exact batching and padding, without targets.
        inputs.append(([(x[:row[0]], None) for x, row in zip(features, chunk, strict=True)], []))
    return SimpleNamespace(inputs=inputs, ids=ids, refs=refs, groups=groups, counts=counts,
                           fingerprint=fingerprint, split=split)


MARKERS = set("""no not never none without cannot cant dont wont zero one two three four five six seven
eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty
thirty forty fifty sixty seventy eighty ninety hundred thousand million billion trillion half quarter
minus negative percent""".split())


def markers(text):
    words = re.findall(r"[a-z0-9']+", text.lower().replace("’", "'"))
    return [w for w in words if w in MARKERS or w.endswith("n't") or any(c.isdigit() for c in w)]


def guarded(original, candidate):
    """Allow one word substitution only. Use no labels or prompt vocabulary."""
    a, b = original[0], candidate[0]
    before, after = beam.ev.words(a), beam.ev.words(b)
    if (len(before) != len(after) or markers(a) != markers(b)
            or sum(x != y for x, y in zip(before, after)) != 1):
        return original
    return candidate


def describe(data, predictions, baseline=None):
    metrics, errors = paired.metrics(data.refs, predictions)
    # Include the existing per-clip Prime reward, separate from corpus WER.
    metrics["reward"] = sum(max(0., 1 - e / n) for e, n in zip(errors, data.counts, strict=True)) / len(errors)
    metrics["marker_mismatch_clips"] = sum(markers(ref) != markers(row[0])
                                          for ref, row in zip(data.refs, predictions, strict=True))
    if baseline is not None:
        prior, before = baseline
        delta = paired.compare(data.groups, data.counts, before, errors)
        delta["lost_exact"] = sum(x == 0 < y for x, y in zip(before, errors, strict=True))
        delta["changed"] = sum(beam.ev.words(x[0]) != beam.ev.words(y[0])
                               for x, y in zip(prior, predictions, strict=True))
        delta["marker_changes"] = sum(markers(x[0]) != markers(y[0])
                                      for x, y in zip(prior, predictions, strict=True))
        metrics["vs_prior"] = delta
    return metrics, errors


def select(scores):
    """Only a development win with no lost exact clips or extra insertions."""
    if (set(scores) != {"prior", "fusion", "guarded"}
            or any((s["clips"], s["words"]) != (97, 761) for s in scores.values())):
        raise ValueError("Expected a complete development comparison")
    prior = scores["prior"]
    if (prior["errors"], prior["exact"]) != (435, 5):
        raise ValueError("Development prior failed to reproduce")
    eligible = []
    for name in ("guarded", "fusion"):
        s = scores[name]
        delta = s["vs_prior"]
        if (s["errors"] < prior["errors"] and s["exact"] >= prior["exact"]
                and delta["lost_exact"] == 0 and s["insertions"] <= prior["insertions"]
                and s["marker_mismatch_clips"] <= prior["marker_mismatch_clips"]
                and delta["speakers_improved"] > delta["speakers_hurt"]):
            eligible.append(name)
    return min(eligible, key=lambda k: (scores[k]["errors"], -scores[k]["exact"]), default=None)


def write(name, report):
    with (OUT / name).open("x") as stream:
        json.dump(report, stream, allow_nan=False)


def compare(model, lm, split, winner=None):
    if (split == "dev" and winner is not None) or (split == "test" and winner not in ("fusion", "guarded")):
        raise ValueError("Expected a frozen policy for regression only")
    data = cohort(model, split)
    prior = beam.predict(model, data.inputs, WIDTH)
    control, errors = describe(data, prior)
    if (control["errors"], control["exact"]) != {"dev": (435, 5), "test": (560, 0)}[split]:
        raise ValueError("The public prior failed to reproduce")
    public.log("score", split=split, arm="prior", **control)
    fused = SimpleNamespace(tokens=model.tokens, video=with_lm(model.video, lm))
    decoded = beam.predict(fused, data.inputs, WIDTH)
    scores = {"prior": control}
    arms = ("fusion", "guarded") if split == "dev" else (winner,)
    for name in arms:
        predictions = (decoded if name == "fusion" else
                       [guarded(x, y) for x, y in zip(prior, decoded, strict=True)])
        scores[name], _ = describe(data, predictions, (prior, errors))
        public.log("score", split=split, arm=name, **scores[name])
        if split == "dev":
            write(name + ".pred", [dict(id=k, text=p[0]) for k, p in zip(data.ids, predictions, strict=True)])
    if split == "dev":
        winner = select(scores)
    report = dict(split=split, dataset_sha256=data.fingerprint, base_sha256=paired.BASE,
                  prior_sha256=paired.PUBLIC_PRIOR, lm_sha256=WEIGHTS, archive_sha256=ARCHIVE,
                  decoder="attention_ctc", beam=WIDTH, visual_top=VISUAL_TOP, lm_weight=LM_WEIGHT,
                  batch_size=BATCH, speakers=12, bootstrap_draws=paired.DRAWS,
                  bootstrap_seed=paired.SEED, scores=scores, winner=winner)
    write("decision.json" if split == "dev" else "regression.json", report)
    return winner


@torch.inference_mode()
def main(regression):
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    if not torch.cuda.is_available():
        raise RuntimeError("Use a dedicated public CUDA workspace")
    if ft.public_path(OUT) != OUT.absolute() or OUT.is_symlink() or OUT.exists():
        raise ValueError("Expected a fresh lm-fusion output directory")
    model = visual_model()
    lm = load_lm(Path("lm_en_subword.zip")).cuda()
    OUT.mkdir(mode=0o700)
    winner = compare(model, lm, "dev")
    public.log("decision", winner=winner, regression=bool(winner and regression))
    if winner and regression:
        compare(model, lm, "test", winner)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    cli.add_argument("--regression", action="store_true", help="Score one policy only if development passes")
    args = cli.parse_args()
    os.umask(0o077)
    main(args.regression)
