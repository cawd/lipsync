"""Synthetic public-memory fixtures only. No model or study data required."""
from hashlib import sha256
import json

import pytest

from prime import change_pairs as pairs


@pytest.mark.parametrize(("saved", "query", "expected"), [
    ("Send this file to Ada.", "Send this file to Ivy.", "replace"),
    ("Yes, I can come today, Eli.", "Yes, I can come today.", "single"),
    ("I can still come today.", "I can't still come today.", "replace"),
    ("I will send it tomorrow.", "I will not send it tomorrow.", "single"),
    ("I will send it tomorrow.", "If requested I will send it tomorrow.", "longer"),
    ("Please send it soon.", "Please send it now.", None),
    ("Please send it soon, thanks.", "Please send it soon-", None),
    ("Please send it soon, thanks.", "Please take it home, thanks.", None),
])
def test_one_change_anywhere_with_four_unchanged_words(saved, query, expected):
    observed = pairs.changes({"b": saved, "a": query})
    assert observed == ({("a", "b"): expected} if expected else {})


def fixture():
    plan = (("train_00000", "test_00000", "name"), ("train_00050", "test_00050", "longer"))
    refs = {"train_00000": "Send the invoice to Ada.", "test_00000": "Send the invoice to Ivy.",
            "train_00050": "I can arrive after lunch.", "test_00050": "If needed I can arrive after lunch."}
    # Force the two queries to sort in the opposite order to their enrollments.
    pixels = {k: bytes([i]) * (7744 * 5) for i, k in zip([0, 3, 2, 1], refs, strict=True)}
    return plan, refs, pixels


def test_overlap_and_reserved_input_rejected():
    plan, refs, pixels = fixture()
    pairs.checked_plan(plan, refs, pixels)
    with pytest.raises(ValueError, match="Pixel overlap"):
        pairs.checked_plan(plan, refs, dict(pixels, test_00000=pixels["train_00000"]))
    with pytest.raises(ValueError, match="Reused"):
        pairs.checked_plan(plan + plan[:1], refs, pixels)
    with pytest.raises(ValueError, match="Normalized"):
        pairs.checked_plan(plan, dict(refs, test_00000=refs["train_00000"].upper()), pixels)
    with pytest.raises(ValueError, match="Session"):
        pairs.checked_plan((("train_00000", "train_00001", "name"),),
                           refs, {"train_00000": b"1", "train_00001": b"2"})
    with pytest.raises(ValueError, match="Outside historical"):
        pairs.session("test_00800")


def test_numbered_and_saturated_packets_separate_answers_and_reject_alterations(tmp_path, monkeypatch):
    plan, refs, pixels = fixture()
    root = tmp_path / "packet"
    pairs.write_packet(root, plan, refs, pixels)
    blind = root / "blind"
    key_path = root / "sealed/key.json"
    key = json.loads(key_path.read_bytes())
    assert [answer["counterpart"] for answer in key] == [1, 0]
    monkeypatch.setattr(pairs, "PLAN", plan)
    monkeypatch.setattr(pairs, "KEY", sha256(key_path.read_bytes()).hexdigest())
    monkeypatch.setattr(pairs, "BLIND", pairs.digest(bytes.fromhex(pairs.fingerprint(d))
                                                    for d in sorted(blind.iterdir())))
    assert pairs.verify(root) == key
    labels = {refs[a] for a, _, _ in plan}
    for sat in (False, True):
        records = []
        for folder, n, q in pairs.packets(root, saturated=sat):
            meta = json.loads((folder / "repeat.json").read_bytes())
            assert n == q == (2 if sat else 1)
            assert [r["index"] for r in meta] == list(range(2*n))
            assert all(r["enrollment"] and r["phrase"] in labels for r in meta[:n])
            for i in range(n, n+q):
                assert meta[i] == dict(index=i, beams=[], enrollment=False, phrase="")
                answer = key[len(records)]
                assert (folder / f"{i}.gray").read_bytes() == pixels[answer["query_id"]]
                saved = answer["counterpart"] if sat else 0
                assert meta[saved]["phrase"] == refs[answer["saved_id"]]
                records.append(dict(index=i, beams=[answer["reference"]], nearest=saved, automatic=saved,
                                    legacy=-1, manual=-1, removing=[-1]*n))
        stats = pairs.score(root, records, saturated=sat)
        assert stats["all"]["automatic_wrong"] == stats["all"]["automatic_hurt"] == 2
        assert stats["all"]["nearest_pair"] == 2 and stats["all"]["manual_wrong"] == 0
        assert stats["single"]["queries"] == stats["longer"]["queries"] == 1
        records[0]["index"] = 0
        with pytest.raises(ValueError, match="misindexed"):
            pairs.score(root, records, saturated=sat)
    key_path.write_bytes(b"[]")
    assert len(pairs.packets(root)) == 2
    with pytest.raises(ValueError, match="scoring key"):
        pairs.verify(root)
    (blind / "00/1.gray").write_bytes(b"modified")
    with pytest.raises(ValueError, match="Changed blind"):
        pairs.packets(root, saturated=True)
