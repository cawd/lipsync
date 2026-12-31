"""GPU public-set check using batched attention search with CTC rescoring.

This check uses full-precision GPU weights, a different search from both the
greedy screening scores and the quantized Mac reader. No reference text is
passed into the search. Use only after freezing the checkpoint and search.
"""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
from types import SimpleNamespace

import torch
from torch.nn.functional import ctc_loss
from torch.nn.utils.rnn import pad_sequence
if __package__:
    from . import evaluate as ev
else:
    import evaluate as ev


def candidates(video, encoded, valid, width, limit=72):
    """Keep completed hypotheses alongside active prefixes, with no repeat EOS cost."""
    b = len(encoded)
    device = encoded.device
    memory = encoded.repeat_interleave(width, 0)
    mask = valid.repeat_interleave(width, 0)
    scores = encoded.new_full((b,width), -torch.inf, dtype=torch.float32)
    scores[:,0] = 0
    ids = torch.full((b*width,1),video.sos,device=device,dtype=torch.long)
    finished = torch.zeros(b*width,dtype=torch.bool,device=device)
    cache = None
    offsets = torch.arange(b,device=device)[:,None]*width
    causal = torch.ones(1,limit,limit,device=device,dtype=torch.bool).tril()
    for step in range(limit):
        logp, cache = video.decoder.forward_one_step(
            ids, causal[:,:step+1,:step+1],memory,mask,cache)
        logp = logp.float()
        logp[:,video.blank] = -torch.inf
        if step==0:
            logp[:,video.eos] = -torch.inf
        logp.masked_fill_(finished[:,None],-torch.inf)
        logp[:,video.eos] = torch.where(finished,0.,logp[:,video.eos])
        vocab = logp.size(1)
        scores, positions = (scores[:,:,None]+logp.reshape(b,width,vocab)).flatten(1).topk(width,dim=1)
        parents = (positions//vocab+offsets).flatten()
        next_token = positions.flatten()%vocab
        ids = torch.cat([ids.index_select(0,parents),next_token[:,None]],dim=1)
        cache = [x.index_select(0,parents) for x in cache]
        finished = next_token.eq(video.eos)
        if step%4==3 and finished.all().item():
            break
    return ids[:,1:], scores


def read(video, features, width):
    sizes = torch.tensor([len(x) for x in features],dtype=torch.long)
    x = pad_sequence(features,batch_first=True)
    mask = (torch.arange(x.size(1),device=x.device)[None,:]<sizes.to(x.device)[:,None])[:,None,:]
    encoded = ev.ft.encode(video,x,mask)
    ids, scores = candidates(video,encoded,mask,width)
    active = ids.ne(video.eos)
    lengths = active.sum(1).cpu()
    # Marginalize all CTC alignments of each candidate on the unpadded video.
    logp = video.ctc.ctc_lo(encoded).float().log_softmax(-1).repeat_interleave(width,0)
    cost = ctc_loss(logp.transpose(0,1).contiguous(),ids[active],sizes.repeat_interleave(width),
                    lengths,blank=video.blank,reduction="none").reshape_as(scores)
    ranking = .9*scores-.1*cost
    order = ranking.argsort(descending=True,dim=1)
    paths = ids.view(len(x),width,-1)
    return (paths[torch.arange(len(x),device=x.device)[:,None],order].tolist(),
            ranking.gather(1,order).tolist())


def consensus(texts,scores,temperature):
    """Choose a beam minimizing the posterior mean edit rate to the others."""
    import math
    if not math.isfinite(scores[0]):
        return texts[0]
    weights=[math.exp((s-scores[0])/temperature) for s in scores]
    def risk(candidate):
        return sum(p*ev.word_errors(ref,candidate)/max(1,len(ev.words(ref)))
                   for p,ref in zip(weights,texts,strict=True))
    return min(texts,key=risk)


def predict(model,batches,width,temperature=None):
    results=[]
    for batch,_ in batches:
        sequences,scores=read(model.video,[x for x,_ in batch],width)
        for paths,values in zip(sequences,scores,strict=True):
            texts=[]
            for ids in paths:
                pieces = (model.tokens[i] for i in ids if 0<i<model.video.eos)
                text = "".join(pieces).replace("▁"," ").strip()
                texts.append(text)
            if temperature:
                texts.insert(0,consensus(texts,values,temperature))
            texts=list(dict.fromkeys(texts))
            results.append(texts[:3])
    return results


def summarize(batches,results):
    refs=[ref for _,batch in batches for ref in batch]
    counts=Counter()
    for text,paths in zip(refs,results,strict=True):
        costs=[ev.word_errors(text,h) for h in paths]
        counts.update(dict(clips=1,words=len(ev.words(text)),errors=costs[0],exact=int(costs[0]==0),
                           best3=min(costs),reward=max(0.,1.-costs[0]/len(ev.words(text)))))
    counts["reward"]/=len(refs)
    return dict(counts)


@torch.inference_mode()
def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",required=True,action="store_true")
    cli.add_argument("--base",type=Path,required=True)
    cli.add_argument("--checkpoint",type=Path,required=True)
    cli.add_argument("--data",type=Path,required=True)
    cli.add_argument("--width",type=int,default=6,choices=range(1,13))
    cli.add_argument("--batch-size",type=int,default=8)
    cli.add_argument("--consensus",type=float,help="Rerank by expected word error at this temperature")
    args=cli.parse_args()
    if args.consensus is not None and not 0<args.consensus<=10:
        cli.error("Use a temperature in (0,10]")
    torch.set_num_threads(2)
    os.environ["LIPSYNC_MODEL"]=str(ev.ft.public_path(args.base))
    from avsr import Recognizer
    model=Recognizer(training=True)
    model.video.to("cuda")
    args.device="cuda"
    args.limit=None
    batches,fingerprint=ev.cache_data(args,model)
    packet=torch.load(ev.ft.public_path(args.checkpoint),map_location="cpu",weights_only=True)
    with args.base.open("rb") as f:
        if (packet["base_sha256"]!=hashlib.file_digest(f,"sha256").hexdigest()
                or not packet["complete"] or fingerprint==packet["dataset_sha256"]):
            raise ValueError("Bad checkpoint or split")
    expected=ev.ft.configure(model.video,SimpleNamespace(layers=packet["layers"],
                                                        train_projection=packet["train_projection"]))
    if set(expected)!=set(packet["weights"]):
        raise ValueError("Incompatible parameters")
    for name in ("stock","trial"):
        if name=="trial":
            model.video.load_state_dict(packet["weights"],strict=False)
        results=predict(model,batches,args.width,args.consensus)
        print(json.dumps(dict(model=name,decoder="attention_ctc",width=args.width,
                              temperature=args.consensus,digest=fingerprint,**summarize(batches,results))),flush=True)


if __name__=="__main__":
    main()
