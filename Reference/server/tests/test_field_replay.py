import json
import numpy as np
import pytest

pytest.importorskip("torch")
from prime.field_replay import midpoint


def model(value):
    data = np.full((768, 512), value, dtype="<f2").tobytes()
    header = json.dumps({"projection.weight": dict(dtype="F16", shape=[768,512],
                                                    data_offsets=[1,1+len(data)])}).encode()
    return len(header).to_bytes(8, "little")+header+b"!"+data+b"foo"


def test_midpoint_only_changes_first_projection():
    assert midpoint(model(1.), model(-2.)) == model(-.5)
    with pytest.raises(ValueError):
        midpoint(model(1.), model(-2.)[:-1]+b"!")
    with pytest.raises(ValueError):
        midpoint(model(1.), model(float("nan")))
