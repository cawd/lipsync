"""Score the four fixed speech-unit continuations against the matching dev panel.

Every candidate must produce complete outputs before we read the local key.
The stock and initial clean results come from a separate prediction process.
No fitness measure from this script is a fresh test estimate.
"""
import argparse
import json
import math
import os
from pathlib import Path

if __package__:
    from . import speech_units as trial
else:
    import speech_units as trial

panel, prior, require = trial.panel, trial.prior, trial.require
MODES = ("zero", "attention")
CHECKPOINT = "e23e115d7d2b6b91d08ca0125a8f0c987300a546560f26a763db257c901ef976"
HEADS = "18dbfa0695160450eef9a01ad0487d0a2b42cb34831216186435962ae524030f"


def parse(data, name, held, recipe, heads):
    require(set(data)=={"arm","protocol","panel","sha256","eligible","seconds","trace",
                        "predictions","total_seconds"}
            and data["arm"]==name and data["panel"]==prior.PANELS["dev"]
            and data["sha256"]==heads and data["protocol"]==recipe
            and data["eligible"]==451 and 0<data["seconds"]<=data["total_seconds"]<math.inf,
            "Changed auxiliary run or population")
    trace=data["trace"]
    calibration=trace["calibration"]
    scales=calibration["scales"]
    gradients=calibration["gradients"]
    require(set(scales)==set(trial.ARMS) and scales["plain"]==0.
            and set(gradients)=={"primary",*trial.ARMS[1:]}
            and all(0 < g < math.inf for g in gradients.values())
            and all(scales[k]==float(f'{.25*gradients["primary"]/gradients[k]:.4g}')
                    for k in trial.ARMS[1:])
            and len(trace["primary_loss"])==trial.PASSES
            and all(0<=x<math.inf for x in trace["primary_loss"]), "Invalid loss or supervision dose")
    return panel.unpack(data["predictions"],held,keys=MODES)


def compare(held, refs, tables):
    groups=[r["user"] for r in held]
    counts=[len(panel.few.beam.ev.words(x)) for x in refs]
    visible={}
    for tag in MODES:
        scores, costs, comparisons={},{},{}
        for kind,output in tables.items():
            scores[kind], costs[kind]=panel.paired.metrics(refs,output[tag])
        for variant in trial.ARMS:
            for control in ("initial","plain","reversed"):
                if variant==control:
                    continue
                comparisons[f"{variant}_vs_{control}"]=panel.compare(
                    groups,counts,costs[variant],costs[control])
        visible[tag]=dict(scores=scores, comparisons=comparisons)
    # A real gain must also survive four-shot personalization and beat the
    # wrong-order control. Keep the two hypotheses independent.
    eligible={arm:all(row["scores"][arm]["errors"]<row["scores"][other]["errors"]
                      and row["scores"][arm]["exact"]>=row["scores"][other]["exact"]
                      for row in visible.values() for other in ("initial","plain","reversed"))
              for arm in trial.FAMILIES}
    return dict(**visible, passed=eligible)


def score(folder,root,checkpoint=CHECKPOINT,heads=HEADS):
    recipe=trial.recipe(checkpoint)
    rows=json.loads(prior.checked(root/"panel-dev/index.json",prior.PANELS["dev"]))
    support, held=([r for r in rows if r["role"]==tag] for tag in ("fit","check"))
    panel.people(support,held)
    tables,trace,digests={},{},{}
    def read(name):
        path=folder/name
        require(path.is_file() and not path.is_symlink() and path.stat().st_size<=8_000_000,
                "Missing or unsafe study result")
        data=path.read_bytes()
        digests[name]=prior.digest(data)
        return json.loads(data)
    original=read("base-dev.json")
    require(original["protocol"]==panel.protocol("dev",checkpoint,trial.DATA),
            "Wrong starting predictions")
    starting=panel.unpack(original["predictions"]["clean"],held)
    tables["initial"]={key:starting[key] for key in MODES}
    for arm in trial.ARMS:
        data=read(f"units-{arm}.json")
        tables[arm]=parse(data,arm,held,recipe,heads)
        trace[arm]=dict(**data["trace"],training_seconds=data["seconds"],total_seconds=data["total_seconds"])
    refs=prior.panel_references(root,"dev",held)
    require((len(held),sum(len(panel.few.beam.ev.words(x)) for x in refs))==(39,294),
            "Wrong development totals")
    return dict(recipe=recipe,heads=heads,trace=trace,digests=digests,
                **compare(held,refs,tables))


if __name__=="__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--public-data-only",required=True,action="store_true")
    cli.add_argument("--folder",type=Path,required=True)
    cli.add_argument("--root",type=Path,default=prior.OUTPUT)
    cli.add_argument("--output",type=Path,required=True)
    args=cli.parse_args()
    require(not args.output.exists() and not args.output.is_symlink(), "Use a fresh score output")
    result=score(args.folder,args.root)
    with args.output.open("xb") as f:
        f.write(prior.encode(result))
    print("Eligibility",result["passed"])
