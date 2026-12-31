import json
from types import SimpleNamespace

import pytest
import eval5k as e


def write_source(root):
    folder = root / "wild"
    folder.mkdir()
    rows = []
    for key, byte, count in [('a', 1, 25), ('duplicate', 1, 25), ('b', 2, 10), ('short', 4, 4)]:
        (folder / (key + '.gray')).write_bytes(bytes([byte]) * 7744 * count)
        rows.append(dict(id=key, reference="we are here"))
    rows.extend([dict(id="missing", reference="missing"), dict(id="../secret", reference="invalid")])
    (folder / "manifest.json").write_text(json.dumps(rows))


def test_filters_and_resumes_without_duplicate_videos(tmp_path):
    write_source(tmp_path)
    first = list(e.inputs(tmp_path, 'wild', set(), set()))
    assert [r["id"] for r in first] == ["a", "b"]
    resume = list(e.inputs(tmp_path, 'wild', {first[0]["hash"]}, {("wild","a")}))
    assert [r["id"] for r in resume] == ["b"]


def test_paired_reader_keeps_references_out_and_counts_empty_predictions(tmp_path, monkeypatch):
    write_source(tmp_path)
    rows = list(e.inputs(tmp_path, 'wild', set(), set()))
    monkeypatch.setattr(e, "WORK", tmp_path)
    monkeypatch.setattr(e, "APP", tmp_path/'wild/a.gray')
    def decode(model, folder, count):
        assert count == 2
        assert "we are here" not in (folder / "manifest.json").read_text()
        if model == "personal":
            return [["0", "We are here", "We are hear", "We are here"], ["1",""]]
        return [["0", "We are here", "We are here"], ["1", "We are", "We are"]]
    monkeypatch.setattr(e,"decode",decode)
    pair = e.measure(rows,2,e.digest(e.APP))
    assert "reference" not in pair[0]
    report = e.summarize(pair)
    assert len(report)==1 and report[0]["clips"]==2 and report[0]["words"]==6
    assert report[0]["personal"]["errors"]==4 and report[0]["personal"]["cleanErrors"]==3
    assert report[0]["personal"]["empty"]==1 and report[0]["personal"]["helped"]==1
    assert report[0]["base"]["errors"]==1
    assert "We are" not in json.dumps(report)
    with pytest.raises(RuntimeError):
        e.measure(rows,2,"wrong")


def test_no_unmatched_results_publish(tmp_path,monkeypatch):
    monkeypatch.setattr(e,"WORK",tmp_path)
    monkeypatch.setattr(e.subprocess,"run",lambda *a,**k: SimpleNamespace(stdout='["0","hi","hi"]\noriginal raw 1/1 missing 0 empty 0'))
    with pytest.raises(RuntimeError):
        e.decode('base',tmp_path,2)
    assert not e.restore()
    (tmp_path/'scores').mkdir()
    (tmp_path/'scores/00000.json').write_text('[{"hash":"same"},{"hash":"same"}]')
    with pytest.raises(ValueError):
        e.restore()


def test_language_trial_margin_and_unchanged_control():
    from eval_cleanup import trial
    data = [('a', 'will pack', ['will pack', 'will back']),
            ('b', 'buy the book', ['buy the book', 'buy a book'])]
    result = trial(data, [{'will back': 8.01}, {'buy a book': 8}],
                   {'a': 'will back', 'b': 'buy the book'})
    assert result['swaps'] == result['wins'] == 1
    assert result['losses'] == 0 and result['exact'] == 2
    assert result['after'] == 0 and result['before'] == 1


def test_fusion_is_confined_to_candidates_and_preserves_explicit_changes():
    from ensemble_study import candidates, choose
    item = dict(personal=dict(clean='We cannot invite them', beams=['We cannot invite them']),
                base=dict(beams=['We can invite them']))
    assert choose(candidates(item),1,0)=='We cannot invite them'
    item['personal']['clean'] = 'Corrected already'
    assert choose(candidates(item),1,0)=='Corrected already'


def test_completed_run_does_not_require_old_app(monkeypatch):
    monkeypatch.setattr(e, "restore", lambda: [{}]*e.TARGET)
    published = []
    monkeypatch.setattr(e, "publish", lambda rows, state, eta: published.append((state, eta)))
    e.run(SimpleNamespace())
    assert published == [("complete", 0)]


def test_verify_recalculates_both_sides():
    from verify5k import verify_row
    expected = dict(group='wild', id='one', sha256='xyz', words=3)
    reference = "How are you?"
    item = dict(group='wild', id='one', hash='xyz', words=3,
                base=e.score(reference, "", []),
                personal=e.score(reference, "how are you", ["how you", "how are you"]))
    verify_row(item, expected, reference)
    item["personal"]["cleanErrors"] += 1
    with pytest.raises(ValueError, match="Metrics mismatch"):
        verify_row(item, expected, reference)
    with pytest.raises(ValueError, match="identity"):
        verify_row(item, dict(expected, words=1), reference)
