"""Two camera orientations per *training* step, one graph on release.

The three checks in attention_dose use two 24-shot support sets. Pair
matching views on identical frames to remove flip-choice noise. Compare to
the archived single-view control, then ask whether symmetric consistency
helps beyond two supervised orientations alone. No query-time ensembles.
"""
import argparse
from functools import partial
from hashlib import sha256
from math import log
import os
from pathlib import Path
import torch

if __package__:
    from . import attention_dose as dose
else:
    import attention_dose as dose

require = dose.require
ARMS = ("both", "consistent")


def design(seed):
    recipe = dose.design(seed)
    return dict(recipe, arms=list(ARMS), epochs=4, augmentation="paired_horizontal",
                objective="joint_mean", js_attention=1., js_ctc=1., steps=96)


def disagreement(logits):
    """Jensen-Shannon divergence averaged over frames or output positions."""
    require(logits.ndim == 3 and logits.size(0) == 2 and
            logits.size(1) > 0 and logits.size(2) > 2, "Unpaired evidence")
    a, b = logits.float().log_softmax(-1).unbind(0)
    avg = torch.logaddexp(a,b) - log(2.)
    return ((a.exp() * (a-avg) + b.exp() * (b-avg)).sum(-1) * .5).mean()


def objective(video, row, *, consistency, joint=dose.depth.ft.joint_loss):
    x, y, mirror = row
    require(x.shape == mirror.shape and x.device == mirror.device and x.ndim == 2
            and len(x) >= len(y) > 0 and x.data_ptr() != mirror.data_ptr(), "Unpaired frames")
    batch = [(x, y), (mirror, y)]
    if not consistency:
        return joint(video, batch)
    # Joint loss already materializes both distributions. Neither sequence
    # has temporal or label padding because the samples are paired.
    ctc, text = [], []
    hooks = []
    try:
        hooks.append(video.ctc.ctc_lo.register_forward_hook(lambda _m,_x,out: ctc.append(out)))
        hooks.append(video.decoder.register_forward_hook(lambda _m,_x,out: text.append(out[0])))
        main = joint(video, batch)
        require(len(ctc)==len(text)==1 and ctc[0].shape[:2]==(2,len(x))
                and text[0].shape[:2]==(2,len(y)+1), "Unexpected timing or output shape")
        return main + disagreement(text[0]) + disagreement(ctc[0])
    finally:
        for handle in hooks:
            handle.remove()


def learn(model, rows, seed):
    from personal_study import fit
    samples = dose.paired_views(model,rows)
    proposals = {}
    for name in ARMS:
        recipe = (name,.00125,False,tuple(range(12)),16)
        proposals[name] = fit(model,samples,range(24),recipe,seed=seed,epochs=4,
                              paired_objective=partial(objective,consistency=name=="consistent"))
        require(len(proposals[name])==25 and not any(m._forward_hooks for m in model.video.modules()),
                "Unrestored fit")
    return proposals


def main():
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",required=True,action="store_true")
    modes=cli.add_subparsers(dest="step",required=True)
    modes.add_parser("predict").add_argument("seed",type=int,choices=dose.SEEDS)
    local=modes.add_parser("score")
    for k in ["folder","controls","reserve","continued","second","output"]:
        local.add_argument("--"+k,type=Path,required=True)
    args=cli.parse_args()
    if args.step=="predict":
        result=dose.predict(args.seed,training=learn,arms=ARMS,protocol=design)
        target=Path(f"paired-{args.seed}.json")
    else:
        target=args.output
        result={str(seed):dose.compare(seed,args.folder,args.reserve,args.continued,args.second,
                                      arms=ARMS,protocol=design,prefix="paired",controls=args.controls)
                for seed in dose.SEEDS}
    encoded=dose.session.encode(result)
    with target.open("xb") as f:
        f.write(encoded)
    print(args.step, "verified", sha256(encoded).hexdigest(),flush=True)


if __name__=="__main__":
    main()
