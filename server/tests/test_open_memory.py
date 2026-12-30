import pytest
from prime import open_memory as om
from prime.memory_gate import evidence, markers, metrics, old


def test_phone_queries_cannot_include_their_own_enrollment():
    refs={f"liptype_p{u:02}_v10_ph00_{i}":"call me" for u in (1,11) for i in (1,0,2)}
    dev=om.groups(refs,refs,"dev")
    assert list(dev)==[1] and list(om.groups(refs,refs,"test"))==[11]
    samples,held=dev[1]
    assert not set(samples)&set(held) and len(samples)==1 and len(held)==2
    assert dev==om.groups(refs,reversed(refs),"dev")


def test_withheld_correct_answer_counts_false_activations():
    library=dict(phrases=["call me","call us"],lengths=[50,50],pieces=[2,2])
    q=dict(paths=["call we"],ctc=[8.,6.,7.],peaks=5.,frames=48,similarity=[.9,.8])
    rows=evidence(library,q)
    result=metrics([(1,"call me",q["paths"],rows)],old)
    assert result["exact"]==1 and result["negative"]==1
    assert result["wrong"]==0 and result["retrieved"]==1
    assert markers("I'll be there at 5")!=markers("I won’t be there at 5")
    assert markers("pay thirty dollars")!=markers("pay thirteen dollars")
    with pytest.raises(ValueError):
        evidence(library,dict(q,similarity=[.5]))


def test_force_cost_matches_exhaustive_collapsing():
    from itertools import product
    torch=pytest.importorskip("torch")
    prob=torch.tensor([[.4,.4,.2],[.1,.1,.8],[.25,.7,.05]])
    labels=[[1],[1,1],[1,2],[2,1]]
    costs=om.force_cost(prob.log(),[torch.tensor(a) for a in labels])
    sums=[0.]*len(labels)
    for path in product(range(3),repeat=3):
        collapsed=[v for i,v in enumerate(path) if v and (not i or path[i-1]!=v)]
        if collapsed in labels:
            sums[labels.index(collapsed)]+=float(prob[range(3),path].prod())
    assert torch.allclose(costs.exp().reciprocal(),torch.tensor(sums))


def test_similarity_is_symmetric_and_flat_activations_are_rejected():
    torch=pytest.importorskip("torch")
    assert om.signature(torch.ones(25,5)) is None
    samples=[om.signature(torch.eye(24)),om.signature(torch.eye(24).flip(0))]
    matrix=om.distances(samples,samples)
    assert matrix[0][0]==pytest.approx(1,abs=1e-5)
    assert matrix[0][1]==pytest.approx(matrix[1][0]) and matrix[1][0]<.4
