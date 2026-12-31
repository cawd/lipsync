r"""Blinded LipType development check of local CTC and visual span evidence.

Local preparation, from server:
    python -B prime/span_benchmark.py --public-data-only prepare \
        --phone /tmp/ls5k/frontier/liptype --output span-dev

Stage only span-dev/ and the scripts beside the clean_panel worker sources,
base.pth, vendor/auto_avsr and the verified clean checkpoint. No test data,
phone manifest, prediction archive, prior.pt or adaptation. On the GPU:
    python -Bu prime/span_benchmark.py --public-data-only predict \
        --checkpoint-sha256 "$CHECKPOINT_SHA" --dataset-sha256 "$CLEAN_SHA"

Return span-dev-predictions.json privately for local scoring:
    python -B prime/span_benchmark.py --public-data-only score \
        --phone /tmp/ls5k/frontier/liptype --predictions span-dev-predictions.json \
        --checkpoint-sha256 "$CHECKPOINT_SHA" --dataset-sha256 "$CLEAN_SHA"

Use --balanced on both predict and score for a balanced prior. The default
checkpoint is clean-fit/epoch-004.pt. Clean prior only, no model selection.

Primary: wrong automatic matches stopped versus correct matches lost by a
fixed 10:1 omission/reversion veto in the one-quarter saved libraries.
Separate diagnostics: all repeat queries, removed target, opposite topic and
closest wrong plus five distant phrases. They share recordings. A separate
manual-only opportunity requires support for every changed word and edit
against its alternatives, plus a positive matched-word visual margin. A fixed
one-word rotation breaks the correspondence while preserving the recording.
No new automatic matches. Every class uses the Python whole-phrase proxy,
not signed Quick. Public prompts are not independent transcriptions.
"""
import argparse
from collections import Counter
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace

import numpy as np

if __package__:
    from . import calibrated_repeat as repeat, span_transfer as spans
else:
    import calibrated_repeat as repeat
    import span_transfer as spans

phone, gate, require = repeat.source, repeat.gate, repeat.require
NOTICE = "7f7695a3ceeea8d1dc9bb6c127175dbf2e61c3b3c8bfe1b9c90b253e29509fe5"
INDEX = "3ffa08e0afa147596ecc95c7c93e605165b7038c08d5220eff3a2d7c16650210"
SIZES = ((24, 40), (60, 120), (37, 68), (12, 6))
COUNTS = dict(repeats=234, removed=234, sparse_repeats=61, unsaved=173, cross_topic=228, hard_six=233)
TOPICS = ("v07", "v10")
WIDTH, BATCH = 6, 8


def encode(value):
    return json.dumps(value, allow_nan=False, sort_keys=True, separators=(",", ":")).encode()


def layout(folder):
    """Local only. Keep the mapping from query ordinals to targets off worker."""
    require(not folder.is_symlink() and phone.digest(folder/"SOURCE.txt") == NOTICE,
            "Wrong public LipType source")
    refs, inventory, groups = phone.phone(folder, "dev")
    packets, answers, files = [], [], []

    def row(key):
        files.append(key)
        return dict(file=f"{len(files):04}.gray", frames=inventory[key]["frames"],
                    sha256=inventory[key]["sha256"])

    for user, (saved, queries) in sorted(groups.items()):
        if not queries:
            require(user == 12 and len(saved) == 1, "Unexpected empty development group")
            continue
        # Original filenames and order encode prompt numbers.
        ordered = sorted(queries, key=lambda k: inventory[k]["sha256"])
        labels = [refs[k] for k in saved]
        require(len(set(labels)) == len(saved), "Duplicate library label")
        packets.append(dict(saved=[dict(row(k), phrase=refs[k]) for k in saved],
                            queries=[row(k) for k in ordered], sparse=list(repeat.sparse(saved)),
                            topics=[[i for i,k in enumerate(saved) if k.split("_")[2] != t] for t in TOPICS]))
        answers.append([(labels.index(refs[k]), TOPICS.index(k.split("_")[2])) for k in ordered])
    require(tuple((len(p["saved"]),len(p["queries"])) for p in packets) == SIZES,
            "Changed development speakers")
    return packets, answers, files, inventory


def prepare(folder, output):
    packets, _, files, inventory = layout(folder)
    manifest = encode(packets)
    require(sha256(manifest).hexdigest() == INDEX and not output.exists() and not output.is_symlink(),
            "Changed development packet or existing destination")
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        root = Path(tmp)/"ready"
        root.mkdir()
        for i,key in enumerate(files, 1):
            pixels = repeat.load(folder, key, inventory)
            (root/f"{i:04}.gray").write_bytes(pixels.tobytes())
        (root/"index.json").write_bytes(manifest)
        (root/"SOURCE.txt").write_bytes((folder/"SOURCE.txt").read_bytes())
        load_stage(root)
        root.rename(output)


def load_stage(root):
    require(not root.is_symlink() and phone.digest(root/"SOURCE.txt") == NOTICE
            and not (root/"index.json").is_symlink(), "Missing or linked development packet")
    data = (root/"index.json").read_bytes()
    require(sha256(data).hexdigest() == INDEX, "Unexpected development index")
    packets = json.loads(data)
    names = {"index.json", "SOURCE.txt"}
    seen = set()
    for group in packets:
        for row in group["queries"]:
            require(set(row) == {"file", "frames", "sha256"}, "Labeled query")
        for row in group["saved"] + group["queries"]:
            name = row["file"]
            require(name == f"{len(seen)+1:04}.gray" and row["sha256"] not in seen
                    and 5 <= row["frames"] <= 375 and (root/name).stat().st_size == 7744*row["frames"]
                    and phone.digest(root/name) == row["sha256"], "Changed development recording")
            names.add(name)
            seen.add(row["sha256"])
    require({p.name for p in root.iterdir()} == names, "Unexpected files in blind packet")
    return packets


def clean_module():
    if __package__:
        from . import clean_panel
    else:
        import clean_panel
    return clean_panel


def protocol(checkpoint, dataset, balanced):
    spec = clean_module().prior_spec(checkpoint, dataset, balanced=balanced)
    return dict(version=1, split="dev", prior=spec, index_sha256=INDEX, beam=WIDTH,
                batch=BATCH, adaptation=False, veto_odds=10, rotation=1,
                search="attention_ctc", selection=False)


def read_batch(model, inputs, beam):
    """Capture the exact states and logits used for final CTC rescoring."""
    video = model.video
    captured = []

    def projection(encoded):
        logits = video.ctc.ctc_lo(encoded)
        captured.append((encoded, logits))
        return logits

    proxy = SimpleNamespace(encoder=video.encoder, proj_encoder=video.proj_encoder, decoder=video.decoder,
                            ctc=SimpleNamespace(ctc_lo=projection), blank=video.blank, eos=video.eos, sos=video.sos)
    paths = beam.predict(SimpleNamespace(video=proxy, tokens=model.tokens), [(inputs,[])], WIDTH)
    require(len(captured) == 1 and len(paths) == len(inputs), "Unexpected CTC rerank")
    return paths, *captured[0]


def observations(model, root, group, clean):
    """One frontend and encoder pass per recording, with beam only on queries."""
    import torch
    from torch.nn.utils.rnn import pad_sequence
    ft, beam = clean.depth.ft, clean.session.fusion.beam
    features, observations = {}, {}
    samples, queries = group["saved"], group["queries"]
    rows = sorted(samples + queries, key=lambda r:r["frames"])
    for i in range(0, len(rows), BATCH):
        batch = rows[i:i+BATCH]
        inputs = [(r["frames"], root/r["file"], bytes.fromhex(r["sha256"]), None) for r in batch]
        z = ft.frontend(model.video, inputs, "cuda")
        for r, x in zip(batch, z, strict=True):
            features[r["file"]] = x[:r["frames"]].clone()
    for is_query, subset in ((False, samples), (True, queries)):
        ordered = sorted(subset, key=lambda r:r["frames"])
        for i in range(0, len(ordered), BATCH):
            batch = ordered[i:i+BATCH]
            xs = [features[r["file"]] for r in batch]
            if is_query:
                paths, encoded, logits = read_batch(model, [(x,None) for x in xs], beam)
            else:
                x = pad_sequence(xs, batch_first=True)
                lengths = torch.tensor([len(xi) for xi in xs], device=x.device)
                mask = (torch.arange(x.size(1), device=x.device)[None] < lengths[:,None])[:,None]
                encoded = ft.encode(model.video, x, mask)
                logits = model.video.ctc.ctc_lo(encoded)
            require(torch.isfinite(logits).all(), "Nonfinite emissions")
            for j,row in enumerate(batch):
                n = row["frames"]
                signature = phone.signature(encoded[j,:n])
                require(signature is not None, "Missing visual signature")
                observations[row["file"]] = SimpleNamespace(signature=signature, logits=logits[j,:n].float(),
                    paths=paths[j] if is_query else None)
    return ([observations[r["file"]] for r in samples], [observations[r["file"]] for r in queries])


def decisions(entries, paths, selected):
    """No reference, speaker, prompt identifier or span score enters this policy."""
    order = repeat.rank(entries, selected)
    if not order:
        return [-1, False, False, False]
    current, broader = repeat.decisions(entries, paths, order)
    first = order[0]
    row = entries[first]
    # Recover the current editing offer separately from automatic choices.
    manual = (current is None and row.duration >= 24 and bool(gate.words(paths[0]))
              and gate.words(paths[0]) != gate.words(row.text)
              and gate.recover([entries[i] for i in order], offer=True) is not None)
    return [first, current is not None, bool(manual), current is None and broader is not None]


def cases(entries, paths, group):
    """Score every possible omission. The worker cannot select the true one."""
    all_ids = list(range(len(entries)))
    rank = repeat.rank(entries, all_ids)
    cache = {}

    def choose(selected):
        # Only the winner, runner-up and eligible count affect this decision.
        order = repeat.rank(entries, selected)
        key = tuple(order[:2]), len(order)
        if key not in cache:
            cache[key] = decisions(entries, paths, order)
        return cache[key]

    result = dict(full=[choose(all_ids)], sparse=[choose(group["sparse"])],
                  topics=[choose(bank) for bank in group["topics"]], removed=[], hard=[])
    for omitted in all_ids:
        rivals = [i for i in rank if i != omitted]
        result["removed"].append(choose(rivals))
        result["hard"].append(choose(rivals[:1] + rivals[-5:]) if len(rivals) >= 6 else None)
    return result


def candidates(cases):
    return sorted({row[0] for rows in cases.values() for row in rows
                   if row is not None and (row[1] or row[3])})


def compact(logits, labels, others=()):
    columns = sorted({0, *labels, *others})
    return spans.CTCSpans(logits[:,columns].cpu().numpy(), labels, columns=columns)


def evidence(query, sample, tokens, draft, vocabulary, enrollment):
    """Small exact CTC lattices. No frame scores or signature rows leave the worker."""
    if tokens == draft:
        return dict(status="same")
    try:
        saved = spans.word_groups(tokens, vocabulary)
        top = spans.word_groups(draft, vocabulary)
        q = compact(query.logits, tokens, draft)
        base = spans.inspect_candidate(q, top, saved)
    except ValueError:
        return dict(status="unalignable")
    try:
        if tokens not in enrollment:
            s = compact(sample.logits, tokens)
            enrollment[tokens] = spans._vectors(s, sample.signature.cpu().numpy(), spans._boundaries(saved))
        qv = spans._vectors(q, query.signature.cpu().numpy(), spans._boundaries(saved))
        sv = enrollment[tokens]
        require(len(set(saved)) > 1, "No distinct foil")

        def measure(bank):
            matrix = qv @ bank.T
            margins = [float(matrix[i,i] - max(matrix[i,j] for j,p in enumerate(saved) if p != word))
                       for i,word in enumerate(saved)]
            return spans.inspect_candidate(q, top, saved, visual=margins)

        actual, control = measure(sv), measure(np.roll(sv, 1, axis=0))
        return dict(status="aligned", rotated=control["corroborated"],
                    rotated_visual=control["weakest_visual"], **actual)
    except ValueError:
        return dict(status="ctc_only", rotated=False, rotated_visual=None, **base)


def predict_group(model, root, group, clean):
    saved, queries = observations(model, root, group, clean)
    similarities = phone.distances([s.signature for s in saved], [q.signature for q in queries])
    labels = [r["phrase"] for r in group["saved"]]
    library = [model.labels(t).to(saved[0].logits.device) for t in labels]
    pieces = [tuple(x.tolist()) for x in library]
    require(all(pieces) and len(set(pieces)) == len(labels), "Empty or duplicate enrollment tokenization")
    bank = dict(phrases=labels, pieces=list(map(len,pieces)), lengths=[len(s.logits) for s in saved])
    enrollment, outputs = {}, []
    for q, sim in zip(queries, similarities, strict=True):
        require(q.paths and q.paths[0], "Empty top prediction")
        top = model.labels(q.paths[0]).to(q.logits.device)
        require(len(top), "Untokenizable draft")
        logp = q.logits.log_softmax(-1)
        stats = dict(paths=q.paths, frames=len(logp), similarity=sim,
                     ctc=phone.force_cost(logp,[top]+library).tolist(), peaks=-logp.amax(-1).sum().item())
        choices = cases(gate.evidence(bank, stats), q.paths, group)
        draft = tuple(top.tolist())
        scored = {str(i):evidence(q, saved[i], pieces[i], draft, model.tokens, enrollment)
                  for i in candidates(choices)}
        # All saved labels receive an error count *after* decisions, so local
        # scoring can select the intended one without exporting the draft.
        outputs.append(dict(choices=choices, evidence=scored, raw=[gate.edits(t,q.paths[0]) for t in labels]))
    return outputs


def predict(root, design, checkpoint, balanced):
    import torch
    clean = clean_module()
    require(torch.cuda.is_available() and clean.depth.ft.public_path(root) == root.absolute(),
            "Expected isolated public worker")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    packets = load_stage(root)
    prior = design["prior"]
    model = clean.load_clean(prior["checkpoint_sha256"], prior["dataset_sha256"], checkpoint, balanced=balanced)
    output = []
    with torch.inference_mode():
        for group in packets:
            output.append(predict_group(model, root, group, clean))
            print("Completed", sum(map(len,output)), "development queries", flush=True)
    return dict(protocol=design, predictions=output)


def validate_span(item):
    if item["status"] in ("same","unalignable"):
        require(set(item) == {"status"}, "Unexpected unsupported span fields")
        return
    fields = {"status", "blocks", "changed_saved_words", "draft_only_words", "weakest_reversion", "weakest_word",
              "weakest_visual", "rotated_visual", "tenfold_word_veto", "tenfold_reversion_veto",
              "tenfold_veto", "corroborated", "rotated"}
    require(set(item) == fields and item["status"] in ("aligned","ctc_only"), "Unexpected span fields")
    for field in ("blocks", "changed_saved_words", "draft_only_words"):
        require(type(item[field]) is int and 0 <= item[field] <= 96, "Invalid span count")
    require(item["blocks"] and (item["changed_saved_words"] or item["draft_only_words"]), "Empty edit")
    rev, drop = item["weakest_reversion"], item["weakest_word"]
    require((drop is not None) == bool(item["changed_saved_words"]) and
            all(type(x) in (int,float) and math.isfinite(x) for x in [rev] + ([] if drop is None else [drop])),
            "Missing or nonfinite CTC margin")
    word_veto, block_veto = drop is not None and drop <= -math.log(10), rev <= -math.log(10)
    require(item["tenfold_word_veto"] is word_veto and item["tenfold_reversion_veto"] is block_veto
            and item["tenfold_veto"] is (word_veto or block_veto), "Unmatched veto")
    for key, margin in (("corroborated","weakest_visual"), ("rotated","rotated_visual")):
        v = item[margin]
        require((v is not None) == (drop is not None and item["status"] == "aligned")
                and (v is None or type(v) in (int,float) and abs(v) <= 2.0001), "Invalid visual evidence")
        require(item[key] is (v is not None and v > 0 and drop > 0 and rev > 0 and not item["draft_only_words"]),
                "Invalid local corroboration")


def validate_row(result, group, row):
    n = len(group["saved"])
    require(set(result) == {"choices","raw","evidence"} and len(result["raw"]) == n
            and all(type(x) is int and 0 <= x <= 2048 for x in result["raw"]), "Malformed draft error counts")
    all_ids = set(range(n))
    eligible = {i for i,r in enumerate(group["saved"])
                if min(row["frames"],r["frames"]) / max(row["frames"],r["frames"]) >= .6}
    omissions = [eligible - {i} for i in range(n)]
    allowed = dict(full=[all_ids], sparse=[set(group["sparse"])], topics=list(map(set,group["topics"])),
                   removed=omissions, hard=omissions)
    choices = result["choices"]
    require(choices.keys() == allowed.keys(), "Missing decisions")
    for key, banks in allowed.items():
        for chosen, bank in zip(choices[key],banks,strict=True):
            if key == "hard" and len(bank) < 6:
                require(chosen is None, "Ineligible stress library")
                continue
            require(isinstance(chosen,list) and len(chosen) == 4 and type(chosen[0]) is int and
                    all(type(x) is bool for x in chosen[1:]), "Invalid decision")
            first, automatic, manual, broad = chosen
            require((first in (bank & eligible) if bank & eligible else first == -1 and not any(chosen[1:]))
                    and not (automatic and (manual or broad)), "Invalid or omitted winner")
    require(set(result["evidence"]) == {str(i) for i in candidates(choices)}, "Missing candidate evidence")
    for item in result["evidence"].values():
        validate_span(item)


def record(counts, result, choice, labels, target, present):
    first, auto, manual, broad = choice
    evidence = result["evidence"][str(first)] if auto or broad else {}
    status = evidence.get("status")
    correct = first == target
    require(present or not correct, "Absent target selected")
    reference = labels[target]
    raw = result["raw"][target]
    cost = gate.edits(reference, labels[first]) if auto else raw
    hit, wrong = auto and correct, auto and not correct
    additional = broad and not manual
    flags = dict(queries=1, repeats=present, words=len(gate.words(reference)), raw_errors=raw, raw_exact=not raw,
                 current_errors=cost, current_exact=not cost, current_hits=hit, current_wrong=wrong,
                 nearest_correct=correct, manual_hits=manual and correct, manual_wrong=manual and not correct,
                 broader_candidates=broad, already_manual=broad and manual, opportunity=additional,
                 opportunity_correct=additional and correct, automatic_same=auto and status=="same",
                 automatic_unaligned=auto and status=="unalignable",
                 unsupported=additional and status!="aligned")
    for name, field in (("word","tenfold_word_veto"), ("block","tenfold_reversion_veto"), ("any","tenfold_veto")):
        veto = auto and evidence.get(field, False)
        flags[name+"_wrong_stopped"] = veto and wrong
        flags[name+"_hits_lost"] = veto and hit
        flags[name+"_errors"] = raw if veto else cost
        flags[name+"_exact"] = (raw if veto else cost) == 0
    for key, field in (("new","corroborated"), ("rotated","rotated")):
        offer = additional and evidence.get(field, False)
        flags[key+"_hits"] = offer and correct
        flags[key+"_wrong"] = offer and not correct
    counts.update({k:int(v) for k,v in flags.items()})


def evaluate(packets, answers, predictions):
    totals = {k:Counter() for k in COUNTS}
    spread = []
    for group, keys, results in zip(packets, answers, predictions, strict=True):
        labels = [r["phrase"] for r in group["saved"]]
        stats = {k:Counter() for k in COUNTS}
        for row, key, result in zip(group["queries"],keys,results,strict=True):
            validate_row(result, group, row)
            target, topic = key
            c = result["choices"]
            sparse = target in group["sparse"]
            panels = dict(repeats=c["full"][0], removed=c["removed"][target], hard_six=c["hard"][target])
            panels["sparse_repeats" if sparse else "unsaved"] = c["sparse"][0]
            if group["topics"][topic]:
                require(target not in group["topics"][topic], "Shared prompt across topics")
                panels["cross_topic"] = c["topics"][topic]
            for name, choice in panels.items():
                if choice is not None:
                    record(stats[name], result, choice, labels, target, name in ("repeats","sparse_repeats"))
        require(stats["sparse_repeats"]["queries"] and stats["unsaved"]["queries"], "Missing sparse class")
        for name, counts in stats.items():
            totals[name].update(counts)
        spread.append({name:{k:stats[name][k] for k in ("queries", "current_hits", "current_wrong",
                       "any_hits_lost", "any_wrong_stopped", "opportunity", "new_hits", "new_wrong")}
                       for name in ("sparse_repeats","unsaved")})
    require({k:v["queries"] for k,v in totals.items()} == COUNTS, "Unexpected development denominators")
    present, absent = totals["sparse_repeats"], totals["unsaved"]
    return dict(primary="sparse_automatic_tenfold_veto", panels=totals, sparse_by_speaker=spread,
                any_sparse_wrong_stopped=present["any_wrong_stopped"]+absent["any_wrong_stopped"],
                sparse_hits_lost=present["any_hits_lost"], overlapping_queries=True,
                proxy="Python clean reader", native=False, deployment=False)


def score(root, path, design):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size < 16_000_000,
            "Expected local development predictions")
    raw = path.read_bytes()
    data = json.loads(raw)
    require(set(data) == {"protocol", "predictions"} and encode(data["protocol"]) == encode(design),
            "Mismatched span prediction recipe")
    packets, answers, _, _ = layout(root)
    require(sha256(encode(packets)).hexdigest() == INDEX, "Development layout changed")
    return dict(protocol=design, predictions_sha256=sha256(raw).hexdigest(),
                **evaluate(packets, answers, data["predictions"]))


def main():
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    commands = cli.add_subparsers(dest="step", required=True)
    prepare_cli = commands.add_parser("prepare")
    prepare_cli.add_argument("--phone", type=Path, required=True)
    prepare_cli.add_argument("--output", type=Path, default=Path("span-dev"))
    worker = commands.add_parser("predict")
    worker.add_argument("--checkpoint", type=Path, default=Path("clean-fit/epoch-004.pt"))
    worker.set_defaults(output=Path("span-dev-predictions.json"))
    local = commands.add_parser("score")
    local.add_argument("--phone", type=Path, required=True)
    local.add_argument("--predictions", type=Path, required=True)
    local.add_argument("--output", type=Path, default=Path("span-dev-scores.json"))
    for command in (worker,local):
        command.add_argument("--checkpoint-sha256", required=True)
        command.add_argument("--dataset-sha256", required=True)
        command.add_argument("--balanced", action="store_true")
    args = cli.parse_args()
    os.umask(0o077)
    require(not args.output.exists() and not args.output.is_symlink(), "Choose a new destination")
    if args.step == "prepare":
        prepare(args.phone,args.output)
        print("Verified blind development packet", INDEX, flush=True)
        return
    design = protocol(args.checkpoint_sha256,args.dataset_sha256,args.balanced)
    result = (predict(Path("span-dev"),design,args.checkpoint,args.balanced) if args.step == "predict"
              else score(args.phone,args.predictions,design))
    data = encode(result)
    with args.output.open("xb") as out:
        out.write(data)
    print(args.step, "verified", sha256(data).hexdigest(), flush=True)


if __name__ == "__main__":
    main()
