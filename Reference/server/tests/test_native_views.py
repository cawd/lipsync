import pytest
import numpy as np
from prime import native_views as v


def test_frozen_probe_preserves_duration_and_noise_clips():
    data = bytes(88*88) + bytes([130])*(88*88*9)
    fixed = v.simulated_rest(data,False)
    noisy = v.simulated_rest(data,True)
    assert fixed == bytes(len(data))
    assert len(noisy) == len(data)
    assert max(noisy) < 12
    assert noisy != fixed and noisy == v.simulated_rest(data,True)


def test_count_abstentions_and_complete_utterances_separately():
    result, costs = v.assess(["hi there","go now"],[["0","",""],["1","go","go","go now"]],[20,30])
    assert costs == [2,1]
    assert result["empty"] == 1
    assert result["best3"] == 2 and result["exact_best3"] == 1
    assert result["raw"]["exact"] == 0 and result["median_ms"] == 25
    with pytest.raises(ValueError,match="paired"):
        v.assess(["one"],[],[])
