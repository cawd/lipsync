"""Publish aggregate training curves and validation metrics to the offline Mac page."""
import argparse
from datetime import datetime
import json
import math
import os
from pathlib import Path
import re
import sys
import time

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from progress import save, ROOT

TEMPLATE=Path(__file__).with_name('training.html')
FIELDS={"seconds","event","epoch","step","clips","mean_loss","processed","lr","batch_size","bf16","complete",
        "word_risk","expected_wer","pairs","kept_tokens","train_tokens","token_kl"}


TRANSFER = {"multicontinue", "multiretime", "multistyle", "multivaried",
            "multifresh", "multipaired", "multiselfview"}
POOL = {"multijoint", "multishifted", "multicontrol", "multivoiced"} | TRANSFER

# Keep the offline page independent of Torch. Only the named aggregate reports
# are inputs. Never scan this folder for predictions, clips or training archives.
DEV = "a34291e09199e34ab77a83762a2c0a1e9bdac1b271cef80a5fc008e813b25104"
PRIOR = "26f08f49900e0b7ed4ea247e6876a7fdcdb53ce2eaa5d6893c1e4dfc29db96ce"
ENGLISH = "c75aa39020dec98f432c8689b145d3f4cc407d4daa90a0c64202386c34f83c18"
USR = "42aef587d507aa390873b2744ffb3a306b37267fa88c803e6cb950112794d318"
READER19 = "e740cef369abeabd0ba2c18e37a0661342e1d94d432d6caa77755a11821d8fe3"
TAL_TEST = "6d1d9fbea187fc454ec7580862337a984485d0828e6571f0ba434b08dbd2b4eb"
SESSION_INDEX = "f1aca49c40d5c6cbd3fba7a6cfabd2661bc41aabea685c12beb99a5dcf50c70a"
SESSION_ORIGINAL = "bdd6c391ba5fc7cac457093a19d41166a355740a4576055f2e0f641c18cecc1f"
STOCK = "fbf7cd70ff1c0e694b3030fb779dbb4570f04e4b841d62f9296c229e94878ddb"
CONTINUED = "4c8f71d1921c44a09d3e2b1e3ac8026621b3875eb038c5402689ff9f9d3ff571"
DAY_INDEX = "9ad6ccccc9857be971cc476a85320a41cb8843c940a49e93ab77689e6ee25c16"
DAY_ENROLLMENT = "c64a395e3e6ecc16681462838384aa9dcac9be0c0079a4dda8a80c90f131767b"
CLEAN = "e23e115d7d2b6b91d08ca0125a8f0c987300a546560f26a763db257c901ef976"
FOUR_PHRASES = {
    "test": ("afaacf878e49b6f9f95d95575dd09e3a17a3176c6896ca91fa0e687416b9abe9", 9, 41, 335),
    "dev": ("a7e7337af4003efd2815e050d85fcaa081c686242e8c425ba080eb77da975057", 10, 39, 294),
}
MATCHED_STOCK = "a4e722b7ebb018463334405c781b02418ff334010cefd0377a9ec55c6312434d"
CORRECTION_RULES = {
    "baseline": "c9a29a38c1fa14ebe95a4d21f3ad06478a1269c0c98d07fc441c0ed4ea5b897f",
    "anchor": "0717aeffae7d852198f21ae0f82883964c4adfbd59fa35acac445ab48437e3e8",
}
CONVERSATION_PLAN = "2ab269d3865a677117ea1862f0b9a03e00f80138fcfc779e2e2c2e0f35f38b8e"
CONVERSATION_TRAIN = "f38180cd91425693921f622aea17382bd715d5d828e1f00c45e9bae70b1bcb47"
CONVERSATION_LATER = "9612ed74a220dc80b1f6e227eaff298f43aacc4c394c5ce41f1e9ec595e4cdbb"
CONVERSATION_PREDICTIONS = "09ee46eb2fa961cc76f88291f79393e4723a608b5061a842fd022edd1b0b3fdc"
CONVERSATION_PACKETS = {
    "control": "cdf8620948f4a569db2f1fd34619583a83b5b8ff01f0546989409778dce0302d",
    "treatment": "90b52db8df10ccbc54794ed98d4087fdcadc152645028e3aeb269eac8a043fea",
}
SPECIALIST = "8dbe2ba644ad3e8924a6cf8de0bfc98b4ee41e289ed6849cd0a3e95c6eac688b"
FACES = "3b825257fa486a17b55ba8f86fff4e54469453e9209bc6007018788599a27d07"


def _aggregate(folder, filename):
    path = folder / filename
    if not path.is_file() or folder.is_symlink() or path.is_symlink():
        return None
    data = json.loads(path.read_bytes())
    if not isinstance(data, dict):
        raise ValueError("Expected an aggregate report")
    return data


def _count(value, maximum=None):
    if type(value) is not int or value < 0 or (maximum is not None and value > maximum):
        raise ValueError("Invalid aggregate count")
    return value


def _score(item, clips, words):
    if (_count(item["clips"]), _count(item["words"])) != (clips, words):
        raise ValueError("Unexpected evaluation cohort")
    errors, exact = _count(item["errors"]), _count(item["exact"], clips)
    if errors < clips - exact or (exact == clips and errors):
        raise ValueError("Inconsistent exact and error counts")
    return dict(errors=errors, exact=exact)


def transfer_results(folder):
    """Keep four-phrase speaker tests apart from the 24-example session reruns."""
    results = {}
    for split, (digest, people, clips, words) in FOUR_PHRASES.items():
        data = _aggregate(folder, f"base-{split}-scores.json")
        if data is None:
            continue
        p, group = data["protocol"], data["all"]
        if (data["selection"] is not False or data["primary"] != "all.clean.comparisons.attention_vs_projection"
                or (p["split"], p["index_sha256"], p["clean"]["base_sha256"],
                    p["clean"]["checkpoint_sha256"]) != (split, digest, STOCK, CLEAN)
                or (p["shots"], p["updates"], p["seed"], p["beam"], p["decoder"], p["exact"])
                != (4, 16, 42, 6, "raw", "first_choice")
                or any((r["people"], r["clips"], r["words"]) != (people, clips, words) for r in (p, group))):
            raise ValueError("Unexpected four-phrase speaker study")
        row = dict(people=people, clips=clips, words=words)
        for name in ("stock", "clean"):
            row[name] = {k:_score(group[name]["scores"][k], clips, words)
                         for k in ("zero", "projection", "attention", "other_attention")}
        pair = group["clean_vs_stock"]["attention"]
        if (sum(_count(pair["speakers_"+k]) for k in ("improved", "hurt", "tied")) != people
                or pair["delta_errors"] != row["clean"]["attention"]["errors"] - row["stock"]["attention"]["errors"]):
            raise ValueError("Unpaired four-phrase results")
        results[split] = dict(row, improved=pair["speakers_improved"])

    depth = _aggregate(folder, "base-depth-scores.json")
    if depth is not None:
        design = depth["design"]
        recipe = design["recipe"]
        if (depth["selection"] is not False or depth["primary"] != "attention_vs_stock"
                or depth["matched_stock"]["sha256"] != MATCHED_STOCK or design["days"] != DAY_INDEX
                or design["prior"]["checkpoint_sha256"] != CLEAN or design["prior"]["base_sha256"] != STOCK
                or (recipe["base"], recipe["index"], recipe["continued"]) != (STOCK, SESSION_INDEX, CONTINUED)
                or (recipe["support"], recipe["steps"], recipe["seed"], recipe["beam"]) != (24, 96, 42, 6)):
            raise ValueError("Wrong matched session baseline")
        rows = []
        for key, n, words, sessions in [("reserve",200,2866,4), ("later",300,2426,26), ("days",82,851,4)]:
            g = depth["days"]["all"] if key == "days" else depth[key]
            if ((g["clips"], g["words"]) != (n, words)
                    or (key == "later" and g["sessions"] != sessions)
                    or (key != "later" and (_count(g["failures"]) or len(g["by_session"]) != sessions))):
                raise ValueError("Unexpected session cohort")
            stock = _score(g["scores"]["stock"], n, words)
            clean = _score(g["scores"]["attention"], n, words)
            if g["comparisons"]["attention_vs_stock"]["delta_errors"] != clean["errors"] - stock["errors"]:
                raise ValueError("Unpaired session results")
            rows.append(dict(name="TaL1" if key == "days" else "SoniSpeech", clips=n, words=words,
                             sessions=sessions, stock=stock, clean=clean))
        results["sessions"] = rows
    return results


def _offers(data, total, repeats):
    """Saved repeats and unsaved messages are disjoint. Removed-target checks reuse repeats."""
    scores = data["scores"]
    if ("unsaved" in scores) != (total > repeats):
        raise ValueError("Wrong correction library")
    result = dict(hits=0, wrong=0, suggestions=0, wrongSuggestions=0)
    for group, n, eligible in [("repeats",repeats,repeats), ("unsaved",total-repeats,0)]:
        if n == 0:
            continue
        def checked(field, limit):
            value = _count(scores[group][field], limit)
            if sum(_count(s[group][field]) for s in data["speakers"]) != value:
                raise ValueError("Incomplete correction aggregates")
            return value

        if (checked("queries", n), checked("repeats", n)) != (n, eligible):
            raise ValueError("Wrong correction cohort")
        hits = checked("automatic_hit", eligible)
        suggestions = checked("manual_hit", eligible-hits)
        wrong = checked("automatic_wrong", n-hits-suggestions)
        result["hits"] += hits
        result["suggestions"] += suggestions
        result["wrong"] += wrong
        result["wrongSuggestions"] += checked("manual_wrong", n-hits-suggestions-wrong)
    return result


def correction_results(folder):
    """Compare both builds on the same queries. Never pool sparse and full libraries."""
    results = {}
    for split, people, total, sparse in [("test",5,309,74), ("dev",4,234,61)]:
        rows = []
        for mode, repeats in [("quarter",sparse), ("all",total)]:
            row = dict(repeats=repeats)
            for rule, binary in CORRECTION_RULES.items():
                data = _aggregate(folder, f"risk-{rule}-{split}-{mode}.json")
                if data is None:
                    continue
                if ((data["binary"], data["mode"], data["split"]) != (binary, mode, split)
                        or not isinstance(data["speakers"], list) or len(data["speakers"]) != people):
                    raise ValueError("Wrong correction replay")
                row[rule] = _offers(data, total, repeats)
            if CORRECTION_RULES.keys() <= row.keys():
                rows.append(row)
        if len(rows) == 2:
            results[split] = dict(people=people, queries=total, sparse=rows[0], full=rows[1])
    return results


def repeat_results(folder):
    """The absent-target control reuses the same clips, including unrelated queries."""
    results = []
    for corpus, name, n, words, repeats, people in [
            ("phone", "LipType", 309, 1736, 309, 5), ("tal", "TaL1", 53, 510, 13, 1)]:
        data = _aggregate(folder, f"quick-{corpus}.json")
        if data is None:
            continue
        total, groups = data["totals"], data["by_speaker"]
        if ((data["reader"], data["split"], data["corpus"]) != ("Quick", "test", corpus)
                or not isinstance(groups, dict) or len(groups) != people):
            raise ValueError("Wrong Quick replay")

        def checked(field, maximum=None):
            value = _count(total[field], maximum)
            if sum(_count(r[field]) for r in groups.values()) != value:
                raise ValueError("Incomplete repeat aggregates")
            return value

        if (checked("queries"), checked("words"), checked("repeats")) != (n, words, repeats):
            raise ValueError("Wrong repeat cohort")
        scores = []
        for key in ("raw", "legacy", "automatic"):
            entry = _score(dict(clips=n, words=words, errors=checked(key), exact=checked(key+"_exact")), n, words)
            if key != "raw":
                entry["hits"] = checked(key+"_hit", min(repeats, entry["exact"]))
            scores.append(entry)
        results.append(dict(name=name, clips=n, words=words, repeats=repeats, people=people, scores=scores,
                            wrong=checked("automatic_wrong", n-scores[-1]["hits"]), absent=checked("negative", n)))
    return results


def reader_results(folder):
    """Only the matched USR search is comparable with the six-beam readers."""
    rows = {key: {} for key in ("stock", "alternate", "usr")}
    checks = []
    converted = None
    for trial, phase in [("raw", "initial"), ("fit", "silent"), ("mix", "mixed")]:
        data = _aggregate(folder, f"second-{trial}.json")
        if data is None:
            continue
        if (data["source"] != READER19 or data["split"] != "dev" or data["width"] != 6
                or data["batch"] != 6 or (converted is not None and converted != data["converted"])):
            raise ValueError("Mismatched Auto-AVSR development report")
        converted = data["converted"]
        scores = data["scores"]
        rows["stock"]["mixed"] = _score(scores["mixed"], 97, 761)
        if rows["stock"]["mixed"] != dict(errors=435, exact=5):
            raise ValueError("Missing mixed reference")
        if trial != "mix":
            rows["stock"][phase] = _score(scores["stock" if trial == "raw" else "stock4"], 97, 761)
        rows["alternate"][phase] = _score(scores["original19" if trial == "raw" else "adapted19"], 97, 761)
        if trial != "raw":
            test = _aggregate(folder, f"second-{trial}-test.json")
            if test is not None:
                if (test["source"] != READER19 or test["converted"] != converted
                        or test["split"] != "test" or test["width"] != 6
                        or _score(test["scores"]["mixed"], 101, 812) != dict(errors=560, exact=0)):
                    raise ValueError("Unpaired Auto-AVSR test report")
                checks.append(dict(name="Auto-AVSR 19.1 · "+phase, **_score(test["scores"]["adapted19"], 101, 812)))
    log = folder / "usreval.log"
    if log.is_file() and not log.is_symlink() and not folder.is_symlink():
        for line in log.read_text().splitlines():
            if not line.startswith("{") or not line.endswith("}"):
                continue
            item = json.loads(line)
            if item.get("event") != "done" or item.get("search") != "matched":
                continue
            if (item["sha256"] != USR or item["dataset_sha256"] != DEV or item["split"] != "dev"
                    or item["beam"] != 6 or item["primary"] is not True or item.get("limit") is not None):
                raise ValueError("Wrong USR baseline")
            rows["usr"]["initial"] = _score(item, 97, 761)
    for filename, phase in [("usr-decision.json", "silent"), ("usrmixed.json", "mixed")]:
        data = _aggregate(folder, filename)
        if data is None or data.get("reason") == "training_timeout":
            continue
        recipe = data["recipe"]
        if (data["dev"] != DEV or recipe.get("sha256", recipe.get("model")) != USR
                or (phase == "silent" and (recipe["primary"] != "matched" or recipe["beam"] != 6))
                or (phase == "mixed" and (recipe["silent"], recipe["quota"]) != (555, 1000))):
            raise ValueError("Wrong USR fit")
        rows["usr"][phase] = _score(data["scores"]["matched"], 97, 761)
        if phase == "mixed" and data["passed"] is True:
            test = _aggregate(folder, "usrmixed-test.json")
            if test is not None:
                checks.append(dict(name="USR 2.0 Huge · mixed", **_score(test["matched"], 101, 812)))
    refits = []
    for key, arm, name in [("align", "aligned", "Alignment"), ("midpoint", "midpoint", "Midpoint CTC")]:
        data = _aggregate(folder, key+"-dev.json")
        if data is None:
            continue
        # Only the first paired fit is the candidate. A second seed is a veto.
        scores = data["pairs"][0]["scores"] if key == "midpoint" else data["scores"]
        if data["dev"] != DEV or data["beam"] != 6 or _score(scores["prior"], 97, 761) != dict(errors=435, exact=5):
            raise ValueError("Wrong paired refit cohort")
        refits.append(dict(name=name, control=_score(scores["control"], 97, 761)["errors"],
                           trial=_score(scores[arm], 97, 761)["errors"]))
    return dict(rows=[dict(name=name, **rows[key]) for key, name in
                      [("stock", "Auto-AVSR"), ("alternate", "Auto-AVSR 19.1"), ("usr", "USR 2.0 Huge")]
                      if rows[key]], test=checks, refits=refits)


def language_results(folder):
    """Public, fixed 0.30 diagnostic. Keep development and both regressions separate."""
    output = []
    for split, name, n, words, baseline in [("dev", "TaL dev", 97, 761, (435, 5)),
                                           ("test", "TaL test", 101, 812, (560, 0)),
                                           ("phone", "LipType", 867, 4877, (3390, 109))]:
        data = _aggregate(folder, "cross-"+split+".json")
        if data is None:
            continue
        if (data["source"], data["lm_sha256"], data["dose"], data["corpus"], data["mode"]) != (
                PRIOR, ENGLISH, .3, split, "fixed diagnostic only"):
            raise ValueError("Wrong public language comparison")
        scores = data["scores"]["all"]
        row = {key: _score(scores[key], n, words) for key in ("prior", "guarded", "markers", "fusion")}
        if (row["prior"]["errors"], row["prior"]["exact"]) != baseline:
            raise ValueError("Unmatched language baseline")
        output.append(dict(name=name, clips=n, words=words, **row,
                           lost=_count(scores["guarded"]["lost"], row["prior"]["exact"])))
    return output


def session_results(folder):
    data = _aggregate(folder, "session-scores.json")
    if data is None:
        return []
    p = data["protocol"]
    if (data["primary"] != "unique24_raw_vs_repeat12_raw" or p["prior_sha256"] != PRIOR
            or p["lm_sha256"] != ENGLISH or (p["lm_weight"], p["beam"], p["speakers"],
            p["updates_per_fit"], p["words_per_fit"]) != (.3, 6, 1, 96, 648)):
        raise ValueError("Unexpected SoniSpeech comparison")
    rows = []
    for split, n, words in [("all", 200, 2866), ("short", 42, 286)]:
        group = data[split]
        if (group["clips"], group["words"]) != (n, words):
            raise ValueError("Mismatched SoniSpeech subset")
        scores = {arm: [_score(group["scores"][arm+"_"+mode], n, words) for mode in ("raw", "lm")]
                  for arm in ("zero", "repeat12", "unique24")}
        rows.append(dict(clips=n, words=words, **scores))
    return rows


def _rest_counts(groups, sizes):
    """Return only counts with text. The reviewed closed windows are nested."""
    if not isinstance(groups, dict) or not set(sizes) <= groups.keys():
        raise ValueError("Missing quiet-hold groups")
    kept = {}
    for key, n in sizes.items():
        g = groups[key]
        kept[key] = _count(g["retained"], n)
        blocked = _count(g["blocked"], n)
        quiet, weak = _count(g["quiet"], n), _count(g["weak"], n)
        if (_count(g["n"]) != n or _count(g["text"]) != n or _count(g["frozen"])
                or kept[key] + blocked != n or not quiet + weak - n <= blocked <= min(quiet, weak)):
            raise ValueError("Inconsistent quiet-hold comparison")
    if kept["closed"] + kept["edges"] != kept["all_edges"]:
        raise ValueError("Mismatched closed and other windows")
    return kept


def rest_results(folder):
    """The signed release check covers the 36 swallow inputs and three messages."""
    data = _aggregate(folder, "rest-summary.json")
    if data is None:
        return {}
    if _count(data["version"]) != 1 or set(data["splits"]) != {"dev", "test"}:
        raise ValueError("Wrong quiet-hold study")
    results = {}
    for split, closed, tal, phone in [("test", 18, 101, 58), ("dev", 20, 97, 49)]:
        sizes = dict(full=12, all_edges=24, closed=closed, edges=24-closed, tal=tal, short_phone=phone)
        if split == "test":
            sizes["flagged_phone"] = 1  # Separate historical exception, outside either speech sample.
        readers = data["splits"][split]
        if set(readers) != {"Quick", "Personal"}:
            raise ValueError("Incomplete reader pair")
        results[split] = dict(n=sizes, checked=39)
        for model in ("Quick", "Personal"):
            r = readers[model]
            if (r["model"], r["split"], _count(r["release_checked"])) != (model, split, 39):
                raise ValueError("Mismatched signed release check")
            kept = _rest_counts(r["summary"], sizes)
            if split == "test":
                # One take followed a calibration prompt. Its two edges are outside 'closed'.
                subset = dict(full=11, all_edges=22, closed=18, edges=4)
                strict = _rest_counts(r["strict_first"], subset)
                if any(not 0 <= kept[k] - strict[k] <= sizes[k] - n for k, n in subset.items()):
                    raise ValueError("Invalid first-prompt subset")
                kept["strict_full"], kept["strict_edges"] = strict["full"], strict["all_edges"]
            elif r["strict_first"] is not None:
                raise ValueError("Unexpected development subset")
            results[split][model] = kept
    return results


def qv_results(folder):
    """A fixed three-seed repeat on the same three cohorts. No pooled win rate."""
    stock, mixed, days, repeat = [_aggregate(folder, name + "-scores.json")
                                  for name in ("depth-stock", "depth-mixed", "days", "repeat")]
    if any(d is None for d in (stock, mixed, days, repeat)):
        return []
    if not {"7", "77"} <= repeat.keys():
        raise ValueError("Incomplete Q/V repeat")

    def check(protocol, **expected):
        for key, value in expected.items():
            if key not in protocol or type(protocol[key]) is not type(value) or protocol[key] != value:
                raise ValueError("Mismatched Q/V fit")

    arms = ["projection", "attention", "encoder"]
    for data in (stock, mixed, days):
        if data["primary"] != "all.attention_vs_projection" or data["selection"] is not False:
            raise ValueError("Wrong Q/V comparison")
        p = data["protocol"]
        check(p, version=1, base=STOCK, backbone="mixed" if data is mixed else "stock",
              previous=PRIOR if data is mixed else None, seed=42, support=24, steps=96, passes=4,
              batch=1, beam=6, decoder="frozen", rank=16, attention_rank=4, lr=.00125,
              attention_lr=.00025, encoder_lr=.000004)
        if data is days:
            check(p, arms=["zero", "repeat12"] + arms, collection="TaL1", index=DAY_INDEX,
                  enrollment=DAY_ENROLLMENT, supports=[1, 2], checks=[3, 4, 5, 6])
        else:
            check(p, arms=arms, index=SESSION_INDEX, continued=CONTINUED)
    for seed in (7, 77):
        check(repeat[str(seed)]["protocol"], version=1, source=STOCK, seed=seed,
              groups=["reserve", "later", "days"], index=SESSION_INDEX, extra=CONTINUED,
              days=DAY_INDEX, baseline="projection", arms=arms[:2], epochs=4,
              rank=16, attention_rank=4, rate=.00125, attention_rate=.00025)

    rows = []
    for key, source, clips, words, sessions in [("reserve", "all", 200, 2866, 4),
                                                ("later", "extra", 300, 2426, 26),
                                                ("days", "all", 82, 851, 4)]:
        def scores(group, methods):
            if (_count(group["clips"]), _count(group["words"])) != (clips, words):
                raise ValueError("Wrong Q/V cohort")
            if "by_session" in group:
                if (_count(group["failures"]) or not isinstance(group["by_session"], dict)
                        or len(group["by_session"]) != sessions):
                    raise ValueError("Incomplete Q/V sessions")
            elif _count(group["sessions"]) != sessions:
                raise ValueError("Wrong Q/V sessions")
            return {arm:_score(group["scores"][arm], clips, words) for arm in methods}

        first = (days if key == "days" else stock)[source]
        row = dict(name="TaL1" if key == "days" else "SoniSpeech", clips=clips, words=words,
                   stock=[dict(seed=42, **scores(first, arms))])
        for seed in (7, 77):
            group = repeat[str(seed)][key]
            row["stock"].append(dict(seed=seed, **scores(group["all"] if key == "days" else group, arms[:2])))
        if key != "days":
            row["mixed"] = scores(mixed[source], arms)
        rows.append(row)
    return rows


def _conversation_groups(data, arms, *, later=False):
    """All and 5–8 words are nested. Never pool the rows or export session results."""
    sizes = [(300, 2426), (163, 1117)] if later else [(200, 2866), (42, 286)]
    groups = []
    for split, (n, words) in zip(("all", "short"), sizes):
        group = data[split]
        if (_count(group["clips"]), _count(group["words"])) != (n, words):
            raise ValueError("Wrong conversation subset")
        if later:
            if group["sessions"] != 26:
                raise ValueError("Wrong later sessions")
        elif (_count(group["failures"]) or not isinstance(group["by_session"], dict)
              or len(group["by_session"]) != 4):
            raise ValueError("Incomplete original sessions")
        scores = {arm: _score(group["scores"][arm], n, words) for arm in arms}
        groups.append(dict(clips=n, words=words, scores=scores))
    for arm in arms:
        full, short = [g["scores"][arm] for g in groups]
        if (full["errors"] < short["errors"] or
                not 0 <= full["exact"] - short["exact"] <= sizes[0][0] - sizes[1][0]):
            raise ValueError("Inconsistent nested conversation scores")
    return groups


def _conversation_transfer(data):
    recipe = data["recipe"]
    if (data["selection"] is not False or data["decoder"] != "attention_ctc" or data["beam"] != 6
            or data["packets"] != CONVERSATION_PACKETS or recipe["initial_sha256"] != PRIOR
            or recipe["plan_sha256"] != CONVERSATION_PLAN or recipe["conversation_sha256"] != CONVERSATION_TRAIN
            or (recipe["tal_clips"], recipe["conversation_clips"]) != (555, 300)):
        raise ValueError("Wrong conversation transfer")
    rows = []
    for split, name, sha, n, words in [("dev", "TaL dev", DEV, 97, 761),
                                       ("test", "TaL test", TAL_TEST, 101, 812)]:
        group = data[split]
        if group["dataset_sha256"] != sha or group["speakers"] != 12:
            raise ValueError("Unexpected TaL split")
        scores = {arm: _score(group["scores"][arm], n, words) for arm in ("prior", "control", "treatment")}
        rows.append(dict(name=name, clips=n, words=words, **scores))
    return rows


def _flare_results(folder):
    # The full run includes the frozen and 24-clip checks. Use each only once.
    data = _aggregate(folder, "full-flares.json")
    extended = data is not None
    if not extended:
        data = _aggregate(folder, "quick-flares.json")
    if data is None:
        return []
    if (data["primary"] != "short.lips_support24_vs_prior24"
            or data["extended"] != "short.lips_conversation324_vs_auto324"
            or data["index_sha256"] != SESSION_INDEX or data["original_sha256"] != SESSION_ORIGINAL
            or data["conversation_sha256"] != (CONVERSATION_PREDICTIONS if extended else None)
            or data["faces_sha256"] not in (None, FACES)):
        raise ValueError("Wrong FLARE comparison")
    arms = ["prior", "prior24"]
    if extended:
        arms += ["auto300", "auto324"]
    for view in (["lips", "both"] if data["faces_sha256"] else ["lips"]):
        arms += [view+"_frozen", view+"_support24"]
        if extended:
            arms += [view+"_conversation300", view+"_conversation324"]
    return _conversation_groups(data, arms)


def conversation_results(folder):
    results = {}
    for name, key in [("short-report.json", "later"), ("conversation-scores.json", "original")]:
        data = _aggregate(folder, name)
        if data is None:
            continue
        p = data["protocol"]
        if (p["prior_sha256"] != PRIOR or p["index_sha256"] != SESSION_INDEX
                or p["original_sha256"] != SESSION_ORIGINAL or p["plan_sha256"] != CONVERSATION_PLAN
                or p["packets"] != CONVERSATION_PACKETS or (p["beam"], p["search"], p["crop"],
                    p["speakers"], p["updates_per_fit"]) != (6, "raw", "smoothed", 1, 96)):
            raise ValueError("Mismatched conversation reader")
        readers = ["prior", "control", "treatment"]
        if key == "later":
            if (data["speaker_count"] != 1 or data["cohort"] != CONVERSATION_LATER
                    or data["specialist"] != SPECIALIST):
                raise ValueError("Unexpected short-message check")
            readers.append("specialist")
        elif (data["primary"] != "short.treatment_unique24_vs_control_unique24"
              or data["predictions_sha256"] != CONVERSATION_PREDICTIONS):
            raise ValueError("Unexpected original comparison")
        arms = [r+"_"+mode for r in readers for mode in ("zero", "unique24")]
        results[key] = _conversation_groups(data, arms, later=key=="later")
    tal = _aggregate(folder, "tal.json")
    if tal is not None:
        results["transfer"] = _conversation_transfer(tal)
    flare = _flare_results(folder)
    if flare:
        results["flare"] = flare
    return results


def negative_results(folder):
    """Native Quick and the Python margin experiment use different matchers."""
    results = {}
    novel = _aggregate(folder, "quick-novel.json")
    if novel is not None:
        c = novel["counts"]
        if ((novel["source"], novel["reader"], novel["library"], novel["sessions"])
                != (CONVERSATION_LATER, "Quick", 96, 26) or (c["queries"], c["words"], c["repeats"],
                c["automatic_hit"]) != (300, 2426, 0, 0) or c["negative"] != c["automatic_wrong"]):
            raise ValueError("Wrong novel Quick control")
        results["quick"] = dict(wrong=_count(c["negative"], 300),
                                omissions=_count(novel["any_omission_triggers"], 300))
    rows = []
    for name, source, later in [("short", CONVERSATION_TRAIN, False), ("later", CONVERSATION_LATER, True)]:
        data = _aggregate(folder, name+"-negatives.json")
        if data is None:
            continue
        if (data["source"] != source or data["reader"] != PRIOR or data.get("later_sessions", False) is not later):
            raise ValueError("Wrong Python control")
        counts = []
        for size in ("8", "24", "96", "nearest_with_five"):
            item = data["libraries"][size]
            old, candidate = _count(item["old"], 300), _count(item["candidate"], 300)
            if item["trials"] != 300 or old + _count(item["added"]) != candidate:
                raise ValueError("Inconsistent false matches")
            counts.append([old, candidate])
        rows.append(dict(name="Later" if later else "First", counts=counts))
    if rows:
        results["python"] = rows
    return results


def private_language_results(folder):
    """Local page only. No per-clip items or specific calibration groups."""
    output = []
    for name in ("Quick", "Personal"):
        data = _aggregate(folder, "lm-"+name+".json")
        if data is None:
            continue
        if data["reader"] != name:
            raise ValueError("Mismatched local reader")
        scores = []
        for arm in ("original", "englishLight", "englishMiddle", "english"):
            result = data["scores"][arm]
            group = result["metrics"]["all"]
            ms = result["median_decoder_ms"]
            if type(ms) not in (int, float) or not math.isfinite(ms) or not 0 < ms < 60000:
                raise ValueError("Invalid decoder timing")
            score = _score(dict(clips=group["clips"], words=group["words"],
                                errors=group["raw"]["errors"], exact=group["raw"]["exact"]), 17, 119)
            scores.append(dict(ms=round(ms), **score))
        output.append(dict(name=name, scores=scores))
    return output


def frontier_results(folder):
    if not folder.is_dir() or folder.is_symlink():
        return {}
    readers = reader_results(folder)
    data = dict(repeats=repeat_results(folder), language=language_results(folder), sessions=session_results(folder),
                rest=rest_results(folder), qv=qv_results(folder/"conversation"),
                conversation=conversation_results(folder/"conversation"), negatives=negative_results(folder/"conversation"))
    if not (folder/"clean").is_symlink():
        reports = folder/"clean"/"confirm"
        data.update(transfer=transfer_results(reports), corrections=correction_results(reports))
    if readers["rows"]:
        data["readers"] = readers
    return {k:v for k,v in data.items() if v}


def frontend_results(folder):
    """Only expose aggregate fixed-step joint decoding scores, never prompts."""
    path = folder / "progress.jsonl"
    if not path.is_file():
        return []
    names = {"prior": "Previous mixed", "projection": "Projection only",
             "pixels": "Visual front end", "camera": "Front end + lighting and scale"}
    losses = {}
    out = []
    for line in path.read_text().splitlines():
        if not line.endswith("}"):
            continue
        item = json.loads(line)
        key = item.get("arm")
        if key not in names:
            continue
        if item.get("event") == "train" and item["processed"] == 555:
            losses.setdefault(key, {})[item["epoch"]] = item["mean_loss"]
        if item.get("event") != "score" or item.get("split") != "dev":
            continue
        if (item["digest"] != "a34291e09199e34ab77a83762a2c0a1e9bdac1b271cef80a5fc008e813b25104"
                or item["clips"] != 97 or item["words"] != 761 or not 0 <= item["exact"] <= 97
                or not 0 <= item["best3"] <= item["errors"]):
            raise ValueError("Mismatched front-end validation set")
        if key != "prior" and set(losses.get(key, {})) != {1, 2, 3}:
            raise ValueError("Incomplete front-end training")
        out.append(dict(name=names[key], errors=item["errors"], best3=item["best3"],
                        exact=item["exact"], losses=[losses[key][i] for i in sorted(losses.get(key, {}))],
                        url=evaluation_url(folder / (key+".push"))))
    return out


def frontend_check(folder):
    """Show paired regression cohorts only after the winning archive is verified."""
    if not (folder / "closed").is_file():
        return None
    decision = json.loads((folder / "decision.json").read_bytes())
    external = json.loads((folder / "external.json").read_bytes())
    rows = [json.loads(line) for line in (folder / "progress.jsonl").read_text().splitlines()]
    test = [r for r in rows if r.get("split") == "test" and r.get("event") == "score"]
    if (len(test) != 1 or test[0]["arm"] != decision["winner"]
            or external["frontend"] != decision["winner"] or not decision["winner"]
            or external["frontend_sha256"] != decision["sha256"]
            or test[0]["digest"] != "6d1d9fbea187fc454ec7580862337a984485d0828e6571f0ba434b08dbd2b4eb"
            or external["tracked"]["clips"] != 866 or external["people"] != 10):
        raise ValueError("Incomplete visual study regression checks")
    output = []
    for name, row, clips, words in [("TaL", test[0], 101, 812), ("LipType", external["all"], 867, 4877),
                                    ("Everyday subset", external["everyday"], 525, 2669)]:
        if (row["clips"] != clips or row["words"] != words or not 0 <= row["exact"] <= clips
                or not 0 <= row["best3"] <= row["errors"]):
            raise ValueError("Unexpected regression cohort")
        output.append(dict(name=name, clips=clips, words=words, errors=row["errors"], exact=row["exact"]))
    return output


def fewshot_results(folder):
    """Publish paired aggregate counts only. Suppress incomplete transfers."""
    if not (folder/"closed").is_file():
        return []
    output = []
    for dataset, view, split, label, clips, words in [
        ("tal", "tal", "dev", "TaL dev", 97, 761),
        ("tal", "tal", "test", "TaL test", 101, 812),
        ("tal", "tal", "reserved", "TaL shared", 90, 1694),
        ("soni", "native", "check", "Native", 100, 1475),
        ("soni", "smoothed", "check", "Stabilized", 100, 1475),
    ]:
        for key, model in [("stock", "Stock"), ("prior", "Mixed"), ("camera", "Camera")]:
            report = json.loads((folder/f"{key}-{dataset}.json").read_bytes())[view][split]
            row = dict(cohort=label, model=model, clips=clips, words=words)
            for arm in (["base", "other", "adapt", "fast"] if view=="tal" else ["base", "adapt", "fast"]):
                score = report["scores"][arm]
                costs = report["costs"][arm]
                if (score["words"] != words or score["clips"] != clips or len(costs) != clips
                        or any(type(x) is not int or x < 0 for x in costs)
                        or sum(costs) != score["errors"] or costs.count(0) != score["exact"]):
                    raise ValueError("Mismatched few-shot cohort")
                row[arm] = dict(errors=score["errors"], exact=score["exact"])
            output.append(row)
    return output


def accuracy_results(folder):
    """Compare fixed enrollment budgets. Only aggregate verified public results."""
    if not (folder/"closed").is_file():
        return []
    output = []
    def add(name, packet, key, split):
        n, words = {"dev":(97,761), "test":(101,812), "reserved":(90,1694), "check":(100,1475)}[split]
        stats, costs = packet["scores"], packet["costs"]
        if key:
            stats, costs = stats[key], costs[key]
        if (stats["words"] != words or stats["clips"] != n or len(costs) != n
                or any(type(x) is not int or x < 0 for x in costs)
                or stats["errors"] != sum(costs) or stats["exact"] != costs.count(0)):
            raise ValueError("Invalid public accuracy comparison")
        output.append(dict(name=name, split=split, clips=n, words=words,
                           errors=sum(costs), exact=costs.count(0)))
    def read(name):
        return json.loads((folder/(name+".json")).read_bytes())
    for split in ("dev","test","reserved"):
        tempo = read("tempo")["tal"][split]
        add("Mixed baseline", tempo, "raw6", split)
        add("Wider search", tempo, "raw24", split)
        add("Speed adjustment", tempo, "tempo6", split)
        add("Encoder refit", read("short-mixed-tal")[split], None, split)
        add("One update", read("meta")[split], "fixed", split)
        add("Learned update", read("meta")[split], "learned", split)
    for name, trial, key in [("Projection · 12", "adapt", "raw6"),
                             ("Deeper · 12", "deeper", "raw6"),
                             ("Deeper, wide · 12", "deeper", "raw24"),
                             ("Specialist · 1,248", "specialist", "raw6")]:
        add(name, read(trial)["smoothed"]["check"], key, "check")
    return output


def motion_results(folder):
    """Report only the closed study's paired aggregate scores and GPU timing."""
    if not (folder/"closed").is_file():
        return None
    def read(name):
        return json.loads((folder/(name+".json")).read_bytes())
    def score(record,n,w):
        if (record["words"]!=w or record["clips"]!=n or not 0<=record["exact"]<=n
                or not 0<=record["best3"]<=record["errors"]):
            raise ValueError("Wrong motion study population")
        return dict(errors=record["errors"],exact=record["exact"],wer=record["errors"]/w)
    names = {"prior":"Mixed baseline","control":"Refit only","pause":"Longer pauses",
             "count":"Token count","joint":"Pauses + count"}
    decision, test, speed = map(read,["decision","regression","speed"])
    chosen = decision["trial"]
    if (chosen not in names or chosen=="prior" or (decision["winner"] or "joint")!=chosen
            or len(speed["observations"])!=24 or test["prior"]["errors"]!=560):
        raise ValueError("Incomplete motion check")
    phone = []
    if (folder/"external.json").exists():
        external = read("external")
        if external["motion_sha256"] != decision["digest"] or external["motion"] != chosen:
            raise ValueError("Different motion model on phone check")
        phone = [dict(name=names["prior"],errors=3390,exact=109,wer=3390/4877),
                 dict(name=names[chosen],**score(external["all"],867,4877))]
    return dict(dev=[dict(name=name,url=evaluation_url(folder/(k+".push")),
                          **score(decision["scores"][k],97,761)) for k,name in names.items()],
                phone=phone,
                test=[dict(name=names[k],**score(test[arm],101,812))
                      for k,arm in [("prior","prior"),(chosen,"trial")]],
                timing=[round(speed[k],1) for k in ("prior_ms","trial_ms")],
                qualified=decision["winner"] is not None)


def pooled(directory, runs):
    """Only publish aggregate metrics. A missing report never becomes a zero."""
    pending = [r for r in runs if r["key"] in POOL]
    if not pending:
        return None
    def records(path):
        if not path.is_file():
            return []
        return [json.loads(line) for line in path.read_text().splitlines()
                if line.startswith("{") and line.endswith("}")]
    out = dict(development=[], external=[], test=[], frontend=frontend_results(directory/"frontend"),
               frontendCheck=frontend_check(directory/"frontend"), fewshot=fewshot_results(directory/"fewshot"),
               accuracy=accuracy_results(directory/"accuracy02"), motion=motion_results(directory/"motion"))
    for run in pending:
        scores = records(directory / (run["key"] + ".beam"))
        if len(scores) != 2:
            continue
        stock, trial = scores
        if (stock["errors"] != 681 or trial["model"] != "trial" or
                any(v["clips"] != 97 or v["words"] != 761 or v["width"] != 6 for v in scores)):
            raise ValueError("Unexpected development beam metrics")
        out["development"].append(dict(name=run["name"],errors=trial["errors"],exact=trial["exact"]))
    base = directory / "pooled"
    for item in records(base / "lip.log"):
        if item.get("total") == 867 and 0 <= item["tracked"] <= item["processed"] <= 867:
            out["processed"] = item["processed"]
            out["tracked"] = item["tracked"]
    selection = records(base / "selected.json")
    if len(selection) != 1:
        return out
    tag = "multi" + selection[0]["key"]
    winner = next((r for r in pending if r["key"] == tag), None)
    if winner is None:
        return out
    out["selected"] = winner["name"] + " · Pass " + str(selection[0]["epoch"])
    for item in records(base / "final_tal.jsonl"):
        if item.get("clips") == 101 and item["words"] == 812 and item["width"] == 6:
            out["test"].append(dict(name="Stock" if item["model"]=="stock" else out["selected"],
                                    errors=item["errors"], exact=item["exact"]))
    for item in records(base / "final_lip.jsonl"):
        if item.get("all",{}).get("clips") != 867 or item["people"] != 10:
            continue
        name = {"stock":"Stock", "prior.pt":"Research", selection[0]["path"]:out["selected"]}[item["checkpoint"]]
        values = item["all"]
        out["external"].append(dict(name=name, errors=values["errors"], words=values["words"], exact=values["exact"]))
    if any(r["key"] in TRANSFER for r in pending):
        # The collector marks the archive closed only after verifying the
        # selected checkpoint. Don't let last round's results imply completion.
        night = directory / "night"
        out["transferPending"] = True
        frozen = records(night / "transfer-selection.json")
        if len(frozen) != 1 or not (night / "closed").is_file():
            return out
        choice = frozen[0]["winner"]
        if choice is None:
            out["transferPending"] = False
            return out
        tag = "multi" + choice["key"]
        run = next((r for r in pending if r["key"] == tag and tag in TRANSFER), None)
        tal = records(night / "transfer-tal.jsonl")
        lip = [r for r in records(night / "transfer-liptype.jsonl") if "all" in r]
        if (not run or choice["epoch"] not in range(1, 6)
                or choice["path"] != f"{choice['key']}/epoch-{choice['epoch']:03d}.pt"
                or len(tal) != 2 or tal[0]["model"] != "stock" or tal[0]["errors"] != 765
                or tal[1]["model"] != "trial" or any(
                    s["clips"] != 101 or s["words"] != 812 or s["width"] != 6 or
                    s["digest"] != "6d1d9fbea187fc454ec7580862337a984485d0828e6571f0ba434b08dbd2b4eb"
                    for s in tal)
                or len(lip) != 1 or lip[0]["checkpoint"] != choice["path"]
                or lip[0]["people"] != 10 or lip[0]["tracked"]["clips"] != 866
                or lip[0]["all"]["clips"] != 867 or lip[0]["all"]["words"] != 4877):
            return out
        name = run["name"] + " · Pass " + str(choice["epoch"])
        out["test"].append(dict(name=name, errors=tal[1]["errors"], exact=tal[1]["exact"]))
        values = lip[0]["all"]
        out["external"].append(dict(name=name, errors=values["errors"], words=values["words"], exact=values["exact"]))
        out["transferPending"] = False
    return out


def report(directory):
    runs = []
    baseline = None
    native = []
    for line in (directory/"runs.txt").read_text().splitlines():
        key,epochs,name = line.split(" ",2)
        if not re.fullmatch(r"[a-z]+",key):
            raise ValueError("Expected lowercase trial ID")
        multi = key.startswith("multi")
        trial_baseline = None
        log=directory/(key+".jsonl")
        events=[]
        if log.exists():
            for entry in log.read_text().splitlines():
                if not (entry.startswith("{") and entry.endswith("}")):
                    continue
                data=json.loads(entry)
                events.append({k:v for k,v in data.items() if k in FIELDS})
        evaluation=directory/(key+".ctc")
        scores=[]
        if evaluation.exists():
            for entry in evaluation.read_text().splitlines():
                if not entry.startswith("{") or not entry.endswith("}"):
                    continue
                metric=json.loads(entry)
                score={k:metric[k] for k in ("epoch","clips","words","exact")}
                score["errors"]=metric["word_errors"]
                score["loss"]=metric.get("teacher_forced_joint_loss")
                url = evaluation_url(directory / f"{key}-epoch{score['epoch']}.push")
                if url:
                    score["url"] = url
                if score["epoch"]==0:
                    previous = trial_baseline if multi else baseline
                    if previous and any(previous[k]!=score[k] for k in ("words","errors","clips","exact")):
                        raise ValueError("Mismatched evaluation sets")
                    trial_baseline=score
                    if not multi:
                        baseline=score
                else:
                    scores.append(score)
        run = dict(key=key,name=name,epochs=int(epochs),events=events,evaluations=scores,multi=multi)
        runs.append(run)
        if multi:
            run["baseline"] = trial_baseline
            continue
        for path in sorted(directory.glob(key+"[0-9]*.reader.json")):
            epoch=int(path.name[len(key):].split(".")[0])
            native.append(reader(path, name+" · Epoch "+str(epoch)))
    if (directory/"stock.reader.json").exists():
        native.insert(0,reader(directory/"stock.reader.json","Base"))
    active = [r for r in runs if r["key"] in POOL]
    more = pooled(directory, runs)
    if any(r["key"] in TRANSFER for r in active):
        active = [r for r in active if r["key"] in TRANSFER]
    if not active:
        active = runs[-1:]
    stages = [r["events"][-1]["event"] if r["events"] else None for r in active]
    if "time_limit" in stages:
        state = "failed"
    elif not stages or all(s is None for s in stages):
        state = "preparing"
    elif all(s == "done" for s in stages) and all(
            len(r["evaluations"]) == r["epochs"] for r in active if r["multi"]):
        pending = any(r["key"] in POOL and not (directory / (r["key"] + ".beam")).is_file()
                      for r in active)
        if more:
            scored = {s["name"] for s in more["development"]}
            pending |= any(r["name"] not in scored for r in active)
        state = "evaluating" if pending or (more and (len(more["external"]) < 3 or more.get("transferPending"))) else "complete"
    else:
        state = "running"
    return dict(runs=runs,pooled=more,baseline=baseline,native=native,state=state,locked=locked_results(directory),
                frontier=frontier_results(directory/"frontier"),
                multiTest=locked_results(directory, multi=True),
                updated=datetime.now().astimezone().isoformat(timespec="seconds"))


def locked_results(directory, multi=False):
    """Only publish aggregate counts for complete, paired test cohorts."""
    fields = ("clips","words","stock","trial","stockExact","trialExact","improved","hurt")
    try:
        data = json.loads((directory/("multi-test.json" if multi else "locked.json")).read_bytes())
        if not isinstance(data["name"], str) or not data["name"].strip():
            return None
        result = {"name": data["name"], "gpu": multi or data.get("decoder")=="greedy_ctc"}
        cohorts = (("tal",101),) if multi else (("soni",650),("tal",82))
        for key, count in cohorts:
            source = data if multi else data[key]
            scores = {field: source[field] for field in fields}
            if any(type(v) is not int or v < 0 for v in scores.values()):
                return None
            if (scores["clips"] != count or not scores["words"] or
                    max(scores["stockExact"],scores["trialExact"],scores["improved"]+scores["hurt"]) > count):
                return None
            result[key] = scores
        if multi and (directory/"multi-beam.json").is_file():
            beam = json.loads((directory/"multi-beam.json").read_bytes())
            base, trial = beam["results"]
            if (beam["name"]==data["name"] and [base["model"],trial["model"]]==["stock","trial"]
                    and all(r["decoder"]=="attention_ctc" and r["digest"]==data["dataset_sha256"]
                            and r["clips"]==101 and r["words"]==data["words"]
                            and 0<=r["exact"]<=101 and r["errors"]>=0 for r in (base,trial))):
                result["beam"] = dict(clips=101, words=data["words"], stock=base["errors"],
                                      trial=trial["errors"], stockExact=base["exact"],
                                      trialExact=trial["exact"], width=trial["width"])
        return result
    except (FileNotFoundError, ValueError, KeyError, TypeError):
        return None


def reader(path, name):
    v=json.loads(path.read_bytes())
    record = dict(name=name,clips=v["clips"],words=v["words"],errors=v["raw"]["errors"],exact=v["raw"]["exact"])
    key = path.name.removesuffix(".reader.json")
    for suffix in ("-v2-eval", "-eval"):
        meta = path.parent / (key + suffix) / "metadata.json"
        if not meta.is_file():
            continue
        summary = json.loads(meta.read_bytes())
        if summary.get("reward_version") == "word-accuracy-v2":
            if (summary["num_examples"], summary["reference_words"], summary["word_errors"]) != (
                    record["clips"], record["words"], record["errors"]):
                raise ValueError("Reward metadata does not match the Mac replay")
            record["reward"] = summary["avg_reward"]
            break
    receipt = path.with_name(key+".push")
    url = evaluation_url(receipt)
    if url:
        record["url"] = url
    return record


def evaluation_url(receipt):
    if receipt.is_file():
        match = re.search(r"^View results:\s+(https://app\.primeintellect\.ai/dashboard/evaluations/[a-z0-9]+)$",
                          receipt.read_text(), re.MULTILINE)
        if match:
            return match.group(1)
    return None


def preview_results(folder):
    """Mac replay only. Never forward transcript fields, filenames or per-clip data."""
    path = folder / "mac-preview.json"
    if not path.is_file():
        return None
    source = json.loads(path.read_bytes())
    def number(value, limit):
        if type(value) is not int or not 0 <= value <= limit:
            raise ValueError("Invalid preview measurement")
        return value
    timing = []
    for name in ("Quick", "Personal"):
        values = source[name]
        pair = [number(values[k], 60000) for k in ("exhaustive", "original")]
        if min(pair) == 0 or values["clips_timed"] != 16:
            raise ValueError("Incomplete timing")
        timing.append(dict(reader=name, full=pair[0], preview=pair[1]))
    positive, negative = source["repeat"], source["unrelated"]
    if positive["clips"] != 13 or negative["clips"] != 40 or any(
        r["current_exact"] != r["suggest_exact"] or r["current"] != r["suggest"]
        for r in (positive, negative)
    ):
        raise ValueError("Inconsistent suggestion replay")
    return dict(timing=timing, before=number(positive["current_found"],13),
                after=number(positive["suggest_found"],13), auto=number(positive["suggest_exact"],13),
                wrong=number(negative["offers"],40))


def publish(directory, out):
    snapshot = report(directory)
    if out.resolve() == ROOT.resolve():
        snapshot["preview"] = preview_results(out)
        private = private_language_results(directory / "frontier")
        if private:
            snapshot.setdefault("frontier", {})["privateMac"] = private
    data=json.dumps(snapshot,separators=(",",":"),allow_nan=False).replace("<",r"\u003c")
    js="window.updateTraining("+data+");"
    save(out/"training-update.js",js)
    save(out/"LipSync Training.html",TEMPLATE.read_text().replace("/*SNAPSHOT*/",js))


if __name__=="__main__":
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("directory",type=Path)
    cli.add_argument("--output",type=Path,default=ROOT)
    cli.add_argument("--follow",action="store_true")
    args=cli.parse_args()
    os.umask(0o077)
    while True:
        publish(args.directory,args.output)
        if not args.follow or (args.directory/"finish").exists():
            break
        time.sleep(5)
