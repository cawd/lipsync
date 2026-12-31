"""Fixed public FLARE Large adaptation and blinded SoniSpeech prediction.

Run separately from /work on a BF16 CUDA worker. Extract conversation/ and
reserve/ here, plus faces/ for the second command. Use the authors' tokenizer
flare/data_demo/bpe_model/spm_unigram1000.model at FLARE commit 7c8f76c788a01f9270a3badfd2eeab45a979c44a,
placed beside this script. Pre-stage flare-large.pt once for concurrent runs.

    python -Bu prime/flare_adapt.py --public-data-only predict --view lips --dev
    python -Bu prime/flare_adapt.py --public-data-only predict --view both --faces-sha256 SHA

--quick runs only the true 24-shot and frozen arms, without opening the 300
training examples. Rerun without --quick to extend. Each complete arm is saved
atomically for resumption. Return only flare-lips/ and flare-both/ privately.
Use score locally after collecting both sets. No training weights are exported.

The primary comparison is 5–8-word regression against the prior with 24 clips,
then the previous conversational reader with the same additional 300 examples.
The roles match across readers. Their pretraining, visual inputs, objectives,
and use of extra TaL examples differ. All 200 messages use identical beam six,
without a language model or prompt list. The single speaker is shared across
sessions. This check does not establish transfer to a new person.
"""
import argparse
from copy import copy
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import random
import re
import signal
import time

import torch
from torch import nn
from torch.nn import functional as F
from torch.nn.utils.rnn import pad_sequence

if __package__:
    from . import conversation_transfer as control, dual_flare as dual
    from .usr2_eval import read_inputs
else:
    import conversation_transfer as control
    import dual_flare as dual
    from usr2_eval import read_inputs

session = control.session
paired = session.paired
require, digest, ft = session.require, paired.digest, dual.ft
SPM = "2a9036f4b50ae0de2a430fc3e9b1e87891e3ecbf56935496e824d9efe032056a"
VOCAB = "de6d5ada8da0f161c059d70d40041b5c3cceadeccfb8fb04531e81c16324224c"
CONVERSATION = "f38180cd91425693921f622aea17382bd715d5d828e1f00c45e9bae70b1bcb47"
MANIFEST = "147142e9a340aa532507513a87fdb2d47b495548e29670a3dcc8119b3cbb389b"
SOURCE = "1b12a90641ed557a6c7152b9fafc21312b6c0eda55813c5470a9f78646fb1275"
PROJECTION = "post_extract_proj.weight"
QUICK = ("support24", "frozen")
FULL = QUICK + ("conversation324", "conversation300")
SEED, RANK, PASSES, BATCH = 42, 16, 4, 6
SMALL_LR, LARGE_LR = .00125, 1e-5


def protocol(view, face_sha, arm):
    require(arm in FULL and ((view == "lips" and face_sha is None) or
            (view == "both" and re.fullmatch("[0-9a-f]{64}", face_sha or ""))), "Invalid view or face pin")
    small = arm in ("support24", "conversation324")
    large = arm in ("conversation300", "conversation324")
    return dict(version=1, view=view, arm=arm, faces_sha256=face_sha, index_sha256=control.INDEX,
                support_sha256=session.SUPPORT if small else None, conversation_sha256=CONVERSATION if large else None,
                revision=dual.REV, weights_sha256=dual.CHECKSUM, tokenizer_sha256=SPM, beam=dual.BEAM,
                decoder="flare_attention", seed=SEED, label_smoothing=.1, passes=PASSES,
                small=dict(projection=PROJECTION, rank=RANK, lr=SMALL_LR, steps=24*PASSES) if small else None,
                large=dict(encoder_layers=18, projection=True, lr=LARGE_LR, batch=BATCH,
                           steps=300*PASSES//BATCH, bf16=True, mirror=True, time_mask=True) if large else None)


def directory(name):
    folder = Path(name)
    require(not folder.is_symlink() and ft.public_path(folder) == folder.absolute(), "Linked public directory")
    return folder


def reserve():
    root = directory("reserve")
    support, held = session.split(session.read(root / "index.json", control.INDEX))
    inventory = {r["path"] for r in support + held if r["path"]} | {"reserve/index.json", "reserve/SOURCE.txt"}
    require(all(p.is_file() and not p.is_symlink() for p in root.iterdir())
            and {str(p) for p in root.iterdir()} == inventory and digest(root / "SOURCE.txt") == session.SOURCE,
            "Worker must contain exactly the reviewed reserve, without answers")
    return support, held


def conversation(support, held):
    root = directory("conversation")
    manifest = session.read(root / "manifest.json", MANIFEST)
    clips, fingerprint = read_inputs(root, None)
    require(len(clips) == 300 and fingerprint == CONVERSATION and digest(root / "SOURCE.txt") == SOURCE,
            "Unexpected conversational training set")
    seen = {r["sha256"] for r in support + held}
    texts = {control.pack.normalize(r["reference"]) for r in support}
    result = []
    for item, (path, signature, ref) in zip(manifest, clips, strict=True):
        key = item["id"]
        require(path.stem == key and re.fullmatch("train_[0-9]{5}", key) and key != "train_01446"
                and signature.hex() not in seen and control.pack.normalize(ref) not in texts,
                "Unapproved or overlapping training example")
        result.append(dict(id=key, path=str(path), frames=path.stat().st_size // ft.FRAME_BYTES,
                           sha256=signature.hex(), role="fit", reference=ref))
    return result


def face_index(rows, records, *, complete):
    require(isinstance(rows, list) and len(rows) == 524, "Expected all 524 face records")
    result, seen = {}, set()
    for row in rows:
        require(isinstance(row, dict) and set(row) == {"id", "frames", "sha256"}, "Unexpected face metadata")
        key, n, h = row["id"], row["frames"], row["sha256"]
        require(re.fullmatch("(train|test)_[0-9]{5}", key) and key not in result and type(n) is int
                and ((n == 0 and h is None) or (5 <= n <= 375 and re.fullmatch("[0-9a-f]{64}", h or "")
                                                and h not in seen)), "Invalid or repeated face record")
        seen.add(h)
        result[key] = row
    ids = {r["id"] for r in records}
    require(len(ids) == len(records) and ids <= result.keys() and (not complete or ids == result.keys()),
            "Unexpected face cohort")
    for r in records:
        face = result[r["id"]]
        require(not face["frames"] or (face["frames"] == r["frames"] and face["sha256"] != r["sha256"]),
                "Face and lip streams duplicated or out of sync")
    return result


def faces(pin, records, complete=False):
    if not pin:
        return {}
    root = directory("faces")
    result = face_index(session.read(root / "index.json", pin), records, complete=complete)
    require({p.stem for p in root.glob("*.face")} == {k for k, r in result.items() if r["frames"]}
            and all(p.is_file() and not p.is_symlink() for p in root.iterdir()), "Wrong face files")
    return result


def checked_file(path, row):
    require(path.is_file() and not path.is_symlink() and 5 <= row["frames"] <= 375 and
            path.stat().st_size == row["frames"] * ft.FRAME_BYTES, "Invalid clip")
    raw = path.read_bytes()
    require(sha256(raw).hexdigest() == row["sha256"], "Changed clip")
    return raw


def pixels(row, index):
    lip = checked_file(Path(row["path"]), row)
    face = index[row["id"]] if index else None
    if not face or not face["frames"]:
        return lip, None
    return lip, checked_file(Path("faces") / (row["id"] + ".face"), face)


def tokenizer(path, pieces):
    import sentencepiece
    require(not path.is_symlink() and digest(path) == SPM, "Incorrect FLARE tokenizer")
    sp = sentencepiece.SentencePieceProcessor(model_file=str(path))
    require(sha256("\n".join(pieces).encode()).hexdigest() == VOCAB
            and [sp.id_to_piece(i) for i in range(len(sp))] == pieces, "Unmatched tokenizer or vocabulary")
    return sp


def target(sp, text):
    cleaned = " ".join(re.findall("[a-z0-9']+", text.casefold()))
    ids = sp.encode(cleaned, out_type=int)
    require(ids and all(4 <= i < 1000 for i in ids), "Unknown or special token in a training cue")
    return ids


def visual_memory(model, streams, valid, adapter=None):
    """Batched form of Flare.encode after the fixed per-video feature extractor."""
    b, t = valid.shape
    normalized = model.norm(streams, "layer_norm")
    x = model.linear(normalized, "post_extract_proj")
    if adapter is not None:
        x = x + adapter(normalized)
    omega = 1e6 ** (-torch.arange(0, 64, 2, device=x.device).float()/64)
    angle = torch.outer(torch.arange(t, device=x.device).float(), omega).repeat(1, 2)
    cos, sin = angle.cos().to(x.dtype), angle.sin().to(x.dtype)

    def rotate(a):
        left, right = a.chunk(2, -1)
        return a*cos + torch.cat((-right, left), -1)*sin

    def mlp(z, p):
        return model.linear(F.silu(model.linear(z, p+"gate_proj")) * model.linear(z, p+"up_proj"), p+"down_proj")

    for layer in range(model.depth):
        root = f"encoder.layers.{layer}."
        x = x + .5*mlp(model.rms(x, root+"input_layernorm1"), root+"mlp1.")
        y = model.rms(x, root+"input_layernorm2")
        p = root+"self_attn."
        q, k, v = (model.linear(y, p+c+"_proj").view(b, t, -1, 64).transpose(1, 2) for c in "qkv")
        n = q.size(1)//k.size(1)
        y = F.scaled_dot_product_attention(rotate(q), rotate(k).repeat_interleave(n, 1),
                                           v.repeat_interleave(n, 1), attn_mask=valid[:, None, None, :])
        x = x + model.linear(y.transpose(1, 2).flatten(2), p+"o_proj")
        p = root+"conv.net."
        y = F.glu(model.linear(model.rms(x, p+"0"), p+"1"))
        # Padding keys are masked above. The convolution also needs zeros
        # AFTER its biased pointwise transform, before mixing adjacent frames.
        y = y.masked_fill(~valid[..., None], 0.)
        y = F.conv1d(y.transpose(1, 2), model.w[p+"4.conv.weight"], model.w[p+"4.conv.bias"],
                     padding=7, groups=y.size(-1)).transpose(1, 2)
        x = x + model.linear(F.silu(model.rms(y, p+"6")), p+"8")
        x = x + .5*mlp(model.rms(x, root+"input_layernorm3"), root+"mlp2.")
        x = model.rms(x, root+"post_layernorm")
    return x


def teacher_logits(model, ids, memory, valid):
    """Compute all causal prefix scores in one pass. Keep the text model frozen."""
    table = model.w["decoder.embed_tokens.weight"]
    x = F.embedding(ids, table)
    half = x.size(-1)//2
    freq = torch.exp(torch.arange(half, device=x.device)*(-math.log(10000)/(half-1)))
    pos = torch.outer(torch.arange(2, 2+x.size(1), device=x.device).float(), freq)
    x = x + torch.cat((pos.sin(), pos.cos()), -1)

    def heads(a):
        return a.view(len(a), a.size(1), 4, -1).transpose(1, 2)

    for layer in range(6):
        root = f"decoder.layers.{layer}."
        for name, causal in (("self_attn", True), ("encoder_attn", False)):
            p = root + name + "."
            z = model.norm(x, root+name+"_layer_norm")
            q = heads(model.linear(z, p+"q_proj"))
            k, v = (heads(model.linear(z if causal else memory, p+c+"_proj")) for c in "kv")
            y = F.scaled_dot_product_attention(q, k, v, is_causal=causal,
                                               attn_mask=None if causal else valid[:, None, None, :])
            x = x + model.linear(y.transpose(1, 2).flatten(2), p+"out_proj")
        z = model.norm(x, root+"final_layer_norm")
        x = x + model.linear(F.relu(model.linear(z, root+"fc1")), root+"fc2")
    return F.linear(model.norm(x, "decoder.layer_norm"), table).float()


def loss(model, batch, adapter=None):
    features, labels = zip(*batch)
    streams = pad_sequence(features, batch_first=True)
    lengths = torch.tensor([len(x) for x in features], device=streams.device)
    valid = torch.arange(streams.size(1), device=streams.device)[None] < lengths[:, None]
    memory = visual_memory(model, streams, valid, adapter)
    # Fairseq starts with </s>=2, also the final target. Ignore <pad>=1.
    y = pad_sequence(labels, batch_first=True, padding_value=1)
    logits = teacher_logits(model, y[:, :-1], memory, valid)
    return F.cross_entropy(logits.transpose(1, 2), y[:, 1:], ignore_index=1, label_smoothing=.1)


@torch.no_grad()
def parity(model, streams, labels):
    """Check teacher scores against the frozen single-clip path before fitting."""
    valid = torch.ones((1, len(streams)), dtype=torch.bool, device=streams.device)
    memory = visual_memory(model, streams[None], valid)
    expected = copy(model)
    expected.visual_streams = lambda frames, face=None: frames
    with torch.device(streams.device):
        hidden = expected.encode(streams)
        context = [tuple(model.linear(hidden, f"decoder.layers.{i}.encoder_attn.{c}_proj")
                         .view(1, len(streams), 4, -1).transpose(1, 2) for c in "kv") for i in range(6)]
        inputs = labels[None, :-1]
        scores = model.next_token(inputs, context)
    predicted = teacher_logits(model, inputs, memory, valid)[:, -1].log_softmax(-1)
    torch.testing.assert_close(memory[0], hidden, atol=.002, rtol=.001)
    torch.testing.assert_close(predicted, scores, atol=.002, rtol=.001)


@torch.no_grad()
def cache(model, rows, face_data, sp, mirror):
    require(all(r["role"] == "fit" and r["reference"] for r in rows), "Only labeled training rows")
    device = model.w[PROJECTION].device
    output = []
    for r in rows:
        lip, face = pixels(r, face_data)
        def frames(raw):
            return torch.frombuffer(bytearray(raw), dtype=torch.uint8).view(-1, 88, 88).to(device)
        x = frames(lip)
        f = frames(face) if face else None
        clean = model.visual_streams(x, face=f)
        alt = model.visual_streams(x.flip(-1), face=None if f is None else f.flip(-1)) if mirror else clean
        labels = torch.tensor([2, *target(sp, r["reference"]), 2], device=device)
        if not output:
            parity(model, clean, labels)
        output.append((clean, alt, labels))
    return output


def batches(count, small):
    order, views = random.Random(SEED), random.Random(SEED+1)
    indices = list(range(count))
    size = 1 if small else BATCH
    for epoch in range(PASSES):
        order.shuffle(indices)
        for i in range(0, count, size):
            yield epoch, [(k, views.getrandbits(64)) for k in indices[i:i+size]]


def augment(record, seed):
    # The two streams always undergo the same reflection and short temporal mask.
    rng = random.Random(seed)
    x = record[int(rng.random() < .5)]
    n = rng.randint(0, min(7, len(x)//8))
    if not n:
        return x
    offset = rng.randint(0, len(x)-n)
    out = x.clone()
    out[offset:offset+n] = x.mean(0)
    return out


def trainable(name):
    return name in (PROJECTION, "post_extract_proj.bias") or (
        name.startswith("encoder.layers.") and name.endswith((".weight", ".bias")))


def fit(base, records, small, deadline):
    """Use a separate reader. Only cloned encoder tensors or the adapter receive gradients."""
    require(len(records) == (24 if small else 300), "Incomplete training arm")
    model = copy(base)
    model.w = base.w.copy()
    projection = model.w[PROJECTION]
    device = projection.device
    torch.manual_seed(SEED)
    adapter = None
    if small:
        adapter = nn.Sequential(nn.Linear(projection.size(1), RANK, bias=False),
                                nn.Linear(RANK, projection.size(0), bias=False)).to(device)
        nn.init.zeros_(adapter[1].weight)
        params = list(adapter.parameters())
    else:
        params = []
        for key, tensor in base.w.items():
            if trainable(key):
                model.w[key] = tensor.detach().clone().requires_grad_(True)
                params.append(model.w[key])
        require(model.depth == 18 and len(params) > 400, "Unexpected FLARE Large encoder")
    lr = SMALL_LR if small else LARGE_LR
    optimizer = torch.optim.AdamW(params, lr=lr, fused=device.type == "cuda")
    steps = len(records) * PASSES // (1 if small else BATCH)
    start = time.monotonic()
    for n, (epoch, group) in enumerate(batches(len(records), small), 1):
        require(time.monotonic() < deadline, "Fit budget exhausted")
        if not small:
            warmup = steps//10
            scale = n/warmup if n <= warmup else .55 + .45*math.cos(math.pi*(n-warmup)/(steps-warmup))
            optimizer.param_groups[0]["lr"] = lr * scale
        batch = [(records[i][0] if small else augment(records[i], seed), records[i][2]) for i, seed in group]
        optimizer.zero_grad(set_to_none=True)
        with torch.autocast(device.type, dtype=torch.bfloat16, enabled=not small):
            value = loss(model, batch, adapter)
        value.backward()
        torch.nn.utils.clip_grad_norm_(params, 1., error_if_nonfinite=True)
        optimizer.step()
        if n % (steps//PASSES) == 0:
            dual.log("fit", small=small, pass_number=epoch+1, updates=n,
                     last_batch_loss=value.item(), seconds=round(time.monotonic()-start, 3))
    require(n == steps, "Incomplete fit")
    optimizer.zero_grad(set_to_none=True)
    with torch.no_grad():
        if small:
            model.w[PROJECTION] = projection + adapter[1].weight @ adapter[0].weight
        else:
            for p in params:
                p.requires_grad_(False)
        require(not torch.equal(model.w[PROJECTION], projection)
                and torch.isfinite(model.w[PROJECTION]).all().item(), "Invalid projection update")
    return model


def validate_result(packet, held, recipe):
    require(set(packet) == {"protocol", "predictions", "prediction_sha256", "seconds", "face_fallbacks"}
            and packet["protocol"] == recipe
            and sha256(session.encode(packet["predictions"])).hexdigest() == packet["prediction_sha256"],
            "Invalid or changed completed arm")
    session.validate({"trial": packet["predictions"]}, held, keys=("trial",))
    return packet["predictions"]


def load_result(path, held, recipe):
    require(path.is_file() and not path.is_symlink(), "Missing result file")
    return validate_result(json.loads(path.read_bytes()), held, recipe)


def write(path, data):
    require(not path.is_symlink() and not path.exists(), "Refusing to replace a result")
    with ft.atomic_writer(path) as stream:
        stream.write(session.encode(data))
    dual.log("saved", file=path.name, sha256=digest(path))


@torch.inference_mode()
def predict_arm(model, held, face_data, recipe):
    require(len(held) == 200 and all(r["role"] == "check" and "reference" not in r for r in held),
            "Expected the complete, blinded reserve")
    started = time.monotonic()
    outputs = []
    fallback = 0
    for i, row in enumerate(held, 1):
        paths = []
        if row["path"]:
            lip, face = pixels(row, face_data)
            fallback += int(bool(face_data) and face is None)
            paths = model.hypotheses(lip, beam=dual.BEAM, face=face)
        outputs.append(paths or [""])
        if i == 1 or i % 25 == 0:
            dual.log("decode", arm=recipe["arm"], clips=i, seconds=round(time.monotonic()-started, 3))
    packet = dict(protocol=recipe, predictions=outputs, prediction_sha256=sha256(session.encode(outputs)).hexdigest(),
                  seconds=round(time.monotonic()-started, 3), face_fallbacks=fallback)
    validate_result(packet, held, recipe)
    return packet


@torch.inference_mode()
def dev_regression(models, path, train):
    """Evaluate transferred visual encoders on TaL. Never apply a one-speaker 24-shot adapter here."""
    clips, fingerprint = read_inputs(directory("dev"), None)
    require(fingerprint == paired.SPLIT and len(clips) == 97, "Wrong TaL development split")
    seen = {r["sha256"] for r in train}
    texts = {control.pack.normalize(r["reference"]) for r in train}
    refs, groups, counts = [], [], []
    output = {"frozen": [], "conversation300": []}
    for file, signature, ref in clips:
        require(signature.hex() not in seen and control.pack.normalize(ref) not in texts, "TaL overlap")
        data = file.read_bytes()
        require(sha256(data).digest() == signature, "Changed TaL input")
        for arm in output:
            output[arm].append(models[arm].hypotheses(data, beam=dual.BEAM) or [""])
        refs.append(ref)
        groups.append(paired.speaker(file.stem))
        counts.append(len(dual.words(ref)))
    require(sum(counts) == 761 and len(set(groups)) == 12, "Wrong TaL population")
    scores, costs = {}, {}
    for arm, paths in output.items():
        scores[arm], costs[arm] = paired.metrics(refs, paths)
    result = dict(scores=scores, dataset_sha256=fingerprint, protocol=protocol("lips", None, "conversation300"),
                  paired=paired.compare(groups, counts, costs["frozen"], costs["conversation300"]))
    write(path, result)
    dual.log("dev", **result)


def predict(args):
    # The OS deadline also bounds downloads and CUDA calls. Completed arms
    # are independent files, so a restart only needs unfinished predictions.
    signal.signal(signal.SIGALRM, signal.SIG_DFL)
    signal.alarm(args.max_seconds)
    arms = QUICK if args.quick else FULL
    recipes = {key: protocol(args.view, args.faces_sha256, key) for key in arms}
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    require(torch.cuda.is_available() and torch.cuda.is_bf16_supported(), "BF16 CUDA worker required")
    torch.cuda.set_per_process_memory_fraction(min(1., (26*1024**3)/torch.cuda.get_device_properties(0).total_memory))
    torch.backends.cuda.matmul.allow_tf32 = False
    torch.backends.cudnn.allow_tf32 = False
    support, held = reserve()
    face_data = faces(args.faces_sha256, support + held)
    out = directory("flare-" + args.view)
    out.mkdir(mode=0o700, exist_ok=True)
    pending = []
    for arm in arms:
        path = out / (arm+".json")
        if path.exists():
            load_result(path, held, recipes[arm])
            dual.log("resumed", arm=arm, sha256=digest(path))
        else:
            pending.append(arm)
    dev = args.dev and not (out / "dev.json").exists()
    if not pending and not dev:
        return
    base = dual.Flare("large", dual.checkpoint(args.checkpoint, args.fetch))
    dual.check_branches(base.w)
    base.w = {k: v.detach().to("cuda", dtype=torch.float32 if v.is_floating_point() else v.dtype)
              for k, v in base.w.items() if not k.startswith(("feature_extractor_video_face.resnet.",
                                                              "feature_extractor_audio."))}
    sp = tokenizer(args.tokenizer, base.pieces)
    models = {"frozen": base}
    deadline = time.monotonic() + 240
    if "support24" in pending or "conversation324" in pending:
        small = cache(base, support, face_data, sp, False)
        if "support24" in pending:
            models["support24"] = fit(base, small, True, deadline)
    # The true 24-shot fit is complete before the additional training labels are opened.
    # All scheduled fitting is complete before the first held image is opened.
    if dev or any(k.startswith("conversation") for k in pending):
        train = conversation(support, held)
        face_data = faces(args.faces_sha256, train + support + held, complete=True)
        big = cache(base, train, face_data, sp, True)
        models["conversation300"] = fit(base, big, False, deadline)
        del big
        if "conversation324" in pending:
            models["conversation324"] = fit(models["conversation300"], small, True, deadline)
    dual.log("fits_complete", view=args.view, peak_bytes=torch.cuda.max_memory_allocated(),
             missing_faces=sum(not r["frames"] for r in face_data.values()))
    with torch.device("cuda"):
        for arm in pending:
            result = predict_arm(models[arm], held, face_data, recipes[arm])
            write(out / (arm+".json"), result)
        if dev:
            dev_regression(models, out / "dev.json", train + support)
    signal.alarm(0)


def score(args):
    """Local-only verification and scoring AFTER every requested arm has been collected."""
    _, held = session.split(session.read(args.reserve / "index.json", control.INDEX))
    old = session.read(args.original, control.ORIGINAL)
    require(old["protocol"] == session.protocol(control.INDEX), "Prior protocol mismatch")
    session.validate(old["predictions"], held)
    output = {"prior24": old["predictions"]["unique24_raw"], "prior": old["predictions"]["zero_raw"]}
    if not args.quick:
        earlier = json.loads(args.conversation.read_bytes())
        require(earlier["protocol"] == control.protocol(args.fit), "Wrong matched training experiment")
        session.validate(earlier["predictions"], held, keys=control.KEYS)
        output.update(auto300=earlier["predictions"]["treatment_zero"],
                      auto324=earlier["predictions"]["treatment_unique24"])
    comparisons, pins = [], {}
    arms = QUICK if args.quick else FULL
    views = ("lips", "both") if args.faces_sha256 else ("lips",)
    for view in views:
        for arm in arms:
            key = view + "_" + arm
            path = args.results / ("flare-" + view) / (arm+".json")
            recipe = protocol(view, args.faces_sha256 if view == "both" else None, arm)
            output[key] = load_result(path, held, recipe)
            pins[key] = digest(path)
            if view == "both":
                comparisons.append((key, "lips_" + arm))
        comparisons += [(view+"_support24", view+"_frozen"), (view+"_support24", "prior24"),
                        (view+"_frozen", "prior")]
        if not args.quick:
            comparisons += [(view+"_conversation300", view+"_frozen"),
                            (view+"_conversation324", view+"_support24"),
                            (view+"_conversation324", view+"_conversation300"),
                            (view+"_conversation300", "auto300"), (view+"_conversation324", "auto324")]
    refs, short = session.reference_sets(args.reserve, held)

    def report(indices):
        return session.summarize(held, refs, output, indices, keys=tuple(output), contrasts=comparisons)
    return dict(primary="short.lips_support24_vs_prior24", extended="short.lips_conversation324_vs_auto324",
                index_sha256=control.INDEX, predictions_sha256=pins, faces_sha256=args.faces_sha256,
                original_sha256=control.ORIGINAL, conversation_sha256=None if args.quick else digest(args.conversation),
                all=report(list(range(len(held)))), short=report(short))


def main():
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", required=True, action="store_true")
    sub = cli.add_subparsers(dest="step", required=True)
    worker = sub.add_parser("predict")
    worker.add_argument("--view", choices=("lips", "both"), required=True)
    worker.add_argument("--dev", action="store_true", help="TaL dev after all four lips arms")
    worker.add_argument("--checkpoint", type=Path, default=Path("flare-large.pt"))
    worker.add_argument("--tokenizer", type=Path, default=Path(__file__).with_name("spm_unigram1000.model"))
    worker.add_argument("--fetch", action="store_true")
    worker.add_argument("--max-seconds", type=int, default=690)
    local = sub.add_parser("score")
    for key in ("reserve", "original", "results", "output"):
        local.add_argument("--"+key, type=Path, required=True)
    local.add_argument("--conversation", type=Path)
    local.add_argument("--fit", type=Path)
    for command in (worker, local):
        command.add_argument("--faces-sha256")
        command.add_argument("--quick", action="store_true")
    args = cli.parse_args()
    os.umask(0o077)
    if args.step == "predict":
        if not 1 <= args.max_seconds <= 720 or (args.dev and (args.quick or args.view != "lips")):
            cli.error("Use a 1–720 second budget. --dev requires the full lips run")
        predict(args)
    else:
        if not args.quick and not (args.conversation and args.fit):
            cli.error("Pass the conversational predictions and fit metadata for the 300+24 control")
        write(args.output, score(args))


if __name__ == "__main__":
    main()
