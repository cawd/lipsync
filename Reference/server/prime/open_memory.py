"""Evaluate retrieval on public, silent phone video. No gradient updates.

One recording per person and phrase is a simulated, labeled correction. All
other takes are independent queries. Also test the very same motion against
a library with the correct phrase removed. The query label is only used by
the evaluator. This is a retrieval test, not unrestricted dictation.
"""
import argparse
from collections import defaultdict
import hashlib
import json
import os
from pathlib import Path

DEVELOPMENT = {1, 3, 4, 10, 12}
HOLDOUT = {2, 5, 8, 9, 11}
MANIFEST = "ed8582e5909f5654009d319e3be47723353cb42315da08bb566e6a58ac0d2744"
VALID = "5b51d5cdbe421b0eaf96ebf969e568032e6ca036da1436e7ecab4625bb8dbb13"
INVENTORY = "5989ad62a6504470b647809efa49fcaa325c09ee457649db61b6081dd65d7158"
PRIOR = "26f08f49900e0b7ed4ea247e6876a7fdcdb53ce2eaa5d6893c1e4dfc29db96ce"


def groups(refs, ids, split):
    """Deterministic take order by filename digest. The archive timestamps are ambiguous."""
    users = {"dev": DEVELOPMENT, "test": HOLDOUT}[split]
    batches = defaultdict(lambda: defaultdict(list))
    for key in sorted(ids):
        user = int(key.split("_")[1][1:])
        if user in users:
            batches[user][refs[key]].append(key)
    return {user: (sorted(rows[0] for rows in phrases.values()),
                   sorted(k for rows in phrases.values() for k in rows[1:]))
            for user, phrases in batches.items()}


def digest(path):
    if not path.is_file() or path.is_symlink():
        raise ValueError("Invalid study input")
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def phone(folder, split):
    if __package__:
        from .liptype_score import cohort
    else:
        from liptype_score import cohort
    for key, value in zip(("manifest", "valid", "inventory"), (MANIFEST, VALID, INVENTORY)):
        if digest(folder/(key+".json")) != value:
            raise ValueError("Phone data changed")
    refs, ids = cohort(folder)
    inventory = {r["id"]:r for r in json.loads((folder/"inventory.json").read_bytes()) if r["id"] in ids}
    if len(ids) != 866 or len({r["sha256"] for r in inventory.values()}) != len(ids):
        raise ValueError("Missing or duplicate phone video")
    partitions = groups(refs, ids, split)
    counts = tuple(map(sum, zip(*[(len(a),len(b)) for a,b in partitions.values()])))
    if counts != {"dev":(134,234), "test":(189,309)}[split]:
        raise ValueError("Changed split")
    return refs, inventory, partitions


def signature(x):
    """Match the Swift visual matcher, using exact fractional bin overlaps."""
    import torch
    count = x.shape[0]
    edges = torch.arange(count,device=x.device)[None,:]*24
    origin = torch.arange(24,device=x.device)[:,None]*count
    weight = (torch.minimum(edges+24,origin+count)-torch.maximum(edges,origin)).clamp(min=0)/count
    values = weight @ x.float()
    centered = values - values.mean(0)
    if centered.square().sum() <= .03 * values.square().sum():
        return None
    return torch.nn.functional.normalize(values - .5*values.mean(0),dim=1)


def distances(samples, queries):
    """Return the Mac matcher's band-limited DTW similarity for all pairs."""
    import torch
    q = torch.stack(queries)
    k = torch.stack(samples)
    cost = (1 - torch.einsum("qtd,ksd->qkts",q,k)).clamp(min=0).square()
    # Keep all operations on device, 24x24 arrays shared across every pair.
    big = cost.new_full(cost.shape[:2], torch.inf)
    prev = [torch.zeros_like(big)] + [big]*24
    for i in range(1,25):
        row = [big]*25
        for j in range(max(1,i-6),min(24,i+6)+1):
            c = cost[:,:,i-1,j-1]
            row[j] = torch.minimum(prev[j-1]+2*c,torch.minimum(prev[j],row[j-1])+c+.03)
        prev = row
    return (1-(prev[24]/48).sqrt()).cpu().tolist()


def force_cost(logp, labels):
    """CTC negative log marginal, excluding padding. No model access to query labels."""
    import torch
    inputs = logp[:,None,:].expand(-1,len(labels),-1).contiguous()
    n = torch.full((len(labels),),len(logp),dtype=torch.long)
    sizes = torch.tensor([len(t) for t in labels],dtype=torch.long)
    cost = torch.nn.functional.ctc_loss(inputs,torch.cat(labels),n,sizes,blank=0,reduction="none")
    return cost.clamp(max=1e5)


def one_person(model, folder, inventory, samples, queries, phrases):
    import torch
    from torch.nn.utils.rnn import pad_sequence
    import attention_eval as beam
    features, signatures, scores = {}, {}, {}
    labels = [model.labels(t).cuda() for t in phrases]
    rows = []
    for key in samples+queries:
        record = inventory[key]
        rows.append((record["frames"],folder/(key+".gray"),bytes.fromhex(record["sha256"]),None))
    rows.sort(key=lambda r:r[0])
    # This evaluator never passes the prompt list to beam search.
    for start in range(0,len(rows),8):
        part = rows[start:start+8]
        x = beam.ev.ft.frontend(model.video,part,"cuda")
        for (length,path,_,_),item in zip(part,x,strict=True):
            features[path.stem] = item[:length].clone()
    for keys, predicting in [(samples,False),(queries,True)]:
        keys = sorted(keys, key=lambda k:len(features[k]))
        for start in range(0,len(keys),8):
            batch=keys[start:start+8]
            items=[features[k] for k in batch]
            x = pad_sequence(items,batch_first=True)
            sizes = torch.tensor([len(v) for v in items],device=x.device)
            mask = (torch.arange(x.shape[1], device=x.device)[None,:]<sizes[:,None])[:,None,:]
            encoded=beam.ev.ft.encode(model.video,x,mask)
            if predicting:
                paths=beam.predict(model,[([(z,None) for z in items],[])],6)
                logp=model.video.ctc.ctc_lo(encoded).float().log_softmax(-1)
            for i,key in enumerate(batch):
                n = len(items[i])
                signatures[key]=signature(encoded[i,:n])
                if predicting:
                    if not paths[i] or not paths[i][0]:
                        raise ValueError("Missing top prediction")
                    tokens = model.labels(paths[i][0]).cuda()
                    costs = force_cost(logp[i,:n], [tokens]+labels)
                    peaks = -logp[i,:n].amax(-1).sum().item()
                    scores[key]=dict(paths=paths[i],tokens=len(tokens),ctc=costs.tolist(),peaks=peaks)
    def safe(key):
        sig=signatures[key]
        return torch.zeros((24,768),device="cuda") if sig is None else sig
    similarities=distances([safe(k) for k in samples],[safe(k) for k in queries]) if queries else []
    return dict(samples=samples, phrases=phrases, pieces=[len(t) for t in labels],
                lengths=[len(features[k]) for k in samples],
                queries=[dict(id=k,frames=len(features[k]),similarity=s,**scores[k])
                         for k,s in zip(queries,similarities,strict=True)])


def run(split,reader):
    import torch
    import attention_eval
    from avsr import Recognizer
    from export_tuned import BASE_SHA256,apply_updates,load_updates
    base, folder = Path("base.pth"), Path("liptype")
    if digest(base) != BASE_SHA256:
        raise ValueError("Unknown stock")
    refs, inventory, partitions = phone(folder,split)
    os.environ["LIPSYNC_MODEL"]=str(base)
    torch.set_num_threads(1)
    with torch.inference_mode():
        model=Recognizer(training=True)
        if reader=="mixed":
            prior=Path("prior.pt")
            if digest(prior)!=PRIOR:
                raise ValueError("Unexpected prior")
            apply_updates(model.video,load_updates(prior,base))
        model.video.eval().cuda()
        out={}
        for user,(samples,queries) in sorted(partitions.items()):
            out[user]=one_person(model,folder,inventory,samples,queries,[refs[k] for k in samples])
            print("finished group",user,len(queries),flush=True)
    Path(f"memory-{reader}-{split}.json").write_text(json.dumps(out,allow_nan=False,separators=(",",":")))


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--public-data-only",action="store_true",required=True)
    parser.add_argument("reader",choices=["stock","mixed"])
    parser.add_argument("split",choices=["dev","test"])
    args=parser.parse_args()
    os.umask(0o077)
    run(args.split,args.reader)
