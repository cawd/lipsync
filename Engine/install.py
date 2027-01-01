"""Export FLARE for the Mac app's first-run setup, without PyTorch.

    install.py SOURCE FOLDER

Prints one progress fraction per line. The outputs are byte-identical to
those of `prepare.py`, and the app checks their pinned digests.
"""

import _codecs
from collections import OrderedDict
import json
from pathlib import Path
import pickle
import struct
import sys
import zipfile

from prepare import VISUAL_SHA, sha256


def report(done, total):
    print(f"{done / max(total, 1):.3f}", flush=True)


class _Metadata:
    """Plain Fairseq metadata, as in prepare.py."""

    def __setstate__(self, state):
        self.state = state


class _Tensor:
    def __init__(self, storage, offset, shape, stride, *_):
        self.storage, self.offset = storage, offset
        self.shape, self.stride = tuple(shape), tuple(stride)


DTYPES = {"FloatStorage": "<f4", "DoubleStorage": "<f8", "HalfStorage": "<f2"}
GLOBALS = {
    ("collections", "OrderedDict"): OrderedDict,
    ("_codecs", "encode"): _codecs.encode,
    ("torch._utils", "_rebuild_tensor_v2"): _Tensor,
    **{("torch", name): name for name in DTYPES},
    **{tuple(name.rsplit(".", 1)): type(name, (_Metadata,), {}) for name in (
        "fairseq.data.dictionary.Dictionary",
        "fairseq.data.encoders.sentencepiece_bpe.SentencepieceBPE",
        "sentencepiece.SentencePieceProcessor",
    )},
}


class _Unpickler(pickle.Unpickler):
    def find_class(self, module, name):
        try:
            return GLOBALS[module, name]
        except KeyError:
            raise pickle.UnpicklingError(f"Unexpected global {module}.{name}") from None

    def persistent_load(self, pid):
        kind, dtype, key, *_ = pid
        if kind != "storage" or dtype not in DTYPES:
            raise pickle.UnpicklingError("Unexpected storage")
        return DTYPES[dtype], key


def _half(archive, root, tensor):
    import numpy as np

    dtype, key = tensor.storage
    data = np.frombuffer(archive.read(f"{root}/data/{key}"), dtype=dtype)
    size = data.itemsize
    view = np.lib.stride_tricks.as_strided(
        data[tensor.offset:], tensor.shape, [s * size for s in tensor.stride], writeable=False)
    with np.errstate(over="ignore"):
        # Match torch.Tensor.half(), which rounds doubles through float32.
        return view.astype(np.float32).astype("<f2").tobytes()


def convert(source, folder, expected=VISUAL_SHA):
    source, folder = Path(source), Path(folder)
    if sha256(source) != expected:
        raise ValueError(f"Wrong SHA-256 for {source}")
    with zipfile.ZipFile(source) as archive:
        index = next(n for n in archive.namelist() if n.endswith("/data.pkl"))
        root = index.rsplit("/", 1)[0]
        with archive.open(index) as stream:
            raw = _Unpickler(stream).load()

        pieces = raw["task_state"]["target_dictionary"].state["symbols"]
        if len(pieces) != 1000 or pieces[:4] != ["<s>", "<pad>", "</s>", "<unk>"]:
            raise ValueError("Unexpected FLARE vocabulary")
        (folder / "pieces.json").write_text(json.dumps(pieces), encoding="utf-8")

        weights = {}
        for key, value in raw["model"].items():
            key = key.removeprefix("encoder.w2v_model.")
            if key in weights:
                raise ValueError(f"Conflicting tensor name: {key}")
            weights[key] = value

        # The safetensors layout: sorted names and a header padded to 8 bytes.
        names = sorted(weights)
        header = {"__metadata__": {"source_sha256": expected}}
        offset = 0
        for name in names:
            size = 2
            for dim in weights[name].shape:
                size *= dim
            header[name] = {"dtype": "F16", "shape": list(weights[name].shape),
                            "data_offsets": [offset, offset + size]}
            offset += size
        encoded = json.dumps(header, separators=(",", ":"), ensure_ascii=False).encode()
        encoded += b" " * (-len(encoded) % 8)

        with (folder / "visual.safetensors").open("wb") as out:
            out.write(struct.pack("<Q", len(encoded)) + encoded)
            for i, name in enumerate(names):
                out.write(_half(archive, root, weights[name]))
                if i % 20 == 0:
                    report(i, len(names))
    report(1, 1)


def main(argv):
    if len(argv) == 2:
        convert(*argv)
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
