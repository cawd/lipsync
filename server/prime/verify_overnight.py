"""Read-only local integrity check for the Dec 25–26 release and research packets.

Run only on the Mac. Prints counts, never saved text, images, or training hashes.
A changed projection or source corpus calls for a new replay, never a rollback.
"""
import hashlib
import json
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory

SERVER = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SERVER))
from prime import practice
from prime.field_transfer import BASE
from prime.field_replay import QUICK, populations
from prime.repeat_replay import MODEL
from mac_learn import MODEL as STOCK
from mac_adapter import write_projection

PILOT = SERVER / "data/prime-pilot"
HOME = practice.HOME
RESOURCES = Path.home() / "Applications/LipSync.app/Contents/Resources"
CONVERSATION = "90b52db8df10ccbc54794ed98d4087fdcadc152645028e3aeb269eac8a043fea"


def match(label, actual, expected):
    if actual != expected:
        raise ValueError(f"{label} differs from the evaluated artifact")


def check(path, expected):
    if path.is_symlink():
        raise ValueError("Unexpected linked artifact")
    with path.open("rb") as f:
        match(path.name, hashlib.file_digest(f, "sha256").hexdigest(), expected)


def load(path):
    import torch
    return torch.load(path, map_location="cpu", weights_only=True, mmap=True)


def verify_conversation(folder):
    """Link the archived 300-clip challenger to its fit and both transfer reports."""
    def read(name):
        item = folder / name
        if folder.is_symlink() or item.is_symlink():
            raise ValueError("Linked public experiment")
        return json.loads(item.read_bytes())

    fit = read("fit.json")
    match("Conversation archive", fit["packets"]["treatment"], CONVERSATION)
    match("Conversation base", fit["recipe"]["base_sha256"], BASE)
    match("Conversation prior", fit["recipe"]["initial_sha256"], practice.POOLED_SHA)
    match("Conversation run", fit["recipe"]["steps"], 472)
    path = folder / "short300.pt"
    check(path, CONVERSATION)
    packet = load(path)
    match("Conversation metadata", packet["recipe"], fit["recipe"])
    match("Conversation fit", (packet["arm"], packet["updates"], packet["complete"]),
          ("treatment", 472, True))
    match("Cross-speaker evaluation", read("tal.json")["packets"], fit["packets"])
    for name in ("conversation-scores.json", "short-report.json"):
        details = read(name)["protocol"]
        check(folder / "fit.json", details["fit_sha256"])
        match("Speaker transfer", details["packets"], fit["packets"])


def public(root):
    def read(name):
        return json.loads((root / name).read_bytes())

    check(STOCK, BASE)
    check(root/"final5.pt", read("selection.json")["digest"])
    check(root/"final5.safetensors", read("final5.reader.json")["model_sha256"])
    for name, packet, selection, reader in [
        ("multi/multiview3", practice.TAL_SHA, "multi-selection.json", practice.RESEARCH_SHA),
        ("pooled/voiced4", practice.POOLED_SHA, "pooled/selected.json", practice.POOLED_READER_SHA),
    ]:
        match(name, read(selection)["sha256"], packet)
        check(root/(name+".pt"), packet)
        check(root/(name+".safetensors"), reader)
    check(root/"night/varied4.pt", read("night/transfer-selection.json")["winner"]["sha256"])
    hashes = {}
    for line in (root/"frontend/checksums.sha256").read_text().splitlines():
        digest, name = line.split()
        hashes[name] = digest
    match("Visual variants", set(hashes), {"camera.pt", "projection.pt", "pixels.pt"})
    for name, digest in hashes.items():
        check(root/"frontend"/name, digest)
        match(name, load(root/"frontend"/name)["prior"], practice.POOLED_SHA)
    for group, winner, field in [("frontend", "camera", "sha256"), ("motion", "pause", "digest")]:
        decision = read(group+"/decision.json")
        match(group, decision["winner"], winner)
        match(group, read(group+"/external.json")[group+"_sha256"], decision[field])
        packet = root/group/(winner+".pt")
        check(packet, decision[field])
        match(group, load(packet)["prior"], practice.POOLED_SHA)
    for name in ("liptype-public", "pairs-public"):
        digest, item = (root/"night"/(name+".sha256")).read_text().split()
        match("Dataset", item, name+".tar")
        check(root/"night"/item, digest)
    verify_conversation(root/"frontier/conversation")


def verify_quick(source, weight):
    """Reconstruct the export hash without writing or loading a second reader."""
    import torch
    match("Quick shape", tuple(weight.shape), (768,512))
    match("Quick precision", weight.dtype, torch.float32)
    offset = int.from_bytes(source[:8], "little") + 8
    layer = json.loads(source[8:offset])["projection.weight"]
    match("Projection", (layer["dtype"],layer["shape"]), ("F16",[768,512]))
    start, end = [offset+i for i in layer["data_offsets"]]
    replacement = weight.half().numpy().astype("<f2",copy=False).tobytes()
    match("Projection length", end-start, len(replacement))
    digest = hashlib.sha256()
    for block in (memoryview(source)[:start], replacement, memoryview(source)[end:]):
        digest.update(block)
    match("Rebuilt Quick", digest.hexdigest(), QUICK)


def personal():
    research = HOME/"Research"
    learning = HOME/"Learning"
    check(RESOURCES/"MacReader.safetensors", MODEL)
    check(research/"multiview3.safetensors", practice.RESEARCH_SHA)
    check(research/"quick-20261225/MacReader.safetensors", QUICK)
    os.environ["LIPSYNC_MODEL"] = str(STOCK)
    with TemporaryDirectory() as temp:
        fresh = Path(temp)/"projection.bin"
        write_projection(load(learning/"parker/adapter.pt"), fresh)
        expected = hashlib.sha256(fresh.read_bytes()).hexdigest()
        check(learning/"projection.bin", expected)
        check(SERVER/"data/eval5k/personal.bin", expected)
    fit, held = populations()
    train, _ = practice.read_rows(quick=True, evaluation=True)
    for name, packet, rows, parent in [
        ("quick", "quick.pt", train, practice.TAL_SHA),
        ("pooled", "quick.pt", train, practice.POOLED_SHA),
        ("field", "field.pt", fit, practice.TAL_SHA),
    ]:
        update = load(research/(name+"-20261225")/packet)
        match(name, update["base_sha256"], BASE)
        match(name, update["encoder_sha256"], parent)
        match(name, update["training_sha256"], practice.identity(rows))
        if name == "quick":
            verify_quick((research/"multiview3.safetensors").read_bytes(), update["weights"]["proj_encoder.weight"])
    return len(train),len(fit),sum(map(len,held.values()))


if __name__ == "__main__":
    import torch
    torch.set_num_threads(1)
    os.umask(0o077)
    public(PILOT)
    print("Public models, parent links and both public datasets verified.")
    print("Quick train, field train and held recording counts", personal())
    print("Installed reader, Quick reconstruction and Personal projection verified.")
