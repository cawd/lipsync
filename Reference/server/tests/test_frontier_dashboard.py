"""Only synthetic aggregate fixtures. Never touch the real learning directory."""
import json

import pytest

from prime import dashboard as d


def put(folder, name, data):
    (folder / name).write_text(json.dumps({**data, "reference": "PRIVATE", "path": "/PRIVATE"}))


def score(errors, exact, n=97, words=761):
    return dict(errors=errors, exact=exact, clips=n, words=words, text="PRIVATE")


def test_absent_and_unrelated_files_never_supply_zeroes_or_predictions(tmp_path):
    (tmp_path / "runs.txt").touch()
    path = tmp_path / "frontier"
    assert not d.frontier_results(path)
    path.mkdir()
    (path / "session-predictions.json").write_text("PRIVATE")
    (path / "usreval.log").write_text('{"event":"progress","clips":10}\n{"event":')
    assert not d.report(tmp_path)["frontier"]


def four_phrases(split):
    index, people, n, words = d.FOUR_PHRASES[split]
    size = dict(people=people, clips=n, words=words)
    protocol = dict(split=split, index_sha256=index, shots=4, updates=16, seed=42, beam=6,
                    decoder="raw", exact="first_choice", **size,
                    clean=dict(base_sha256=d.STOCK, checkpoint_sha256=d.CLEAN))
    paired = dict(delta_errors=-20, speakers_improved=people-1, speakers_hurt=0, speakers_tied=1)
    group = dict(**size, clean_vs_stock=dict(attention=paired))
    for arm, errors in [("clean",190),("stock",210)]:
        scores = {k:score(errors+i,0,n,words) for i,k in enumerate(("zero","projection","attention","other_attention"))}
        group[arm] = dict(scores=scores, by_person="PRIVATE")
    return dict(all=group, primary="all.clean.comparisons.attention_vs_projection",
                selection=False, protocol=protocol, short="PRIVATE")


def matched_sessions():
    recipe = dict(base=d.STOCK, index=d.SESSION_INDEX, continued=d.CONTINUED,
                  support=24, steps=96, seed=42, beam=6)
    design = dict(days=d.DAY_INDEX, recipe=recipe, prior=dict(checkpoint_sha256=d.CLEAN, base_sha256=d.STOCK))

    def group(n, words, delta):
        sessions = dict(sessions=26) if n==300 else dict(failures=0, by_session={f"PRIVATE{i}":{} for i in range(4)})
        return dict(clips=n, words=words, **sessions,
                    scores=dict(stock=score(words//2,1,n,words), attention=score(words//2+delta,2,n,words)),
                    comparisons=dict(attention_vs_stock=dict(delta_errors=delta)))

    return dict(selection=False, primary="attention_vs_stock", design=design,
                matched_stock=dict(sha256=d.MATCHED_STOCK, device="PRIVATE"),
                reserve=group(200,2866,-23), later=group(300,2426,32), days=dict(all=group(82,851,-14)))


def test_transfer_separates_speakers_sessions_and_unmatched_baselines(tmp_path):
    folder = tmp_path / "clean" / "confirm"
    folder.mkdir(parents=True)
    put(folder, "weighted-test-scores.json", four_phrases("test"))
    put(folder, "average-scores.json", matched_sessions())
    assert d.frontier_results(tmp_path) == {}
    for split in ("dev","test"):
        put(folder, f"base-{split}-scores.json", four_phrases(split))
    put(folder, "base-depth-scores.json", matched_sessions())
    result = d.frontier_results(tmp_path)["transfer"]
    assert "PRIVATE" not in json.dumps(result)
    assert result["test"]["clean"]["attention"] == dict(errors=192, exact=0)
    assert result["test"]["stock"]["attention"]["errors"] == 212
    assert result["test"]["clips"] == 41 and result["dev"]["clips"] == 39
    assert result["test"]["improved"] == 8
    rows = result["sessions"]
    assert [(r["name"],r["sessions"]) for r in rows] == [("SoniSpeech",4),("SoniSpeech",26),("TaL1",4)]
    assert [r["clean"]["errors"] - r["stock"]["errors"] for r in rows] == [-23,32,-14]


def test_transfer_rejects_changed_speaker_split_or_unpaired_session_results(tmp_path):
    for change in [dict(split="dev"), dict(shots=24), dict(index_sha256="PRIVATE"), dict(exact="best3")]:
        data = four_phrases("test")
        data["protocol"].update(change)
        put(tmp_path, "base-test-scores.json", data)
        with pytest.raises(ValueError):
            d.transfer_results(tmp_path)
    put(tmp_path, "base-test-scores.json", four_phrases("test"))
    for key, change in [("matched_stock",dict(sha256="PRIVATE")), ("later",dict(sessions=4)),
                        ("reserve",dict(failures=1)), ("reserve",dict(words=2426))]:
        depth = matched_sessions()
        depth[key].update(change)
        put(tmp_path, "base-depth-scores.json", depth)
        with pytest.raises(ValueError):
            d.transfer_results(tmp_path)


def correction_report(split, mode, rule):
    people, n, sparse = (4,234,61) if split == "dev" else (5,309,74)
    repeats = n if mode == "all" else sparse
    guarded = rule == "anchor"
    scores = dict(repeats=dict(queries=repeats, repeats=repeats, automatic_hit=19,
                              automatic_wrong=0 if guarded else 2, manual_hit=7, manual_wrong=2 if guarded else 0),
                  removed=dict(queries=repeats, false_matches=12))
    if repeats < n:
        scores["unsaved"] = dict(queries=n-repeats, repeats=0, automatic_hit=0, automatic_wrong=0 if guarded else 3,
                                 manual_hit=0, manual_wrong=5 if guarded else 2)
    empty = {key:dict.fromkeys(row,0) for key,row in scores.items()}
    return dict(split=split, mode=mode, binary=d.CORRECTION_RULES[rule], scores=scores,
                speakers=[dict(scores, identity="PRIVATE")] + [empty]*(people-1))


def test_correction_counts_each_query_once_excluding_removed_and_unpaired_replays(tmp_path):
    folder = tmp_path / "clean" / "confirm"
    folder.mkdir(parents=True)
    for split in ("dev","test"):
        for mode in ("quarter","all"):
            for rule in ("baseline","anchor"):
                put(folder, f"risk-{rule}-{split}-{mode}.json", correction_report(split,mode,rule))
            if mode == "quarter":
                assert split not in d.correction_results(folder)
    results = d.frontier_results(tmp_path)["corrections"]
    assert "PRIVATE" not in json.dumps(results)
    dev, test = results["dev"], results["test"]
    assert (dev["queries"],dev["sparse"]["repeats"],dev["full"]["repeats"]) == (234,61,234)
    assert (test["queries"],test["sparse"]["repeats"],test["full"]["repeats"]) == (309,74,309)
    assert dev["sparse"]["baseline"] == dict(hits=19, wrong=5, suggestions=7, wrongSuggestions=2)
    assert dev["sparse"]["anchor"] == dict(hits=19, wrong=0, suggestions=7, wrongSuggestions=7)
    assert dev["full"]["baseline"]["wrong"] == 2


def test_correction_refuses_inconsistent_counts_or_a_substituted_rule(tmp_path):
    for change in [dict(binary=d.CORRECTION_RULES["baseline"]), dict(mode="all"), dict(split="dev"),
                   dict(speakers=[]), dict(unsaved=dict(automatic_hit=1)), dict(repeats=dict(queries=75)),
                   dict(repeats=dict(manual_hit=74)), dict(repeats=dict(automatic_wrong=True))]:
        data = correction_report("test","quarter","anchor")
        for key,value in change.items():
            if key in ("repeats","unsaved"):
                data["scores"][key].update(value)
            else:
                data[key] = value
        put(tmp_path, "risk-anchor-test-quarter.json", data)
        with pytest.raises(ValueError):
            d.correction_results(tmp_path)
    data = correction_report("test","quarter","anchor")
    data["speakers"][-1]["repeats"]["automatic_hit"] = 1
    put(tmp_path, "risk-anchor-test-quarter.json", data)
    with pytest.raises(ValueError, match="Incomplete"):
        d.correction_results(tmp_path)


def test_missing_or_partial_confirmation_keeps_earlier_quick_replay(tmp_path):
    totals = dict(queries=309, words=1736, repeats=309, raw=1070, raw_exact=41, legacy=1025,
                  legacy_exact=58, legacy_hit=25, automatic=712, automatic_exact=138,
                  automatic_hit=105, automatic_wrong=0, negative=0)
    speakers = {"PRIVATE":totals, **{str(i):dict.fromkeys(totals,0) for i in range(4)}}
    put(tmp_path, "quick-phone.json", dict(reader="Quick", split="test", corpus="phone",
                                          totals=totals, by_speaker=speakers))
    old = d.frontier_results(tmp_path)
    assert set(old) == {"repeats"} and old["repeats"][0]["scores"][-1]["hits"] == 105
    root = tmp_path / "clean" / "confirm"
    root.mkdir(parents=True)
    (root / "risk-anchor-test-quarter.json").symlink_to(tmp_path / "quick-phone.json")
    put(root, "risk-baseline-test-quarter.json", correction_report("test","quarter","baseline"))
    (root / "base-test-predictions.json").write_text("PRIVATE")
    assert d.frontier_results(tmp_path) == old


def test_repeat_hit_denominator_excludes_unrelated_clips_and_speaker_data(tmp_path):
    counts = dict(queries=53, words=510, repeats=13, raw=134, raw_exact=10,
                  legacy=130, legacy_exact=12, legacy_hit=5,
                  automatic=120, automatic_exact=14, automatic_hit=7, automatic_wrong=1, negative=2)
    data = dict(reader="Quick", split="test", corpus="tal", totals=counts, by_speaker={"PRIVATE": counts.copy()})
    put(tmp_path, "quick-tal.json", data)
    result, = d.repeat_results(tmp_path)
    assert (result["repeats"], result["clips"], result["absent"], result["wrong"]) == (13, 53, 2, 1)
    assert result["scores"][-1] == dict(errors=120, exact=14, hits=7)
    assert "PRIVATE" not in json.dumps(result)
    for key, value in [("automatic_hit", 14), ("automatic_exact", 6), ("negative", 54), ("queries", 52)]:
        bad = {**counts, key: value}
        put(tmp_path, "quick-tal.json", {**data, "totals": bad, "by_speaker": {"PRIVATE": bad}})
        with pytest.raises(ValueError):
            d.repeat_results(tmp_path)
    counts["automatic"] += 1
    put(tmp_path, "quick-tal.json", data)
    with pytest.raises(ValueError):
        d.repeat_results(tmp_path)


def test_reader_does_not_substitute_joint_search_or_missing_fits(tmp_path):
    base = dict(source=d.READER19, converted="a"*64, split="dev", batch=6, width=6)
    mixed = score(435, 5)
    put(tmp_path, "second-raw.json", dict(base, scores=dict(mixed=mixed, stock=score(681, 2), original19=score(674, 1))))
    put(tmp_path, "second-fit.json", dict(base, scores=dict(mixed=mixed, stock4=score(465, 7), adapted19=score(490, 5))))
    record = dict(event="done", search="matched", primary=True, sha256=d.USR, dataset_sha256=d.DEV,
                  split="dev", beam=6, **score(646, 4))
    (tmp_path / "usreval.log").write_text("\n".join(map(json.dumps, [
        record, {**record, "primary": False, "search": "joint", "errors": 629}])))
    put(tmp_path, "usr-decision.json", dict(dev=d.DEV, recipe=dict(sha256=d.USR, beam=6, primary="matched"),
                                           scores=dict(matched=score(454, 7))))
    stock, second, usr = d.reader_results(tmp_path)["rows"]
    assert stock["mixed"] == dict(errors=435, exact=5)
    assert second["initial"]["errors"] == 674 and second["silent"]["errors"] == 490 and "mixed" not in second
    assert usr["initial"]["errors"] == 646 and usr["silent"]["exact"] == 7 and "mixed" not in usr
    put(tmp_path, "usrmixed.json", dict(dev=d.DEV, recipe=dict(model=d.USR, silent=555, quota=1000),
                                       scores=dict(matched=score(463, 6)), passed=False))
    put(tmp_path, "second-mix.json", dict(base, scores=dict(mixed=mixed, adapted19=score(493, 4))))
    rows = d.reader_results(tmp_path)["rows"]
    assert [r["mixed"]["errors"] for r in rows] == [435, 493, 463]
    assert "PRIVATE" not in json.dumps(rows)
    put(tmp_path, "second-mix.json", dict(base, converted="b"*64, scores=dict(mixed=mixed, adapted19=score(493, 4))))
    with pytest.raises(ValueError):
        d.reader_results(tmp_path)


def test_refits_keep_their_own_control_and_first_paired_seed(tmp_path):
    baseline = score(435, 5)
    control = dict(prior=baseline, control=score(440, 5), aligned=score(442, 5))
    pair = dict(prior=baseline, control=score(444, 6), midpoint=score(459, 6))
    put(tmp_path, "align-dev.json", dict(dev=d.DEV, beam=6, scores=control))
    put(tmp_path, "midpoint-dev.json", dict(dev=d.DEV, beam=6, pairs=[
        dict(scores=pair), dict(scores={**pair, "midpoint": score(400, 9)})]))
    reports = d.reader_results(tmp_path)["refits"]
    assert [(r["control"], r["trial"]) for r in reports] == [(440,442), (444,459)]
    assert "PRIVATE" not in json.dumps(reports)


def test_held_checks_are_separate_and_cannot_replace_reader_development(tmp_path):
    scores = dict(mixed=score(435, 5), stock4=score(465, 7), adapted19=score(420, 5))
    data = dict(source=d.READER19, converted="x"*64, batch=6, width=6, split="dev", scores=scores)
    put(tmp_path, "second-fit.json", data)
    tests = dict(mixed=score(560,0,101,812), adapted19=score(570,1,101,812))
    put(tmp_path, "second-fit-test.json", {**data, "split": "test", "scores": tests})
    result = d.reader_results(tmp_path)
    assert result["rows"][1]["silent"]["errors"] == 420
    assert result["test"][0]["errors"] == 570
    tests["mixed"]["clips"] = 97
    put(tmp_path, "second-fit-test.json", {**data, "split": "test", "scores": tests})
    with pytest.raises(ValueError):
        d.reader_results(tmp_path)


def test_fixed_english_labels_three_distinct_splits_and_rejects_wrong_model(tmp_path):
    for name, n, words, errors, exact in [("dev", 97, 761, 435, 5), ("test", 101, 812, 560, 0),
                                         ("phone", 867, 4877, 3390, 109)]:
        scores = {k: score(errors+i, exact, n, words) for i,k in enumerate(("prior","guarded","markers","fusion"))}
        scores["guarded"]["lost"] = min(1, exact)
        data = dict(source=d.PRIOR, lm_sha256=d.ENGLISH, dose=.3, corpus=name, scores=dict(all=scores),
                    mode="fixed diagnostic only")
        put(tmp_path, "cross-"+name+".json", data)
    results = d.language_results(tmp_path)
    assert [r["name"] for r in results] == ["TaL dev", "TaL test", "LipType"]
    assert [r["prior"]["errors"] for r in results] == [435, 560, 3390]
    assert [r["lost"] for r in results] == [1, 0, 1]
    assert "PRIVATE" not in json.dumps(results)
    for key, bad in [("lm_sha256", "x"*64), ("dose", .12), ("corpus", "dev"), ("source", "/PRIVATE")]:
        put(tmp_path, "cross-phone.json", {**data, key: bad})
        with pytest.raises(ValueError):
            d.language_results(tmp_path)


def test_sonispeech_short_subset_and_main_session_comparison(tmp_path):
    def group(n, words):
        scores = {f"{arm}_{mode}": score(words//2 + i, 2, n, words)
                  for arm in ("zero", "repeat12", "unique24") for i, mode in enumerate(("raw", "lm"))}
        return dict(clips=n, words=words, scores=scores, by_session="PRIVATE")

    protocol = dict(prior_sha256=d.PRIOR, lm_sha256=d.ENGLISH, lm_weight=.3,
                    speakers=1, beam=6, updates_per_fit=96, words_per_fit=648)
    data = dict(protocol=protocol, primary="unique24_raw_vs_repeat12_raw", all=group(200,2866), short=group(42,286))
    put(tmp_path, "session-scores.json", data)
    main, subset = d.session_results(tmp_path)
    assert main["clips"] == 200 and subset["clips"] == 42
    assert subset["repeat12"] == [dict(errors=143, exact=2), dict(errors=144, exact=2)]
    assert "PRIVATE" not in json.dumps([main, subset])
    data["short"]["scores"]["unique24_raw"]["words"] = 285
    put(tmp_path, "session-scores.json", data)
    with pytest.raises(ValueError):
        d.session_results(tmp_path)


def rest_study():
    def group(n, kept):
        return dict(n=n, text=n, retained=kept, blocked=n-kept, quiet=n-kept,
                    weak=n, frozen=0, limits="PRIVATE")

    def reader(split, model):
        test = split == "test"
        closed, tal, phone = (18,101,58) if test else (20,97,49)
        summary = dict(full=group(12,9), all_edges=group(24,5), closed=group(closed,2),
                       edges=group(24-closed,3), tal=group(tal,tal), short_phone=group(phone,phone))
        strict = None
        if test:
            summary["flagged_phone"] = group(1, int(model == "Quick"))
            strict = dict(full=group(11,8), all_edges=group(22,4), closed=group(18,2), edges=group(4,2))
        return dict(model=model, split=split, release_checked=39, summary=summary,
                    strict_first=strict, records=["PRIVATE"])

    return dict(version=1, splits={s:{m:reader(s,m) for m in ("Quick","Personal")} for s in ("dev","test")})


def test_rest_excludes_per_clip_data_and_keeps_overlapping_diagnostics_separate(tmp_path):
    put(tmp_path, "test-Quick.json", rest_study())
    assert d.frontier_results(tmp_path) == {}
    put(tmp_path, "rest-summary.json", rest_study())
    result = d.frontier_results(tmp_path)["rest"]
    test, dev = result["test"], result["dev"]
    assert test["n"]["closed"] == 18 and dev["n"]["closed"] == 20
    assert test["Quick"]["all_edges"] == 5 and test["Quick"]["strict_edges"] == 4
    assert test["Quick"]["full"] == 9 and test["checked"] == 39
    assert test["Quick"]["flagged_phone"] == 1 and test["Personal"]["flagged_phone"] == 0
    assert test["Quick"]["short_phone"] == 58 and "flagged_phone" not in dev["Quick"]
    assert "strict_edges" not in dev["Personal"]
    assert "PRIVATE" not in json.dumps(result)


def test_rest_rejects_unpaired_or_impossible_nested_counts(tmp_path):
    for change in [dict(model="Quick"), dict(split="dev"), dict(release_checked=36), dict(strict_first=None),
                   dict(summary=dict(tal=dict(text=0))), dict(summary=dict(all_edges=dict(retained=4, blocked=20, quiet=20))),
                   dict(summary=dict(short_phone=dict(quiet=True))), dict(summary=dict(full=dict(frozen=1))),
                   dict(strict_first=dict(full=dict(retained=4, blocked=7, quiet=7)))]:
        data = rest_study()
        reader = data["splits"]["test"]["Personal"]
        for key, value in change.items():
            if isinstance(value, dict):
                for group, fields in value.items():
                    reader[key][group].update(fields)
            else:
                reader[key] = value
        put(tmp_path, "rest-summary.json", data)
        with pytest.raises(ValueError):
            d.rest_results(tmp_path)


def qv_study():
    def group(clips, words, sessions, change, encoder=False):
        scores = dict(projection=score(words//2, 4, clips, words),
                      attention=score(words//2+change, 5, clips, words))
        if encoder:
            scores["encoder"] = score(words//2-2, 3, clips, words)
        return dict(clips=clips, words=words, sessions=sessions, scores=scores, comparisons="PRIVATE")

    def initial(mixed=False, days=False):
        arms = ["projection", "attention", "encoder"]
        protocol = dict(version=1, base=d.STOCK, seed=42, backbone="mixed" if mixed else "stock",
                        previous=d.PRIOR if mixed else None, support=24, steps=96, passes=4,
                        batch=1, beam=6, decoder="frozen", rank=16, attention_rank=4, lr=.00125,
                        attention_lr=.00025, encoder_lr=.000004, arms=arms, index=d.SESSION_INDEX,
                        continued=d.CONTINUED)
        result = dict(protocol=protocol, primary="all.attention_vs_projection", selection=False)
        if days:
            protocol.update(arms=["zero","repeat12"]+arms, collection="TaL1", index=d.DAY_INDEX,
                            enrollment=d.DAY_ENROLLMENT, supports=[1,2], checks=[3,4,5,6])
            return dict(result, all=group(82,851,4,-1,True))
        return dict(result, all=group(200,2866,4,-5 if mixed else -3,True),
                    extra=group(300,2426,26,-2,True))

    def repeat(seed):
        protocol = dict(version=1, source=d.STOCK, seed=seed, groups=["reserve","later","days"],
                        index=d.SESSION_INDEX, extra=d.CONTINUED, days=d.DAY_INDEX, baseline="projection",
                        arms=["projection","attention"], epochs=4, rank=16, attention_rank=4,
                        rate=.00125, attention_rate=.00025)
        reserve = group(200,2866,4,seed)
        reserve.update(by_session={f"PRIVATE{i}":i for i in range(4)}, failures=0)
        return dict(protocol=protocol, reserve=reserve, later=group(300,2426,26,-4),
                    days=dict(all=group(82,851,4,2)))

    return {"depth-stock":initial(), "depth-mixed":initial(mixed=True), "days":initial(days=True),
            "repeat":{str(s):repeat(s) for s in (77,7)}}


def test_qv_three_fixed_seeds_two_people_no_pooled_or_selected_result(tmp_path):
    folder = tmp_path / "conversation"
    folder.mkdir()
    for key, data in qv_study().items():
        put(folder, key+"-scores.json", data)
        if key != "repeat":
            assert not d.qv_results(folder)
    rows = d.frontier_results(tmp_path)["qv"]
    assert [(r["name"],r["clips"]) for r in rows] == [("SoniSpeech",200),("SoniSpeech",300),("TaL1",82)]
    assert [s["seed"] for s in rows[0]["stock"]] == [42,7,77]
    assert [s["attention"]["errors"] for s in rows[0]["stock"]] == [1430,1440,1510]
    assert rows[0]["mixed"]["attention"] == dict(errors=1428, exact=5)
    assert "mixed" not in rows[2] and "encoder" not in rows[2]["stock"][1]
    assert "PRIVATE" not in json.dumps(rows)
    put(folder, "repeat-scores.json", {"7":qv_study()["repeat"]["7"]})
    with pytest.raises(ValueError, match="Incomplete"):
        d.qv_results(folder)


def test_qv_requires_matched_training_and_cohorts(tmp_path):
    for key, change in [("depth-stock",dict(backbone="mixed")), ("depth-mixed",dict(previous=None)),
                        ("days",dict(checks=[1,2])), ("repeat",dict(seed=42)),
                        ("repeat",dict(extra="PRIVATE")), ("repeat",dict(attention_rank=16))]:
        studies = qv_study()
        target = studies[key]["7"] if key == "repeat" else studies[key]
        target["protocol"].update(change)
        for name, data in studies.items():
            put(tmp_path, name+"-scores.json", data)
        with pytest.raises(ValueError):
            d.qv_results(tmp_path)
    for change in [dict(failures=1), dict(words=2426), dict(clips=300)]:
        data = qv_study()["repeat"]
        data["77"]["reserve"].update(change)
        put(tmp_path, "repeat-scores.json", data)
        with pytest.raises(ValueError):
            d.qv_results(tmp_path)


def test_private_mac_only_in_local_snapshot_and_only_raw_totals(tmp_path, monkeypatch):
    (tmp_path / "runs.txt").touch()
    folder = tmp_path / "frontier"
    folder.mkdir()
    local, public = tmp_path / "local", tmp_path / "export"
    monkeypatch.setattr(d, "ROOT", local)
    group = dict(raw=dict(errors=38, exact=7), clips=17, words=119, clean="PRIVATE")
    result = dict(median_decoder_ms=129.39, metrics=dict(all=group, calibration="PRIVATE"))
    data = dict(reader="Quick", scores={k:result for k in ("original", "englishLight", "englishMiddle", "english")})
    put(folder, "lm-Quick.json", data)
    assert not d.report(tmp_path)["frontier"]
    for path in (local, public):
        d.publish(tmp_path, path)
        js = (path/"training-update.js").read_text()
        packet = json.loads(js.removeprefix("window.updateTraining(").removesuffix(");"))
        assert ("privateMac" in packet["frontier"]) == (path == local)
        assert "PRIVATE" not in js and "PRIVATE" not in (path/"LipSync Training.html").read_text()
        if path == local:
            assert packet["frontier"]["privateMac"][0]["scores"][0] == dict(errors=38, exact=7, ms=129)
    result["median_decoder_ms"] = "PRIVATE"
    put(folder, "lm-Quick.json", data)
    d.publish(tmp_path, public)  # An export never needs even to parse these files.
    with pytest.raises(ValueError):
        d.private_language_results(folder)


def paired_groups(arms, later=False):
    def group(n, words):
        sessions = dict(sessions=26) if later else dict(failures=0, by_session={f"PRIVATE{i}":i for i in range(4)})
        return dict(clips=n, words=words, **sessions, scores={
            arm:score(words//2+i, i, n, words) for i,arm in enumerate(arms)})

    if later:
        return dict(all=group(300, 2426), short=group(163, 1117))
    return dict(all=group(200, 2866), short=group(42, 286))


def test_conversation_keeps_single_speaker_cohorts_and_training_budgets_separate(tmp_path):
    folder = tmp_path / "conversation"
    folder.mkdir()
    protocol = dict(prior_sha256=d.PRIOR, index_sha256=d.SESSION_INDEX, original_sha256=d.SESSION_ORIGINAL,
                    plan_sha256=d.CONVERSATION_PLAN, packets=d.CONVERSATION_PACKETS,
                    beam=6, search="raw", crop="smoothed", speakers=1, updates_per_fit=96)
    arms = [r+"_"+k for r in ("prior","control","treatment") for k in ("zero","unique24")]
    original = dict(protocol=protocol, primary="short.treatment_unique24_vs_control_unique24",
                    predictions_sha256=d.CONVERSATION_PREDICTIONS, **paired_groups(arms))
    later = dict(protocol=protocol, specialist=d.SPECIALIST, cohort=d.CONVERSATION_LATER, speaker_count=1,
                 **paired_groups(arms+["specialist_zero","specialist_unique24"], later=True))
    put(folder, "short-report.json", later)
    assert set(d.frontier_results(tmp_path)) == {"conversation"}
    assert set(d.conversation_results(folder)) == {"later"}
    put(folder, "conversation-scores.json", original)
    results = d.frontier_results(tmp_path)["conversation"]
    assert [(g["clips"],g["words"]) for g in results["later"]] == [(300,2426), (163,1117)]
    assert [(g["clips"],g["words"]) for g in results["original"]] == [(200,2866), (42,286)]
    assert results["later"][1]["scores"]["specialist_zero"] == dict(errors=564, exact=6)
    assert "specialist_zero" not in results["original"][1]["scores"]
    assert results["original"][0]["scores"]["treatment_unique24"] == dict(errors=1438, exact=5)
    assert "PRIVATE" not in json.dumps(results)
    for k,v in [("speaker_count",2), ("cohort",d.CONVERSATION_TRAIN), ("specialist",d.PRIOR),
                ("protocol",dict(protocol, packets={})), ("protocol",dict(protocol, search="lm"))]:
        put(folder, "short-report.json", {**later,k:v})
        with pytest.raises(ValueError):
            d.conversation_results(folder)
    later["short"]["scores"]["specialist_unique24"]["exact"] = 8
    put(folder, "short-report.json", later)
    with pytest.raises(ValueError):
        d.conversation_results(folder)


def test_conversation_transfer_matches_only_the_same_300_model_across_tal_splits(tmp_path):
    def group(sha,n,words):
        scores = {name:score(500+i,1,n,words) for i,name in enumerate(("prior","control","treatment"))}
        return dict(dataset_sha256=sha, speakers=12, scores={**scores,"specialist":"PRIVATE"})

    recipe = dict(initial_sha256=d.PRIOR, plan_sha256=d.CONVERSATION_PLAN, conversation_sha256=d.CONVERSATION_TRAIN,
                  tal_clips=555, conversation_clips=300)
    data = dict(selection=False, decoder="attention_ctc", beam=6, packets=d.CONVERSATION_PACKETS, recipe=recipe,
                dev=group(d.DEV,97,761), test=group(d.TAL_TEST,101,812))
    put(tmp_path, "tal.json", data)
    dev, test = d.conversation_results(tmp_path)["transfer"]
    assert [dev["name"], test["name"]] == ["TaL dev","TaL test"]
    assert test["words"] == 812 and test["treatment"] == dict(errors=502,exact=1)
    assert "PRIVATE" not in json.dumps([dev,test])
    for change in [dict(selection=True), dict(test=data["dev"]), dict(packets={}),
                   dict(recipe=dict(recipe, conversation_clips=1248))]:
        put(tmp_path, "tal.json", dict(data, **change))
        with pytest.raises(ValueError):
            d.conversation_results(tmp_path)


def test_native_repeat_control_and_rejected_python_rule_are_distinct(tmp_path):
    counts = dict(queries=300, words=2426, repeats=0, automatic_hit=0, automatic_wrong=0, negative=0)
    quick = dict(reader="Quick", source=d.CONVERSATION_LATER, counts=counts, sessions=26, library=96,
                 any_omission_triggers=1)
    put(tmp_path, "quick-novel.json", quick)
    assert d.negative_results(tmp_path) == dict(quick=dict(wrong=0, omissions=1))
    libraries = {k:dict(trials=300, old=0, candidate=i, added=i) for i,k in
                 enumerate(("8","24","96","nearest_with_five"))}
    first = dict(reader=d.PRIOR, source=d.CONVERSATION_TRAIN, libraries=libraries)
    put(tmp_path, "short-negatives.json", first)
    libraries["nearest_with_five"] = dict(trials=300, old=2, candidate=12, added=10)
    later = dict(first, source=d.CONVERSATION_LATER, later_sessions=True)
    put(tmp_path, "later-negatives.json", later)
    results = d.negative_results(tmp_path)
    assert results["quick"]["wrong"] == 0
    assert [r["counts"][-1] for r in results["python"]] == [[0,3], [2,12]]
    assert "PRIVATE" not in json.dumps(results)
    for change in [dict(reader=d.PRIOR), dict(counts=dict(counts, repeats=1)),
                   dict(counts=dict(counts, automatic_wrong=1)), dict(library=6)]:
        put(tmp_path, "quick-novel.json", dict(quick, **change))
        with pytest.raises(ValueError):
            d.negative_results(tmp_path)
    put(tmp_path, "quick-novel.json", quick)
    libraries["nearest_with_five"]["added"] = 12
    put(tmp_path, "later-negatives.json", later)
    with pytest.raises(ValueError):
        d.negative_results(tmp_path)


def test_flare_checks_preserve_both_views_and_replace_the_first_pass_once(tmp_path):
    settings = dict(index_sha256=d.SESSION_INDEX, original_sha256=d.SESSION_ORIGINAL, faces_sha256=d.FACES,
                    primary="short.lips_support24_vs_prior24", extended="short.lips_conversation324_vs_auto324")
    arms = ["prior", "prior24", "lips_frozen", "lips_support24", "both_frozen", "both_support24"]
    put(tmp_path, "quick-flares.json", dict(settings, conversation_sha256=None, **paired_groups(arms)))
    original, short = d.conversation_results(tmp_path)["flare"]
    assert set(original["scores"]) == set(arms) and short["clips"] == 42
    arms += ["auto300", "auto324", "lips_conversation300", "lips_conversation324",
             "both_conversation300", "both_conversation324"]
    full = dict(settings, conversation_sha256=d.CONVERSATION_PREDICTIONS, **paired_groups(arms))
    put(tmp_path, "full-flares.json", full)
    original, short = d.conversation_results(tmp_path)["flare"]
    assert set(original["scores"]) == set(arms)
    assert short["scores"]["both_conversation324"] == dict(errors=154, exact=11)
    assert "PRIVATE" not in json.dumps([original,short])
    put(tmp_path, "full-flares.json", dict(full, conversation_sha256=None))
    with pytest.raises(ValueError):
        d.conversation_results(tmp_path)
