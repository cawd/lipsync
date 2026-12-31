"""Test a training-only CTC signal from public pronunciation sequences.

Train one linear head per inventory on identical voiced examples. Freeze them
and compare four matched continuations on the disjoint silent set. Start each
from the clean equal-source-weight-per-example prior and keep its decoder fixed.
No public check labels are needed on the worker.
"""
import argparse
from collections import Counter
import json
import math
import os
from pathlib import Path
import random
import time
from types import SimpleNamespace

import torch
from torch.nn.utils.rnn import pad_sequence

if __package__:
    from . import clean_panel as panel, phone_aux as aux
else:
    import clean_panel as panel
    import phone_aux as aux

depth, prior, require = panel.depth, panel.prior, panel.require
ft = depth.ft
DATA = "f687cb264fa2cea4dfd9c0dc7fc53702ecb899606c562ba6e0187373aad467b5"
FAMILIES = ("phones", "visemes")
ARMS = ("plain", *FAMILIES, "reversed")
BLOCK, SEED, HEAD_PASSES = 6, 42, 8
BATCH, PASSES, LR = 6, 2, .000004


def recipe(pin):
    return dict(version=1, prior=panel.prior_spec(pin, DATA), block=BLOCK, seed=SEED,
                head_passes=HEAD_PASSES, head_batch=32, head_lr=.003, head_held_speakers=5,
                dictionary=aux.DICT_SHA256, terms=aux.LICENSE_SHA256,
                layers=12, batch=BATCH, passes=PASSES, lr=LR, grad_fraction=.25)


def vocabs():
    return {s:aux.load_dictionary(Path("pronounce"),visemes=(s=="visemes")) for s in FAMILIES}


def split_voices(rows):
    """The head-only diagnostics reserve entire speakers. The base has seen their voiced data."""
    keys = sorted({prior.user(r) for r in rows})
    require(len(keys)==57, "Unexpected speaker set")
    held = set(random.Random(SEED).sample(keys,5))
    return [i for i,r in enumerate(rows) if prior.user(r) not in held], [
            i for i,r in enumerate(rows) if prior.user(r) in held]


def grade(head, cache, targets, subset):
    """Greedy phone errors, reported only as a sanity check on the auxiliary task."""
    total = Counter()
    with torch.no_grad():
        for i in range(0,len(subset),32):
            picks = subset[i:i+32]
            table = head(pad_sequence([cache[k] for k in picks],batch_first=True).float()).argmax(-1)
            for row,k in zip(table.tolist(),picks,strict=True):
                seq = [str(x) for j,x in enumerate(row[:len(cache[k])]) if x and (j==0 or x!=row[j-1])]
                ref = [str(x) for x in targets[k]]
                # Use a plain token edit count so punctuation cleanup never touches IDs.
                total.update(clips=1, units=len(ref), predicted=len(seq),
                             edits=distance(ref,seq))
    return dict(total, error_rate=total["edits"]/total["units"])


def distance(a,b):
    row = list(range(len(b)+1))
    for i,x in enumerate(a,1):
        step=[i]
        for j,y in enumerate(b,1):
            step.append(min(step[-1]+1,row[j]+1,row[j-1]+(x!=y)))
        row=step
    return row[-1]


def targets_for(vocab, text, frames):
    seq = vocab.encode(text)
    return seq if seq and aux.feasible(seq,frames) else None


def batch(rows, folder):
    return [(r["frames"],folder/(r["id"]+".gray"),bytes.fromhex(r["sha256"]),None) for r in rows]


@torch.no_grad()
def cache_sources(model, rows, root):
    cache=[]
    for pos in range(0,len(rows),12):
        contents = batch(rows[pos:pos+12],root)
        with torch.autocast("cuda",dtype=torch.bfloat16):
            x=ft.frontend(model.video,contents,"cuda")
            states=aux.frozen_states(model.video,[t[:n] for t,(n,*_) in zip(x,contents,strict=True)],block=BLOCK)
        cache.extend([t[:n].to(torch.bfloat16).clone() for t,(n,*_) in zip(states,contents,strict=True)])
        if len(cache)%600==0 or len(cache)==len(rows):
            print("encoded",len(cache),len(rows),flush=True)
    return cache


def train_head(size, cache, targets, train, valid):
    torch.manual_seed(SEED)
    head=aux.make_head(size).cuda()
    optimizer=torch.optim.AdamW(head.parameters(),lr=.003, fused=True)
    order=train.copy()
    rng=random.Random(SEED)
    history=[]
    for epoch in range(HEAD_PASSES):
        rng.shuffle(order)
        total=0.
        for offset in range(0,len(order),32):
            picks=order[offset:offset+32]
            states=pad_sequence([cache[i] for i in picks], batch_first=True).float()
            optimizer.zero_grad(set_to_none=True)
            value=aux.ctc_loss(head,states,[targets[i] for i in picks],[len(cache[i]) for i in picks])
            value.backward()
            torch.nn.utils.clip_grad_norm_(head.parameters(), 1., error_if_nonfinite=True)
            optimizer.step()
            total+=float(value.detach())*len(picks)
        history.append(total/len(order))
        print("probe",size,epoch+1,round(history[-1],4),flush=True)
    metrics=grade(head,cache,targets,valid)
    print("held probe",size,metrics,flush=True)
    return dict(history=history, grade=metrics), {k:t.cpu() for k,t in head.state_dict().items()}


def pretrain(pin):
    plan=prior.read_plan(Path.cwd())
    sealed=set(plan["excluded_crop_hashes"])
    primary=prior.scan(Path("silent"), plan["silent"],prior.SILENT_NOTICE,sealed)
    folder=Path("prepared/auxiliary")
    voiced=prior.scan(folder,prior.approved(plan,"all"),prior.NOTICE,sealed)
    require(prior.combined(primary,voiced)==DATA, "Unverified public sources")
    lex=vocabs()
    rows=[]
    targets={name:[] for name in FAMILIES}
    for r in sorted(voiced,key=lambda r:r["frames"]):
        labels = {k:targets_for(v,r["reference"],r["frames"]) for k,v in lex.items()}
        if all(labels.values()):
            rows.append(r)
            for k in FAMILIES:
                targets[k].append(labels[k])
    train, valid = split_voices(rows)
    require(7900<=len(rows)<=8010 and min(len(train),len(valid))>=250, "Unexpected pronunciation coverage")
    print("Voiced",len(train),len(valid),flush=True)
    model=panel.load_clean(pin,DATA)
    cache=cache_sources(model, rows,folder)
    record=dict(plan=recipe(pin), clips=len(rows), train=len(train), valid=len(valid),
                roster=prior.digest(prior.encode([r["id"] for r in rows])))
    weights={}
    for name in FAMILIES:
        record[name],weights[name]=train_head(lex[name].classes,cache,targets[name],train,valid)
    with Path("unit-probes.pt").open("xb") as out:
        torch.save(dict(record=record,weights=weights),out)
    return record


def read_heads(pin, hash_value):
    from io import BytesIO
    document=torch.load(BytesIO(prior.checked(Path("unit-probes.pt"),hash_value)),
                        map_location="cpu",weights_only=True)
    record=document["record"]
    require(record["plan"]==recipe(pin) and set(document["weights"])==set(FAMILIES)
            and all(0<=record[name]["grade"]["error_rate"]<.9 for name in FAMILIES),
            "Wrong or uninformative head packet")
    heads={}
    for name,vocab in vocabs().items():
        head=aux.make_head(vocab.classes)
        head.load_state_dict(document["weights"][name],strict=True)
        require(all(torch.isfinite(p).all() for p in head.parameters()), "Invalid auxiliary head")
        heads[name]=head.eval().requires_grad_(False).cuda()
    return heads


def support_examples(model,rows,lex):
    records=[]
    for pos in range(0,len(rows),BATCH):
        group=rows[pos:pos+BATCH]
        data=batch(group,Path("silent"))
        with torch.autocast("cuda",dtype=torch.bfloat16):
            left=ft.frontend(model.video,data,"cuda")
            right=ft.frontend(model.video,data,"cuda",mirror=True,shift=True)
        for i, r in enumerate(group):
            n=r["frames"]
            ids=model.labels(r["reference"])
            require(aux.feasible(ids.tolist(),n),"Unalignable primary example")
            ys={k:targets_for(v,r["reference"],n) for k,v in lex.items()}
            if not all(ys.values()):
                ys={name:None for name in FAMILIES}
            records.append(((left[i,:n].clone(), ids.cuda(), right[i,:n].clone()),ys))
    return records


def auxiliary_loss(heads,states,ys,lengths,arm):
    key="phones" if arm=="reversed" else arm
    targets=[y[key] for y in ys]
    if arm=="reversed":
        targets=[t[::-1] if t else None for t in targets]
    return aux.ctc_loss(heads[key],states,targets,lengths)


def scale_gradients(joint,losses,projection):
    """Equalize initial gradient norms. The negative temporal control keeps every phone."""
    norms={}
    for key,loss in dict(primary=joint, **losses).items():
        grad,=torch.autograd.grad(loss,projection,retain_graph=True)
        norms[key]=float(grad.float().norm())
    require(all(x>0 and math.isfinite(x) for x in norms.values()),"Unusable first minibatch")
    factors={name:float(f'{.25*norms["primary"]/norms[name]:.4g}') for name in losses}
    factors["plain"]=0.
    return dict(gradients=norms,scales=factors)


def fit(model,heads,records,arm):
    torch.manual_seed(SEED)
    video=model.video
    parameters=ft.configure(video,SimpleNamespace(layers=list(range(12)),train_projection=True))
    opt=torch.optim.AdamW(parameters.values(),lr=LR,fused=True)
    rng,views=random.Random(SEED),random.Random(SEED+1)
    order=list(range(len(records)))
    calibration=None
    history=[]
    for epoch in range(PASSES):
        rng.shuffle(order)
        total=0.
        for i in range(0,len(order),BATCH):
            picked=[records[j] for j in order[i:i+BATCH]]
            samples=[ft.augmented_record(example,views) for example,_ in picked]
            labels=[y for _,y in picked]
            lengths=[len(x) for x,_ in samples]
            opt.zero_grad(set_to_none=True)
            with torch.autocast("cuda",dtype=torch.bfloat16):
                joint,states=aux.joint_states(video,samples,block=BLOCK)
            if calibration is None:
                costs={k:auxiliary_loss(heads,states,labels,lengths,k) for k in ARMS[1:]}
                calibration=scale_gradients(joint,costs,video.proj_encoder.weight)
                print("calibration",json.dumps(calibration),flush=True)
                del costs
            value=joint
            if arm!="plain":
                extra=auxiliary_loss(heads,states,labels,lengths,arm)
                value=value+calibration["scales"][arm]*extra
            value.backward()
            torch.nn.utils.clip_grad_norm_(parameters.values(),1.,error_if_nonfinite=True)
            opt.step()
            total+=len(picked)*float(joint.detach())
        history.append(total/len(order))
        print(arm,epoch+1,history[-1],flush=True)
    opt.zero_grad(set_to_none=True)
    video.eval().requires_grad_(False)
    return dict(calibration=calibration,primary_loss=history)


def continue_reader(arm,pin,head_pin):
    plan=prior.read_plan(Path.cwd())
    rows=prior.scan(Path("silent"),plan["silent"],prior.SILENT_NOTICE,set(plan["excluded_crop_hashes"]))
    require(len(rows)==455 and arm in ARMS, "Wrong population or arm")
    heads=read_heads(pin,head_pin)
    model=panel.load_clean(pin,DATA)
    records=support_examples(model,sorted(rows,key=lambda r:r["frames"]),vocabs())
    coverage=sum(y["phones"] is not None for _,y in records)
    require(coverage>=440,"Insufficient auxiliary coverage")
    start=time.monotonic()
    trace=fit(model,heads,records,arm)
    elapsed=round(time.monotonic()-start,3)
    # Only after the fixed terminal update may the development panel be opened.
    support,held=prior.panel(Path.cwd(),"dev")
    groups,donors=panel.people(support,held)
    proposals={k:panel.fit_one(model,v,attention_only=True) for k,v in groups.items()}
    predictions=panel.decode(model,held,proposals,donors,arms=("zero","attention"))
    panel.unpack(predictions,held,keys=("zero","attention"))
    return dict(arm=arm, protocol=recipe(pin), panel=prior.PANELS["dev"],sha256=head_pin,
                eligible=coverage,seconds=elapsed,trace=trace,predictions=predictions)


def main():
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",required=True,action="store_true")
    cli.add_argument("step",choices=("heads", *ARMS))
    cli.add_argument("--checkpoint-sha256",required=True)
    cli.add_argument("--head-sha256")
    cli.add_argument("--output",type=Path,required=True)
    args=cli.parse_args()
    require(torch.cuda.is_available() and not args.output.exists(), "Use a fresh public CUDA worker")
    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    start=time.monotonic()
    if args.step=="heads":
        result=pretrain(args.checkpoint_sha256)
    else:
        result=continue_reader(args.step,args.checkpoint_sha256,args.head_sha256)
    result["total_seconds"]=round(time.monotonic()-start,3)
    with args.output.open("xb") as f:
        f.write(prior.encode(result))
    print("completed",args.step,result["total_seconds"],flush=True)


if __name__=="__main__":
    main()
