#!/bin/bash
# Keep two independent model snapshots fixed across batches and restarts.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
root="$PWD/server/data/eval5k"
label=io.parkersmith.lipsync.eval5k
python="$PWD/server/.venv/bin/python"
mkdir -p "$root"
if [[ -d "$root/inputs" ]]; then source_dir="$root/inputs"; else source_dir=/tmp/ls5k; fi
case "${1:-status}" in
    start)
        if launchctl list "$label" >/dev/null 2>&1; then
            echo 'This evaluation is already registered. Check status first.'
            exit 1
        fi
        [[ -f "$source_dir/wild/manifest.json" ]] || { echo 'Prepare the video inputs first.' >&2; exit 1; }
        launchctl submit -l "$label" -o "$root/run.log" -e "$root/error.log" -- \
          /usr/bin/caffeinate -i "$python" -u "$PWD/server/eval5k.py" --source "$source_dir"
        ;;
    status)
        "$python" - <<'PY'
import json
from pathlib import Path
p=Path.home()/"Library/Application Support/LipSync/Learning/eval5k.json"
if not p.exists():
    print("No evaluation yet.")
else:
    snap=json.loads(p.read_bytes())
    print(snap["updated"],snap["state"],sum(g["clips"] for g in snap["groups"]),"/",snap["target"])
    for g in snap["groups"]:
        print(g["name"],g["clips"],"clips",g["words"],"words", "errors before and after cleanup",
              *(f"{k} {g[k]['errors']} → {g[k]['cleanErrors']}" for k in ["base","personal"]))
PY
        ;;
    stop)
        launchctl remove "$label"
        # Checkpoints already written stay on disk.
        "$python" - <<'PY'
import sys
sys.path.insert(0,"server")
import eval5k
rows=eval5k.restore()
eval5k.publish(rows,"complete" if len(rows)==eval5k.TARGET else "paused")
PY
        ;;
    verify) exec "$python" server/verify5k.py ;;
    analyze) exec "$python" server/ensemble_study.py --source "$source_dir" ;;
    *) echo 'Usage: scripts/evaluate-5k.sh start|status|stop|analyze|verify' >&2; exit 2 ;;
esac
