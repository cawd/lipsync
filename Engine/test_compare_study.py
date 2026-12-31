import json
import numpy as np
import pytest

import compare_study
from evaluate import load_manifest, prompts, read_clip, save_clip


def test_offline_camera_comparison_storage(tmp_path):
    path = tmp_path / 'manifest.jsonl'
    prompts(path)
    # Legacy files remain readable by the offline evaluator.
    clips = [np.full((10, 88, 88), byte, np.uint8) for byte in (61, 60, 63, 62)]
    flags = np.array([1, 2, 5, 6, 1, 2, 5, 6, 0, 1], dtype=np.uint8)
    save_clip(path, load_manifest(path)[0], *clips[:2], comparison=(*clips[2:], flags))
    arrays = read_clip(tmp_path / 's01.npz', paired=True)
    for actual, expected in zip(arrays, [*clips, flags], strict=True):
        np.testing.assert_array_equal(actual, expected)
    assert len(read_clip(tmp_path / 's01.npz')) == 2
    with pytest.raises(ValueError, match="Finish"):
        compare_study.score(path, tmp_path)


def test_matching_and_exclusion(monkeypatch):
    rows = [dict(id='s1', mode='silent', reference='yes'),
            dict(id='s2', mode='silent', reference='yes'),
            dict(id='i1', mode='idle', reference='')]
    monkeypatch.setattr(compare_study, 'motion_gate', lambda image: True)
    def read(row):
        return 1, 2, 3, 4, np.array([5, 2, 0 if row['id']=='s2' else 1], dtype=np.uint8)
    result = compare_study.compare(rows, read, lambda lips, head: 'yes' if lips == 1 else 'no', lambda: None)
    assert result['mesh_all']['gated']['exact'] == 2
    assert result['mesh_paired']['gated']['exact'] == 1
    assert result['rgb_paired']['gated']['errors'] == 1
    assert result['rgb_paired']['gated']['idle_emissions'] == 1
    assert result['coverage'] == dict(frames=9, fresh_rgb=5, held_rgb=3, missing_rgb=1, depth_support=3)
    assert "yes" not in json.dumps(result)
