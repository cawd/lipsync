"""Synthetic contrast-selection and replay checks. No reader or study assets."""
from hashlib import sha256
import json

import pytest

from prime import contrast_pairs as study


@pytest.mark.parametrize(("a", "b", "shared", "left", "right"), [
    ("Take the bus home.", "Do not take the bus home!", 4, (), ("do", "not")),
    ("Meet me there at six.", "Meet me there at seven.", 4, ("six",), ("seven",)),
    ("I can't leave today.", "I can leave today.", 3, ("can't",), ("can",)),
    ("Let us leave now.", "Let us leave now, Sue.", 4, (), ("sue",)),
    ("Please call Ana after lunch.", "Please call Bob now after lunch.", 4, ("ana",), ("bob", "now")),
])
def test_one_minimal_span_preserves_both_anchors(a, b, shared, left, right):
    changes = study.spans({"b": b, "a": a})
    assert changes == {("a", "b"): (shared, left, right)}
    assert study.marker(changes["a", "b"], False) == ("six" in left)
    assert study.marker(changes["a", "b"], True) == ("can't" in left or "not" in right)


def test_filter_width_context_duplicate_and_session():
    assert not study.spans({"a": "How are you?", "b": "How are we?"})
    assert not study.spans({"a": "Same words, same words.", "b": "SAME WORDS same words!"})
    assert not study.spans({"a": "I heard you loud and clear today.",
                            "b": "I heard him speak very clearly yesterday."})
    assert not study.spans({"a": "I like this blue dress.", "b": "I like this white dress."},
                           session=lambda k: 1)


def test_color_forces_later_cues_to_query_and_rejects_odd_cycles():
    a, b, c = "train_00000", "train_00050", "train_00100"
    edges = [(a, b), (b, c)]
    side = study.color(edges, {a})
    assert [side[study.base.session(x)] for x in (a, b, c)] == [1, 0, 1]
    assert study.color(edges+[(c, a)], set()) is None
    assert study.color(edges, {a, b}) is None
    assert study.color([(a, "train_00002")], set()) is None


def test_disjoint_never_reuses_a_take_and_prioritizes_marker():
    a, b, c = "train_00000", "train_00050", "train_00100"
    options = {(a, b): (6, ("red",), ("blue",)), (b, c): (3, ("not",), ())}
    assert list(study.disjoint(options, {b})) == [(c, b, options[b, c])]
    assert list(study.disjoint(options, {b, c})) == [(a, b, options[a, b])]


def test_panel_scoring_labels_never_enter_the_manifest(tmp_path, monkeypatch):
    blind, sealed = tmp_path / "blind", tmp_path / "sealed"
    blind.mkdir()
    sealed.mkdir()
    saved = ["e"]
    refs = {"e": "Call me on Monday.", "q": "Call me on Friday.", "r": "Call me on Monday."}
    panels, records = [], []
    for i in range(4):
        folder = blind / f"{i:02}"
        targets = {"q": ("e", ["later"] if not i else ["changed"])}
        if i:
            targets["r"] = "e", ["repeat"]
        pixels = {k: bytes([i*3+j]) * (7744*5) for j, k in enumerate(saved+list(targets))}
        rows = study.write_panel(folder, saved, targets, refs, pixels, "public test")
        panels.append(rows)
        manifest = json.loads((folder/"repeat.json").read_bytes())
        assert all(not r["enrollment"] and r["phrase"] == "" and not r["beams"] for r in manifest[1:])
        for row in rows:
            name = "r" if "repeat" in row["strata"] else "q"
            assert (folder/f'{row["index"]}.gray').read_bytes() == pixels[name]
            records.append(dict(index=row["index"], beams=[row["reference"]], automatic=0,
                                manual=-1, nearest=0, legacy=-1, removing=[-1]))
    key = study.encode(panels)
    (sealed/"key.json").write_bytes(key)
    monkeypatch.setattr(study, "KEY", sha256(key).hexdigest())
    monkeypatch.setattr(study, "BLIND", study.fingerprint(tmp_path))
    counts = study.score(tmp_path, records)
    assert counts["soni_all"]["automatic_hurt"] == counts["soni_later"]["queries"] == 1
    assert counts["phone_repeat"]["automatic_hit"] == counts["phone_changed"]["automatic_wrong"] == 3
    with pytest.raises(ValueError, match="Missing query"):
        study.score(tmp_path, records[:-1])
    records[-1]["index"] = 0
    with pytest.raises(ValueError, match="misordered"):
        study.score(tmp_path, records)
    (sealed/"key.json").unlink()
    assert len(study.packets(tmp_path)) == 4
    (blind/"00/1.gray").write_bytes(b"bad")
    with pytest.raises(ValueError, match="Changed public"):
        study.packets(tmp_path)


def test_duplicate_pixels_and_false_repeat_annotations_are_rejected(tmp_path):
    refs = {"e": "This is fine.", "q": "This is mine."}
    targets = {"q": ("e", ["repeat"])}
    a, b = bytes(7744*5), bytes(7744*6)
    with pytest.raises(ValueError, match="Reused recording"):
        study.write_panel(tmp_path/"dup", ["e"], targets, refs, {"e": a, "q": a}, "")
    with pytest.raises(ValueError, match="Incorrect repeat"):
        study.write_panel(tmp_path/"wrong", ["e"], targets, refs, {"e": a, "q": b}, "")
