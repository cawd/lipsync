"""Report an external public training job to Prime Runs, using aggregate metrics only."""
from pathlib import Path
import argparse
import json
import math
import time


def rows(path):
    if not path.is_file():
        return []
    return [json.loads(line) for line in path.read_text().splitlines()
            if line.startswith("{") and line.endswith("}")]


def main():
    import prime_runs as pr
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--team-id", required=True)
    cli.add_argument("--log", type=Path, required=True)
    cli.add_argument("--epochs", type=int, required=True)
    cli.add_argument("--name", required=True)
    cli.add_argument("--environment", choices=("magical-test/lipsync-silent","magical-test/lipsync-tal"),
                     help="Defaults to TaL for multi* logs and SoniSpeech otherwise.")
    args = cli.parse_args()
    events = rows(args.log)
    ready = next(e for e in events if e["event"] == "ready")
    steps = math.ceil(ready["clips"]/ready["batch_size"])
    config = {k: ready[k] for k in ("layers","lr","seed","clips","batch_size","train_projection",
                                     "bf16","word_risk","augment","dataset_sha256") if k in ready}
    config["epochs"] = args.epochs
    env = args.environment or ("magical-test/lipsync-tal" if args.log.stem.startswith("multi")
                               else "magical-test/lipsync-silent")
    run = pr.init(kind="train", name=args.name, team_id=args.team_id, mode="online",
                  model="Auto-AVSR visual Conformer", environments=[env],
                  config=config, on_error="raise",
                  training=pr.TrainingSpec(max_steps=steps*args.epochs,batch_size=ready["batch_size"]))
    print("Training",run.url,flush=True)
    last = 0
    try:
        for _ in range(360):
            events = rows(args.log)
            scores = {r["epoch"]:r for r in rows(args.log.with_suffix(".ctc"))}
            for e in events:
                if e["event"] != "train":
                    continue
                step = (e["epoch"]-1)*steps + e["step"]
                if step <= last:
                    continue
                if step == args.epochs*steps and not all(i in scores for i in range(args.epochs+1)):
                    break
                metrics = {"train/loss":e["mean_loss"],"train/epoch":e["epoch"],
                           "train/gradient_norm":e["gradient_norm"],"train/seconds":e["seconds"]}
                if "expected_wer" in e:
                    metrics["train/expected_wer"] = e["expected_wer"]
                if e["step"]==steps and e["epoch"] in scores:
                    r=scores[e["epoch"]]
                    metrics.update({"validation/wer":r["wer"],"validation/loss":r["teacher_forced_joint_loss"]})
                if step == args.epochs*steps:
                    # With live reporting, evaluation runs after training. Keep
                    # every checkpoint score even if its original step has passed.
                    for i, val in scores.items():
                        metrics[f"checkpoints/epoch_{i}_wer"] = val["wer"]
                        metrics[f"checkpoints/epoch_{i}_loss"] = val["teacher_forced_joint_loss"]
                    metrics["validation/best_wer"] = min(v["wer"] for i,v in scores.items() if i)
                run.log_metrics(metrics,step=step)
                last = step
            if events and events[-1]["event"]=="done" and last==args.epochs*steps:
                break
            time.sleep(3)
        else:
            raise TimeoutError("Training or validation did not finish")
    except BaseException:
        run.finish(status="failed")
        raise
    run.finish()


if __name__=="__main__":
    main()
