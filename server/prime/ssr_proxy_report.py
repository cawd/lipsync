"""Mac-only sealed reporting for the provisional SSR7000 proxy. Never stage this file.

    python -B ssr_proxy_report.py --public-data-only seal ROOT --tal-all /tmp/ls5k/reserve/tal-all.json
    python -B ssr_proxy_report.py --public-data-only score ROOT --index index.json --index-sha256 PIN \
        --predictions predictions.json --output report.json

The legacy stage/ssr-plan.json records the rejected N+2 search origin.
Use ssr_direct.direct_plan on that file and ssr_direct.py report to reproduce
the direct-ID proxy. Only the plan and public worker code go to the worker.
"""
import argparse
from collections import Counter
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import sys
import zlib

if __package__:
    from . import ssr_proxy as proxy
else:
    import ssr_proxy as proxy

NLTK = ("https://raw.githubusercontent.com/nltk/nltk_data/"
        "550b6625bcef1f2abff2ff770a5a0d272c9c6b2a/packages/corpora/timit.zip")
PROMPT_MEMBER = "d9046df85138b411694886d39a668202a126596f0e1ad98153a6115dcab1152b"
PROMPTS = "687a7a890440ef46354c349de5837a33cb8ecc9aec03f660a214d037f03cff6f"
AUXILIARY = "599044d23bd217272e6d78ec75db39ae0d3b12fe2b6414a3b79d6167dc9ad7d1"
ANSWERS = "0a4d6e69ea8a442ec9140e744480858c70f78e1bb3c4c04b4147c3f5cc7f0e1c"
NOTICE = f"""{proxy.PROXY}. Mac-only key for a noncommercial research diagnostic.
TIMIT Corpus Sample, copyright 1993 Linguistic Data Consortium.
Creative Commons Attribution, Non-Commercial, ShareAlike. Version unspecified.
{NLTK}
From timit/prompts.txt. Two SA entries removed. SX and SI numbers offset by
two. Order hashed and overlap annotated against the public TaL auxiliary pools.
Association suggested by Hush, https://github.com/sam-siavoshian/hush/blob/0b6487db3a4559404b1e36639d6e3e2e7c5af7cf/eval/r6_silent_order.py
No video-to-text decoding or transcript guessing for this association.
""".encode()


def words(text):
    return re.findall(r"\w+", text.casefold())


def normalized(text):
    return "".join(words(text)).replace("_", "")


def prompts():
    """The single 4,068-byte ZIP member includes its 68-byte local header."""
    with proxy.request_range(NLTK, 22_127_435, 22_131_502, 22_251_869) as response:
        member = response.read(4069)
    proxy.require(sha256(member).hexdigest() == PROMPT_MEMBER, "TIMIT sample member changed")
    raw = zlib.decompress(member[68:], -15)
    proxy.require(sha256(raw).hexdigest() == PROMPTS, "changed TIMIT sample")
    return raw


def numbered(raw):
    """Preserve the original N+2 plan so the sealed answer order stays identical.

    Hush evaluated the direct ID. The worker for that study uses ssr_direct.py.
    """
    records = {}
    for line in raw.decode("ascii").splitlines():
        if line.startswith(";"):
            continue
        match = re.fullmatch(r"(.*) \((s[aix])(\d+)\)\s*", line)
        proxy.require(match and words(match[1]), "invalid TIMIT prompt")
        text, kind, number = match[1], match[2], int(match[3])
        if kind == "sa":
            continue
        proxy.require((kind == "sx" and 1 <= number <= 450 or kind == "si" and 451 <= number <= 2340)
                      and number+2 not in records, "conflicting TIMIT numbering")
        records[number + 2] = kind, text
    return records


def associate(records, pool, extra):
    """The candidate set and order depend only on sample IDs, never a visual score."""
    plan, answers = [], []
    order = sorted(records, key=lambda n: sha256(f"ssr-timit-v1/{n}".encode()).digest())
    for i, number in enumerate(order):
        key = f"ssr_{i:03}"
        kind, reference = records[number]
        text = normalized(reference)
        overlap = "pool" if text in pool else "extra" if text in extra else "outside"
        plan.append(dict(id=key, number=number))
        answers.append(dict(id=key, reference=reference, kind=kind, overlap=overlap))
    return proxy.encode(plan), proxy.encode(answers)


def seal(root, aux):
    voiced = json.loads(proxy.checked(aux, 1_000_000, AUXILIARY))
    texts = [normalized(row["reference"]) for row in voiced]
    proxy.require(len(set(texts)) == len(texts) == 8921, "wrong TaL auxiliary cohorts")
    plan, answers = associate(numbered(prompts()), set(texts[:5000]), set(texts[5000:]))
    proxy.plan_entries(plan)
    proxy.require(sha256(answers).hexdigest() == ANSWERS, "prompt association changed")
    stage, sealed = root / "stage", root / "sealed"
    for path in (root, stage, sealed):
        path.mkdir(mode=0o700, exist_ok=True)
        proxy.require(not path.is_symlink() and not path.stat().st_mode & 0o077, "use a private study directory")
    proxy.publish(sealed / "SOURCE.txt", NOTICE)
    proxy.publish(sealed / "proxy-key.json", answers)
    proxy.publish(stage / "ssr-plan.json", plan)
    proxy.publish(stage / "ssr_proxy.py", Path(proxy.__file__).read_bytes())
    proxy.require({x.name for x in stage.iterdir()} == {"ssr-plan.json", "ssr_proxy.py"},
                  "unexpected file in worker stage")
    return dict(study=proxy.PROXY, clips=len(proxy.IDS), plan_sha256=proxy.PLAN, key_sha256=ANSWERS)


def edits(reference, guess):
    """Word edits. Same diagonal, deletion, insertion tie order as paired_report."""
    target = words(guess)
    costs = [(0, 0, j) for j in range(len(target)+1)]
    for i, a in enumerate(words(reference), 1):
        before, costs = costs, [(0, i, 0)]
        for j, b in enumerate(target, 1):
            s, d, ins = before[j-1]
            sub = (s + int(a != b), d, ins)
            s, d, ins = before[j]
            drop = (s, d+1, ins)
            s, d, ins = costs[-1]
            costs.append(min(sub, drop, (s, d, ins+1), key=sum))
    return costs[-1]


def summary(answers, rows, predictions):
    proxy.require(isinstance(predictions, list) and len(predictions) == len(rows), "missing proxy guesses")
    groups = {}
    for answer, item, guess in zip(answers, rows, predictions, strict=True):
        proxy.require(isinstance(guess, dict) and set(guess) == {"id", "hypothesis"}
                      and answer["id"] == item["id"] == guess["id"]
                      and isinstance(guess["hypothesis"], str) and len(guess["hypothesis"]) <= 2048,
                      "invalid or reordered proxy guess")
        ref, hyp = answer["reference"], guess["hypothesis"]
        proxy.require(item["frames"] or not hyp.strip(), "missing track must have empty prediction")
        n = len(words(ref))
        sub, drop, ins = edits(ref, hyp)
        errors = sub + drop + ins
        metrics = Counter(clips=1, words=n, substitutions=sub, deletions=drop, insertions=ins, errors=errors,
                          exact=int(errors == 0), missing=int(not item["frames"]), empty=int(not words(hyp)))
        kind = "timit_" + answer["kind"]
        pool = "tal_" + answer["overlap"]
        tags = ["all", kind, pool, kind + "_" + pool]
        if 5 <= n <= 8:
            tags.append("short_5_to_8")
        if answer["overlap"] != "pool":
            tags.append("outside_first_5000")
        for tag in tags:
            groups.setdefault(tag, Counter()).update(metrics)
    return {name: dict(stats, wer=stats["errors"]/stats["words"]) for name, stats in groups.items()}


def unique(pairs):
    data = dict(pairs)
    proxy.require(len(data) == len(pairs), "duplicate prediction field")
    return data


def score(root, index, pin, predictions):
    sealed = root / "sealed"
    proxy.require(not sealed.is_symlink() and not sealed.stat().st_mode & 0o077, "unsafe answer directory")
    answers = json.loads(proxy.checked(sealed / "proxy-key.json", 65536, ANSWERS))
    data = proxy.checked(index, 65536, pin)
    rows = proxy.validate_index(json.loads(data))
    proxy.require(proxy.encode(rows) == data, "noncanonical index")
    raw = proxy.checked(predictions, 8_000_000)
    packet = json.loads(raw, object_pairs_hook=unique)
    proxy.require(isinstance(packet, dict) and set(packet) == {"index_sha256", "arms"}
                  and packet["index_sha256"] == pin and isinstance(packet["arms"], dict)
                  and 1 <= len(packet["arms"]) <= 32
                  and all(re.fullmatch(r"[a-zA-Z][A-Za-z0-9_.-]{0,63}", a) for a in packet["arms"]),
                  "incomplete or unmatched proxy packet")
    return dict(study=proxy.PROXY, index_sha256=pin, key_sha256=ANSWERS, plan_sha256=proxy.PLAN,
                predictions_sha256=sha256(raw).hexdigest(),
                caveat="One helmet speaker. Inferred filename order. Pool overlap does not prove model exposure.",
                arms={name: summary(answers, rows, guesses) for name, guesses in packet["arms"].items()})


def main():
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument("--public-data-only", action="store_true", required=True)
    sub = cli.add_subparsers(dest="action", required=True)
    make = sub.add_parser("seal")
    make.add_argument("root", type=Path)
    make.add_argument("--tal-all", type=Path, required=True)
    report = sub.add_parser("score")
    report.add_argument("root", type=Path)
    report.add_argument("--index", type=Path, required=True)
    report.add_argument("--index-sha256", required=True)
    report.add_argument("--predictions", type=Path, required=True)
    report.add_argument("--output", type=Path, required=True)
    args = cli.parse_args()
    os.umask(0o077)
    proxy.require(sys.platform == "darwin", "keep the sealed reporter on the Mac")
    if args.action == "seal":
        result = seal(args.root, args.tal_all)
    else:
        result = score(args.root, args.index, args.index_sha256, args.predictions)
        proxy.publish(args.output, proxy.encode(result))
    print(json.dumps(result))


if __name__ == "__main__":
    main()
