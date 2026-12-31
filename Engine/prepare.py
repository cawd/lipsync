"""Acquire pinned FLARE Large and Qwen3.5-9B weights for offline MLX inference."""

import argparse
import hashlib
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory


MODELS = Path(__file__).resolve().parent / "models"
FLARE = "Anony94/FLARE-checkpoints"
FLARE_REV = "4274a85d71186eda7ac425e13e0de27596b3265a"
VISUAL = "exp_22_2_large/finetuned/checkpoints/checkpoint_last.pt"
STAGE3 = "lipreading_exp_2_large_face_lip_s2/checkpoints/checkpoint_4_60000.pt"
VISUAL_SHA = "ceaaf364ab47cda05dddc05dc109752cede57c989d7f9481b765e29e227cbf25"
STAGE3_SHA = "412a92e1591a5365f53f3e968c83925b4a97b0cc9c8846690736b58dffe0c4c4"

# Byte-for-byte outputs of the locked CPU converter, including the source hash.
EXPORTS = {
    "visual.safetensors": "c18caee8906d7e840695e1b58e17dd5e6a4bd959323a955ea0c4020268467d98",
    "adapter.safetensors": "e163a7b5f12d6fccc029958b3a51369058beb76c8701c97ed84f9dca20c5b5a4",
    "pieces.json": "17100d51d3cd5b862a10697a4c489b40ce10f8515a8c6e0ff3c8dce95139dae2",
}

RERANKER = ("mlx-community/Qwen3.5-9B-4bit", "8b2b98c00a6b4d291155e4890773ca8f769aee53", {
    "config.json": "a96942cb6a8a1d3f1d17514d81a1925d04362a6a3233b389d13012211baaa9f8",
    "model.safetensors.index.json": "dd023913fb87cfdae27fb11dcf695117c925833796ccac3c64117d6652d8ff1e",
    "tokenizer.json": "87a7830d63fcf43bf241c3c5242e96e62dd3fdc29224ca26fed8ea333db72de4",
    "model-00001-of-00002.safetensors": "a68b87558c6ef43f74c2bd63ce7e9092ceddc3101f3def0030774bae5f42aadd",
    "model-00002-of-00002.safetensors": "b0a770bf8469c7f3f18756a0e0283f1c1174344a83e059a4e483f6af4907352d",
})

# Legacy Qwen2.5 comparison models, only installed with explicit --bits.
MLX_TOKENIZER = {
    "added_tokens.json": "58b54bbe36fc752f79a24a271ef66a0a0830054b4dfad94bde757d851968060b",
    "merges.txt": "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5",
    "special_tokens_map.json": "76862e765266b85aa9459767e33cbaf13970f327a0e88d1c65846c2ddd3a1ecd",
    "tokenizer.json": "a8506e7111b80c6d8635951a02eab0f4e1a8e4e5772da83846579e97b16f61bf",
    "tokenizer_config.json": "dced901d401aa828f313a2baec70d0ce164653285812237b5285c7efd5b9e760",
    "vocab.json": "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910",
}
QWEN = {
    4: ("mlx-community/Qwen2.5-7B-4bit", "fd815ff0a73b38d0fb29c00a57cca80fe778462c", {
        **MLX_TOKENIZER,
        "config.json": "1a6b1197aa7aa82dba3bb5bcbc181973c14dbe98a4e659977ced12b4d48ae4e7",
        "model.safetensors.index.json": "23cd562592dd96686d2e799eb02e4b578a4038b6045eaefe860d270cc060e24f",
        "model.safetensors": "7a2b362810f9ef98971aff4e2aa2c7bf3f881dec59b299e3909e72e51c5f14a9",
    }),
    8: ("mlx-community/Qwen2.5-7B-8bit", "7c80b674e40cfecdfde930919cd7bbceafa17aea", {
        **MLX_TOKENIZER,
        "config.json": "dbe634ba6e1a6ea24800d48d5cc0c563851982556600d7138165dc078ba5d5b1",
        "model.safetensors.index.json": "bda71b3489bdeb36414a523aab5bb048868e8b287e6d65b21186c0f1bbcb07e4",
        "model-00001-of-00002.safetensors": "5121936e996bd04f28b351e5f092889d31bf3acf2c7d0f5823c73c2e1e19a9b5",
        "model-00002-of-00002.safetensors": "f1d43b648a1ee91c68cf628bdb46651ac75ebf08d683b792b69e191590d553f1",
    }),
    16: ("Qwen/Qwen2.5-7B", "d149729398750b98c0af14eb82c78cfe92750796", {
        "config.json": "267ce68584c5f24c3b267d934db2de68dd21d1ca677fb78ed809eb60067f7642",
        "generation_config.json": "8c970692323e3ea0e9b8b0a4dca79388d31226e41f83c9fd6014804280ebf6e8",
        "merges.txt": "599bab54075088774b1733fde865d5bd747cbcc7a547c5bc12610e874e26f5e3",
        "model.safetensors.index.json": "624bf7c47cd12468fdc16e38a47cf4f19e0415b859a223ba3c027eed2f0e1028",
        "tokenizer.json": "c0382117ea329cdf097041132f6d735924b697924d6f6fc3945713e96ce87539",
        "tokenizer_config.json": "c91efca15ceff6e9ee9424db58a6f59cd41294e550a86cbd07e3c1fb500b34f9",
        "vocab.json": "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910",
        "model-00001-of-00004.safetensors": "b6d4b6e881d17e9235934419b1c17a8bb0f1108579404e0a468a6afdeae6e868",
        "model-00002-of-00004.safetensors": "687e8d08dc82b5f7d69322f1d8691d49b59db9039b07e7ea71010fb6434d5274",
        "model-00003-of-00004.safetensors": "32652eb23537597cca8c7a56ec85b5d5f1c7245b16269a904d57e85aa1aff30e",
        "model-00004-of-00004.safetensors": "b5a2298dddcf228129975a9a271912a9f8dc817957deecde523e3154481ec3fb",
    }),
}


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def acquire(repo, revision, filename, path, digest, *, offline):
    """Resume interrupted transfers, and publish only after verification."""
    if path.is_file():
        if sha256(path) != digest:
            raise ValueError(f"Wrong SHA-256 for {path}. Move the file aside and retry.")
        return
    if offline:
        raise FileNotFoundError(f"Missing offline model file: {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    part = path.with_name(path.name + ".part")
    if not part.is_file() or sha256(part) != digest:
        url = f"https://huggingface.co/{repo}/resolve/{revision}/{filename}"
        print(f"Fetching {repo}/{filename}", flush=True)
        subprocess.run([
            "/usr/bin/curl", "--disable", "--fail", "--location", "--proto", "=https",
            "--retry", "3", "--continue-at", "-", "--output", str(part), url,
        ], check=True)
        if sha256(part) != digest:
            raise ValueError(f"Wrong SHA-256 for {part}. Move the partial file aside and retry.")
    part.replace(path)


def prepare_qwen(bits, *, offline):
    repo, revision, files = RERANKER if bits is None else QWEN[bits]
    folder = MODELS / ("qwen35-9b" if bits is None else f"qwen{bits}")
    for shard in folder.glob("*.safetensors"):
        if shard.name not in files:
            raise ValueError(f"Unexpected weight shard in {folder}: {shard.name}")
    for name, digest in files.items():
        acquire(repo, revision, name, folder / name, digest, offline=offline)
    print(f"Verified {folder.name} at {revision}", flush=True)


class _Metadata:
    """Keep plain Fairseq metadata without importing checkpoint-defined code."""

    def __setstate__(self, state):
        self.state = state


def load_verified(path, expected):
    """Use only for the two pinned archives above, never arbitrary pickles."""
    if expected not in (VISUAL_SHA, STAGE3_SHA) or sha256(path) != expected:
        raise ValueError(f"Wrong SHA-256 for {path}")
    import torch

    names = (
        "fairseq.data.dictionary.Dictionary",
        "fairseq.data.encoders.sentencepiece_bpe.SentencepieceBPE",
        "sentencepiece.SentencePieceProcessor",
    )
    with torch.serialization.safe_globals([(_Metadata, name) for name in names]):
        return torch.load(path, weights_only=True, mmap=True, map_location="cpu")


def convert(source, destination, *, visual):
    """Keep PyTorch kernel layout. The MLX reader transposes conv weights."""
    from safetensors.torch import save_file

    digest = VISUAL_SHA if visual else STAGE3_SHA
    raw = load_verified(source, digest)
    weights = {}
    for key, value in raw["model"].items():
        if visual:
            key = key.removeprefix("encoder.w2v_model.")
        elif not key.startswith(("modality_projection.", "llm.")):
            raise ValueError(f"Unexpected Stage 3 tensor: {key}")
        if key in weights:
            raise ValueError(f"Conflicting tensor name: {key}")
        weights[key] = value.detach().half().contiguous()

    with TemporaryDirectory(dir=destination) as temp:
        folder = Path(temp)
        if visual:
            pieces = raw["task_state"]["target_dictionary"].state["symbols"]
            if len(pieces) != 1000 or pieces[:4] != ["<s>", "<pad>", "</s>", "<unk>"]:
                raise ValueError("Unexpected FLARE vocabulary")
            (folder / "pieces.json").write_text(json.dumps(pieces), encoding="utf-8")
        name = "visual.safetensors" if visual else "adapter.safetensors"
        save_file(weights, folder / name, metadata={"source_sha256": digest})
        for path in folder.iterdir():
            path.replace(destination / path.name)
    print(f"Exported {name} with {len(weights)} tensors", flush=True)


def verify_flare(*, legacy=True):
    for name, digest in EXPORTS.items():
        if not legacy and name == "adapter.safetensors":
            continue
        if sha256(MODELS / name) != digest:
            raise ValueError(f"Unexpected {name} export. Re-export using Engine/uv.lock.")
    print("Verified FLARE Large exports", flush=True)


def prepare_flare(*, offline, legacy):
    for filename, local, digest, visual in (
        (VISUAL, "large-finetuned.pt", VISUAL_SHA, True),
        (STAGE3, "large-stage3.pt", STAGE3_SHA, False),
    ):
        if not visual and not legacy:
            continue
        source = MODELS / local
        if not source.is_file():
            acquire(FLARE, FLARE_REV, filename, source, digest, offline=offline)
        convert(source, MODELS, visual=visual)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bits", "--precision", type=int, choices=sorted(QWEN),
                        help="Install a legacy Qwen2.5 comparison model instead of the live reader.")
    parser.add_argument("--offline", action="store_true",
                        help="Verify and re-export from cached sources only.")
    parser.add_argument("--check", action="store_true",
                        help="Check the installed inference files without downloading or re-exporting.")
    args = parser.parse_args()
    try:
        if not args.check:
            prepare_flare(offline=args.offline, legacy=args.bits is not None)
        verify_flare(legacy=args.bits is not None)
        prepare_qwen(args.bits, offline=args.offline or args.check)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"Model preparation failed. {exc}\n")


if __name__ == "__main__":
    main()
