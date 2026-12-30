import json

import pytest

from samples import FRAME_BYTES
from silent_study import training_set


def cohort(path, key, text, value):
    path.mkdir()
    (path / 'manifest.json').write_text(json.dumps([dict(id=key, reference=text)]))
    (path / (key + '.gray')).write_bytes(bytes([value]) * FRAME_BYTES * 5)
    return path


@pytest.mark.parametrize('key,text,value', [('test_5', 'New', 1), ('train_2', 'New', 2),
                                            ('train_4', '  héLLo!', 1)])
def test_leakage(tmp_path, key, text, value):
    source = cohort(tmp_path/'train', key, text, value)
    test = cohort(tmp_path/'test', 'test_1', 'Hello', 2)
    with pytest.raises(ValueError):
        training_set(source, test)


def test_training_partition_only(tmp_path):
    source = cohort(tmp_path/'train', 'train_4', 'New', 1)
    test = cohort(tmp_path/'test', 'test_1', 'Hello', 2)
    assert training_set(source, test) == [('New', bytes([1]) * FRAME_BYTES * 5)]
