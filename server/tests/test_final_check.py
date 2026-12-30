"""Synthetic fixtures only. No application launches, imported clips or model weights."""
from hashlib import sha256
import json

import pytest

from prime import final_check as f


@pytest.fixture
def replay(tmp_path, monkeypatch):
    root = tmp_path / 'eval'
    root.mkdir()
    (root / 'frozen.json').write_text('{}')
    model = tmp_path / 'fake.safetensors'
    model.write_bytes(b'candidate')
    dest = tmp_path / 'scores'
    ids = {'tal': ['TaL1_day1_no_vid_sync_001_sil', 'TaL1_day2_001_sil', 'TaL80_01fi_003_xsil'],
           'soni': ['test_00000', 'test_00001', 'test_00050', 'test_00051']}
    selection, base, calls = [], [], []
    for group, keys in ids.items():
        folder = root / 'inputs' / group
        folder.mkdir(parents=True)
        manifest = []
        for key in keys:
            text = 'one two'
            file = folder / (key + '.gray')
            file.write_bytes(key.encode())
            h = f.digest(file)
            selection.append(dict(group=group, id=key, sha256=h, words=2,
                                  label=sha256(text.encode()).hexdigest()))
            base.append(dict(group=group, id=key, hash=h, words=2,
                             base=dict(errors=1, cleanErrors=0, beams=['one'])))
            manifest.append(dict(id=key, reference=text))
        (folder / 'manifest.json').write_text(json.dumps(manifest))
    (root / 'selection.json').write_text(json.dumps(dict(inputs=selection)))

    def stage(model, temp, *, app):
        assert app == tmp_path / 'dummy.app'
        return 'never launched', f.digest(model)

    def decode(_, folder, size):
        calls.append(size)
        labels = json.loads((folder / 'manifest.json').read_bytes())
        assert labels == [dict(id=str(i), reference='hidden') for i in range(size)]
        return [['0', 'unrelated cleaned output', 'one two'], ['1', 'one two']]

    monkeypatch.setattr(f, 'WORK', root)
    monkeypatch.setattr(f, 'APP', tmp_path / 'dummy.app/Contents/MacOS/LipSync')
    monkeypatch.setattr(f, 'COUNTS', {'tal': 2, 'soni': 4})
    monkeypatch.setattr(f, 'BATCH', 2)
    monkeypatch.setattr(f, 'restore', lambda: base)
    monkeypatch.setattr(f, 'freeze', lambda: 'a' * 64)
    monkeypatch.setattr(f, 'stage', stage)
    monkeypatch.setattr(f, 'decode', decode)
    return model, dest, calls


def test_raw_pairs_resume_and_report(replay):
    model, dest, calls = replay
    f.evaluate(model, dest)
    assert calls == [2, 2, 2]
    f.evaluate(model, dest)
    assert len(calls) == 3
    (dest / 'soni-0002.json').unlink()
    with pytest.raises(ValueError, match='Missing score batch'):
        f.report(dest)
    f.evaluate(model, dest)
    assert len(calls) == 4
    report = f.report(dest)
    assert json.loads((dest / 'report.json').read_bytes()) == report
    assert report['tal']['clips'] == 2
    assert report['soni']['uncertainty']['clusters'] == 2
    for score in report.values():
        assert score['stock'] == score['trial'] == score['clips'] == score['words'] / 2
        assert score['stockExact'] == 0
        assert score['trialExact'] == score['improved'] == score['hurt'] == score['clips'] / 2
    assert report['soni']['uncertainty']['ci95PP'] == [0, 0]
    assert report['tal']['uncertainty']['ci95PP'] == [-50, 50]


@pytest.mark.parametrize('problem', ['missing', 'replaced', 'duplicate', 'negative', 'float', 'extra'])
def test_exact_keys_and_values_required_before_resume_or_report(replay, problem):
    model, dest, calls = replay
    f.evaluate(model, dest)
    file = dest / 'soni-0000.json'
    data = json.loads(file.read_bytes())
    key = next(iter(data))
    if problem == 'missing':
        data.pop(key)
    if problem == 'replaced':
        data['wrong'] = data.pop(key)
    if problem == 'negative':
        data[key] = -1
    if problem == 'float':
        data[key] = 0.0
    if problem == 'extra':
        (dest / 'soni-0010.json').write_text('{}')
    payload = json.dumps(data)
    if problem == 'duplicate':
        payload = payload[:-1] + ', "' + key + '": 1}'
    file.write_text(payload)
    for attempt in [lambda: f.report(dest), lambda: f.evaluate(model, dest)]:
        with pytest.raises(ValueError, match='batch|Duplicate|Unexpected score'):
            attempt()
    assert len(calls) == 3


@pytest.mark.parametrize('problem', ['reference', 'count', 'app', 'model', 'selection', 'no_stamp'])
def test_stamp_and_frozen_references(replay, problem):
    model, dest, calls = replay
    if problem == 'count':
        selection = f.WORK / 'selection.json'
        data = json.loads(selection.read_bytes())
        data['inputs'][-1]['words'] = 12
        selection.write_text(json.dumps(data))
    else:
        f.evaluate(model, dest)
    stamp = dest / 'model.json'
    if problem == 'no_stamp':
        stamp.unlink()
    elif problem in ('app', 'selection', 'model'):
        info = json.loads(stamp.read_bytes())
        info[problem] = 'b' * 64
        stamp.write_text(json.dumps(info))
    elif problem == 'reference':
        manifest = f.WORK / 'inputs/soni/manifest.json'
        manifest.write_text(manifest.read_text().replace('one two', 'two one'))
    with pytest.raises(ValueError):
        f.evaluate(model, dest)
    with pytest.raises(ValueError):
        f.report(dest, model)
    assert len(calls) == (0 if problem == 'count' else 3)


def test_incomplete_or_unmatched_stock_rejected(replay):
    model, dest, _ = replay
    f.evaluate(model, dest)
    stock = f.restore()
    stock[-1]['base']['errors'] = 0
    with pytest.raises(ValueError, match='Stock raw'):
        f.report(dest)
    stock.pop()
    with pytest.raises(ValueError, match='stock comparison'):
        f.report(dest)
    assert not (dest / 'report.json').exists()


def test_change_direction_word_weighting_and_session_sampling():
    pairs = [('test_00000', 2, -2), ('test_00001', 8, 1), ('test_00050', 20, -5)]
    result = f.uncertainty('soni', pairs)
    assert result['deltaErrors'] == -6
    assert result['deltaPP'] == -20.
    assert result['ci95PP'] == [-25., -10.]
    assert result == f.uncertainty('soni', pairs)
