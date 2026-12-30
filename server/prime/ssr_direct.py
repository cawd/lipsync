"""Source-supported SSR7000 filename diagnostic, separate from the frozen N+2 proxy.

The Hush evaluation script uses timit-N.mp4 for NLTK sxN and siN.
Its earlier order probe started at N+2 and tested offsets -3 through +4.
Use a separate output folder and index. No transcripts are required here.

    python -Bu prime/ssr_direct.py data --public-data-only prepare ssr-direct \
        --plan ssr-direct-plan.json --cache ssr-cache --max-mb 0
    python -B prime/ssr_direct.py data --public-data-only verify ssr-direct --index-sha256 PIN
    python -Bu prime/ssr_direct.py predict --public-data-only --root ssr-direct \
        --index-sha256 PIN --output ssr-direct-predictions.json
"""
from contextlib import contextmanager
from hashlib import sha256
import json
import sys

if __package__:
    from . import ssr_proxy as proxy
else:
    import ssr_proxy as proxy

FIRST = "1bc25d27e19a5305bc430800d81a31e8041b76980610dff932bc2f7d15b016c2"
PLAN = "eebe6140153f26971829594da00b06c7c4541eba93d04dd66c319ec26d41a40a"
CLIPS = "0caf149bb385f5ca0244fe53b7e91bbbd5940f0433f6888b7d27d15ca93322c3"
PROXY = "SSR7000 provisional TIMIT direct-ID proxy"
OLD_INDEX = "2f62b76ced8dd78cecbda4335a2176c6224a9a8b086f02e1ee700edebb276e1a"


def direct_plan(first):
    """Preserve every sealed ID, changing only the source member number."""
    proxy.require(sha256(first).hexdigest() == FIRST, "wrong original plan")
    rows = [dict(id=r["id"], number=r["number"]-2) for r in json.loads(first)]
    raw = proxy.encode(rows)
    proxy.require(sha256(raw).hexdigest() == PLAN, "wrong direct-ID plan")
    return raw


@contextmanager
def protocol():
    """Use the same acquisition, pixel and decode code with distinct pins and provenance."""
    old = proxy.PROXY, proxy.PLAN, proxy.CLIPS, proxy.SOURCE
    proxy.require(proxy.PLAN == FIRST, "unexpected initial protocol")
    note = proxy.SOURCE.decode().replace(proxy.PROXY, PROXY).replace(proxy.PLAN, PLAN).replace(proxy.CLIPS, CLIPS)
    note += "Direct filename rule follows Hush r6_silent_eval.items, exploratory only.\n"
    try:
        proxy.PROXY, proxy.PLAN, proxy.CLIPS, proxy.SOURCE = PROXY, PLAN, CLIPS, note.encode()
        yield
    finally:
        proxy.PROXY, proxy.PLAN, proxy.CLIPS, proxy.SOURCE = old


def main():
    mode = sys.argv.pop(1) if len(sys.argv) > 1 else ""
    if mode not in {"data", "predict", "report"}:
        raise SystemExit(__doc__)
    with protocol():
        if mode == "data":
            return proxy.main()
        if mode == "predict":
            if __package__:
                from . import ssr_decode as job
            else:
                import ssr_decode as job
        else:
            proxy.require(sys.platform == "darwin" and "score" in sys.argv and "seal" not in sys.argv,
                          "use the existing sealed key on the Mac")
            if __package__:
                from . import ssr_proxy_report as job
            else:
                import ssr_proxy_report as job
        proxy.require(job.proxy is proxy and not any(OLD_INDEX in x for x in sys.argv),
                      "do not reuse the exploratory N+2 index")
        job.main()


if __name__ == "__main__":
    main()
