import json

import pytest

import paired_uncertainty as p


def pair(key, words=10, base=3, personal=2, raw=2, group='wild'):
    return dict(id=key, group=group, words=words, hash='hidden-hash',
                base=dict(cleanErrors=base, clean='hidden-text'),
                personal=dict(cleanErrors=personal, errors=raw, beams=['hidden-text']))


def test_speaker_and_source_boundaries():
    assert p.cluster('tal', 'TaL1_day1_no_vid_sync_004_xsil') == p.cluster('tal', 'TaL1_day6_023_sil')
    assert p.cluster('tal', 'TaL80_02fe_004_sil') == p.cluster('tal', 'TaL80_02fe_007_xsil')
    assert p.cluster('tal', 'TaL80_02fe_004_sil') != p.cluster('tal', 'TaL80_03mn_004_sil')
    assert p.cluster('soni', 'test_00049') == p.cluster('soni', 'test_00000')
    assert p.cluster('soni', 'test_00050') != p.cluster('soni', 'test_00049')
    assert p.cluster('acted', '1001_DFA_ANG_XX') == p.cluster('acted', '1001_MTI_SAD_XX')
    with pytest.raises(ValueError):
        p.cluster('soni', 'train_00000')


def test_micro_wer_pairing_and_reproducibility():
    rows = [pair('clip1', words=1, base=1, personal=0, raw=1),
            pair('clip2', words=9, base=3, personal=4, raw=3)]
    output = p.report(rows, replicates=200, seed=8)
    assert output == p.report(rows, replicates=200, seed=8)
    assert output['provisional']
    assert 'hidden' not in json.dumps(output)
    change = output['overall']['base_to_personal_clean']
    assert change['beforeErrors'] == change['afterErrors'] == 4
    assert change['deltaPP'] == 0
    assert change['ci95PP'] == [-100, 11.1111]
    assert output['overall']['personal_raw_to_clean'] == change


def test_grouping_prevents_independent_resampling_of_repeats():
    rows = [pair(f'TaL80_{speaker}_{i:03d}_sil', base=b, personal=a, raw=a, group='tal')
            for speaker in ('01fi', '02fe') for i, (b, a) in enumerate(((0, 6), (6, 0)))]
    out = p.report(rows, 500)
    assert out['groups']['tal']['clusters'] == 2
    assert out['overall']['base_to_personal_clean']['ci95PP'] == [0., 0.]


def test_fixed_word_shares_and_singletons():
    rows = [pair('a', words=10), pair('b', words=30, base=4, personal=1, raw=1),
            pair('test_00001', group='soni', words=10, base=0, personal=5, raw=6)]
    out = p.report(rows, 100)
    assert out['groups']['soni']['base_to_personal_clean']['ci95PP'] is None
    assert out['overall']['base_to_personal_clean']['ci95PP'] == [2., 2.]
    assert out['overall']['personal_raw_to_clean']['deltaPP'] == -2.
    assert p.report(rows[-1:], 100)['overall']['personal_raw_to_clean']['ci95PP'] is None


def test_invalid_pairs_and_selection_mismatch(tmp_path):
    rows = [pair('one')]
    folder = tmp_path / 'inputs' / 'wild'
    folder.mkdir(parents=True)
    (folder/'manifest.json').write_text('[{"id":"one"}]')
    p.verify_inputs(rows, folder.parent)
    (tmp_path/'selection.json').write_text('{"inputs":[]}')
    with pytest.raises(ValueError):
        p.verify_inputs(rows, folder.parent)
    for invalid in ([], rows * 2, [pair('empty', words=0)], [pair('bad', personal=-1)]):
        with pytest.raises(ValueError):
            p.report(invalid, 10)
