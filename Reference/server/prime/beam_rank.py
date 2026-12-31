"""Public research. Rank only actual visual hypotheses, without prompt hints."""
import argparse
import json
import os
from pathlib import Path
import math
import torch
if __package__:
    from . import cleanup_trial as trial
else:
    import cleanup_trial as trial


def choose(texts, visual, lm, weight):
    # Visual path probabilities include length. Normalize the language prior
    # by words to avoid penalizing longer names that need more tokenizer pieces.
    if not texts or len(texts)!=len(visual) or len(lm)!=len(texts):
        raise ValueError("Inconsistent hypothesis lists")
    if not math.isfinite(weight) or weight < 0 or any(
            not math.isfinite(value) for scores in (visual, lm) for value in scores):
        raise ValueError("Invalid hypothesis scores")
    return max(range(len(texts)), key=lambda i: visual[i]+weight*lm[i])


@torch.inference_mode()
def run(cohort, width, args_weight=None):
    from transformers import AutoTokenizer,AutoModelForCausalLM
    from hashlib import file_digest
    from types import SimpleNamespace
    beam=trial.visual
    base=Path("base.pth")
    checkpoint=Path("voiced/epoch-004.pt")
    path=Path("cleanup")
    for f, expected in [(checkpoint,trial.EXPECTED),(path/"model.safetensors",trial.LM_DIGEST)]:
        with f.open("rb") as stream:
            if file_digest(stream,"sha256").hexdigest()!=expected:
                raise ValueError("Unexpected model")
    os.environ["LIPSYNC_MODEL"]=str(base)
    model=trial.Recognizer(training=True)
    trial.apply_updates(model.video,trial.load_updates(checkpoint,base))
    model.video.eval().cuda()
    tok=AutoTokenizer.from_pretrained(path,local_files_only=True,padding_side="right")
    lm=AutoModelForCausalLM.from_pretrained(path,local_files_only=True,torch_dtype=torch.bfloat16,
                                            use_safetensors=True).eval().cuda()
    args=SimpleNamespace(device="cuda",data=Path(cohort),batch_size=6,limit=None)
    batches,fingerprint=beam.ev.cache_data(args,model)
    if fingerprint!={"dev":trial.SPLIT,"test":"6d1d9fbea187fc454ec7580862337a984485d0828e6571f0ba434b08dbd2b4eb"}[cohort]:
        raise ValueError("Wrong split")
    refs=[ref for _,labels in batches for ref in labels]
    options=[0.0,0.3,1.,2.] if cohort=="dev" else [0.,args_weight]
    results={w:[] for w in options}
    groups=[]
    for batch,_ in batches:
        sequences,scores=beam.read(model.video,[x for x,_ in batch],width)
        for paths,values in zip(sequences,scores,strict=True):
            unique={}
            for seq,val in zip(paths,values,strict=True):
                pieces=(model.tokens[t] for t in seq if 0<t<model.video.eos)
                text="".join(pieces).replace("▁"," ").strip()
                unique.setdefault(text,val if math.isfinite(val) else -1e9)
            texts=list(unique)
            groups.append(texts)
            inputs=tok([tok.eos_token+t.capitalize()+"." for t in texts],padding=True,return_tensors="pt",
                       add_special_tokens=False).to("cuda")
            logits=lm(**inputs,use_cache=False).logits[:,:-1,:]
            targets=inputs.input_ids[:,1:]
            nll=torch.nn.functional.cross_entropy(logits.float().transpose(1,2),targets,reduction="none")
            sums=(nll*inputs.attention_mask[:,1:]).sum(1).tolist()
            language=[-s/max(1,len(beam.ev.words(t))) for t,s in zip(texts,sums,strict=True)]
            for weight in options:
                j=choose(texts,list(unique.values()),language,weight)
                results[weight].append(texts[j])
    for weight,final in results.items():
        print(json.dumps(dict(width=width,split=cohort,weight=weight,
                              **trial.assess(refs,groups,final))),flush=True)


if __name__=="__main__":
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--public-data-only",action="store_true",required=True)
    ap.add_argument("--width",type=int,choices=[6,40],required=True)
    ap.add_argument("--test-weight",type=float,choices=[0.,0.3,1.,2.])
    args=ap.parse_args()
    torch.set_num_threads(1)
    run("test" if args.test_weight is not None else "dev", args.width, args.test_weight)
