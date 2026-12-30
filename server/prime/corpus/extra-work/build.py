from pathlib import Path
import os
import runpy

# Copied to a scratch directory for each input shard.
root = Path(os.environ["LIPSYNC_REPO"]).resolve(strict=True)
script = runpy.run_path(str(root / "scripts" / "soni_scale.py"))
script["build"](Path.cwd())
Path("credit").write_text(script["CREDIT"].split("SoniSpeech_silent_eval")[0])
