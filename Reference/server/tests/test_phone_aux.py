"""Synthetic CPU checks. No model weights, public dictionary or clips required."""
from hashlib import sha256

import pytest

torch = pytest.importorskip("torch")
from prime import phone_aux as aux
from test_intermediate_ctc import fixture as tiny_reader


def test_verified_dictionary_primary_only_and_unknown_words(tmp_path, monkeypatch):
    for name, key, content in [
        ("LICENSE", "LICENSE_SHA256", b"mock notice"),
        ("cmudict.dict", "DICT_SHA256",
         b"wug W AH0 G # primary\nwug(2) W IH1 G\nbim B IY2 M\nwug's W AH1 G Z\n")]:
        (tmp_path / name).write_bytes(content)
        monkeypatch.setattr(aux, key, sha256(content).hexdigest())
    lex = aux.load_dictionary(tmp_path)
    assert lex.classes == 40 and len(lex.entries) == 3
    assert lex.encode("Wug, BIM.") == tuple(aux.PHONES.index(p) + 1 for p in "W AH G B IY M".split())
    assert lex.encode("Wug’s") == lex.encode("wug's")
    for text in ("", "?!", "Wug unknown", "Wug 2", "Wug & bim", "wüg", "wug-bim"):
        assert lex.encode(text) is None
    assert lex.coverage(["Wug once", "BIM!", ""]) == dict(utterances=3, covered=1, words=3, known=2)
    vis = aux.load_dictionary(tmp_path, visemes=True)
    assert vis.classes == 14 and vis.encode("bim")[0] == vis.encode("bim")[-1] == 1
    assert sorted(" ".join(aux.VISEMES).split()) == sorted(aux.PHONES)
    for name in ("LICENSE", "cmudict.dict"):
        path = tmp_path / name
        original = path.read_bytes()
        path.write_bytes(original + b" ")
        with pytest.raises(ValueError, match="Unverified"):
            aux.load_dictionary(tmp_path)
        path.write_bytes(original)


def test_ctc_matches_individual_costs_and_excludes_padding_and_unknown_rows():
    head = aux.make_head(5, width=3)
    x = torch.randn(3, 7, 3)
    x[0, 4:] = torch.nan
    x[1] = torch.nan
    x.requires_grad_()
    loss = aux.ctc_loss(head, x, [(1, 1, 3), None, (4, 2)], [4, 2, 7])
    expected = []
    for i, n, t in [(0, 4, [1, 1, 3]), (2, 7, [4, 2])]:
        logp = head(x[i, :n]).log_softmax(-1).unsqueeze(1)
        expected.append(torch.nn.functional.ctc_loss(logp, torch.tensor(t), [n], [len(t)]))
    torch.testing.assert_close(loss, torch.stack(expected).mean())
    loss.backward()
    assert torch.isfinite(head.weight.grad).all() and torch.isfinite(x.grad).all()
    assert not x.grad[1].count_nonzero() and not x.grad[0, 4:].count_nonzero()
    assert x.grad[0, :4].count_nonzero() and x.grad[2].count_nonzero()
    head.zero_grad(set_to_none=True)
    x.grad = None
    zero = aux.ctc_loss(head, x, [None] * 3, [4, 2, 7])
    assert zero == 0
    zero.backward()
    assert not head.weight.grad.count_nonzero() and not x.grad.count_nonzero()


def test_bad_lengths_blank_and_infeasible_repeats_rejected():
    assert aux.feasible((3, 3), 3) and not aux.feasible((3, 3), 2)
    assert not aux.feasible(None, 10) and not aux.feasible((), 10)
    head = aux.make_head(4, width=2)
    x = torch.randn(1, 4, 2)
    for labels, lengths in [([(1, 1)], [2]), ([(0,)], [2]), ([(4,)], [3]), ([()], [4]),
                            ([(1,)], [0]), ([(1,)], [5]), ([], [3]), ([(2,)], [])]:
        with pytest.raises(ValueError):
            aux.ctc_loss(head, x, labels, lengths)
    x[0, 0] = torch.nan
    with pytest.raises(ValueError, match="finite"):
        aux.ctc_loss(head, x, [(2,)], [2])


@pytest.mark.parametrize("block", [6, "final"])
@pytest.mark.parametrize("bf16", [True, False])
def test_same_forward_frozen_extraction_and_independent_gradient_paths(block, bf16):
    video, params, batch = tiny_reader(positions=bf16, normalize=True)
    rows = [f for f, _ in batch]
    lengths = [len(f) for f in rows]
    targets = [(2, 1), (3, 3)]
    head = aux.make_head(4, width=4)
    with torch.autocast("cpu", dtype=torch.bfloat16, enabled=bf16):
        baseline = aux.ft.joint_loss(video, batch)
        main, states = aux.joint_states(video, batch, block)
        assert all(layer.calls == 2 for layer in video.encoder.encoders)
        frozen = aux.frozen_states(video, rows, block)
        loss = aux.ctc_loss(head, frozen, targets, lengths)
    torch.testing.assert_close(main, baseline, rtol=0, atol=0)
    torch.testing.assert_close(states, frozen, rtol=0, atol=0)
    assert not frozen.requires_grad and states.requires_grad
    assert loss.dtype == torch.float32 and not frozen[1, 4:].count_nonzero()
    loss.backward()
    assert all(p.grad is None for p in params.values())
    assert head.weight.grad.count_nonzero()
    head.zero_grad(set_to_none=True)
    head.requires_grad_(False)
    aux.ctc_loss(head, states, targets, lengths).backward()
    assert head.weight.grad is None
    assert video.proj_encoder.weight.grad.count_nonzero()
    assert video.encoder.encoders[5].layer.weight.grad.count_nonzero()
    assert (video.encoder.encoders[6].layer.weight.grad is None) == (block == 6)
    assert (video.encoder.after_norm.weight.grad is None) == (block == 6)
    assert all(torch.isfinite(p.grad).all() for p in params.values() if p.grad is not None)
    with torch.no_grad():
        for i, row in enumerate(rows):
            one = aux.frozen_states(video, [row], block)
            torch.testing.assert_close(one[0], frozen[i, :len(row)].float(),
                                       rtol=.05 if bf16 else 1e-5, atol=.05 if bf16 else 1e-5)


def test_detach_and_cleanup_on_forward_failure(monkeypatch):
    video, _, batch = tiny_reader()
    main, states = aux.joint_states(video, batch, detach=True)
    assert main.requires_grad and not states.requires_grad
    with pytest.raises(ValueError, match="block"):
        aux.joint_states(video, batch, block=0)

    def broken(*_):
        raise RuntimeError("failed")

    monkeypatch.setattr(aux.ft, "joint_loss", broken)
    with pytest.raises(RuntimeError, match="failed"):
        aux.joint_states(video, batch)
    assert not any(m._forward_hooks or m._forward_pre_hooks for m in video.modules())
