"""Inference on the raw phone crops using mpc001/auto_avsr's ESPnet modules."""

import hashlib
import os
from pathlib import Path
import re
import sys

import sentencepiece
import torch
from torch import nn
from torch.nn import functional as F

from samples import speaker_dir

ROOT = Path(os.environ.get("AUTO_AVSR_ROOT", Path(__file__).parent / "vendor/auto_avsr")).resolve()
if not (ROOT / "espnet/nets").is_dir():
    raise RuntimeError("Clone mpc001/auto_avsr into server/vendor/auto_avsr or set AUTO_AVSR_ROOT.")
# Keep LipSync's own train.py ahead of the upstream script with the same name.
sys.path.append(str(ROOT))
from espnet.nets.batch_beam_search import BatchBeamSearch
from espnet.nets.pytorch_backend.e2e_asr_conformer import E2E


class ProjectionAdapter(nn.Module):
    """LoRA update for the frozen visual frontend-to-conformer projection."""

    def __init__(self, projection: nn.Linear, rank: int = 8):
        super().__init__()
        self.down = nn.Linear(projection.in_features, rank, bias=False)
        self.up = nn.Linear(rank, projection.out_features, bias=False)
        nn.init.zeros_(self.up.weight)

    def forward(self, x):
        return self.up(self.down(x))


def load_model(path, size, modality):
    model = E2E(size, modality)
    model.load_state_dict(torch.load(path, map_location="cpu", weights_only=True))
    return model.eval().requires_grad_(False)


class Recognizer:
    def __init__(self, *, training=False):
        spm = ROOT / "spm/unigram"
        self.tokenizer = sentencepiece.SentencePieceProcessor(model_file=str(spm / "unigram5000.model"))
        lines = (spm / "unigram5000_units.txt").read_text().splitlines()
        self.tokens = ["<blank>", *(line.split()[0] for line in lines), "<eos>"]
        self.ids = {word: i for i, word in enumerate(self.tokens)}
        size = len(self.tokens)
        self.video = load_model(os.environ["LIPSYNC_MODEL"], size, "video")
        # A speaker adapter trained against another projection can't safely be reused.
        self.base_id = hashlib.sha256(self.video.proj_encoder.weight.numpy().tobytes()).hexdigest()
        self.beam = BatchBeamSearch(
            beam_size=6, vocab_size=size, scorers=self.video.scorers(),
            weights={"decoder": 0.9, "ctc": 0.1}, sos=size-1, eos=size-1,
            token_list=self.tokens, pre_beam_score_key="decoder",
        ).eval()
        audio_path = os.getenv("LIPSYNC_AUDIO_MODEL")
        self.audio = load_model(audio_path, size, "audio") if audio_path and not training else None

    def labels(self, phrase):
        # The upstream English vocabulary has no sentence punctuation.
        normalized = " ".join(re.findall(r"[A-Z0-9']+", phrase.upper()))
        pieces = self.tokenizer.encode(normalized, out_type=str)
        return torch.tensor([self.ids.get(piece, self.ids["<unk>"]) for piece in pieces], dtype=torch.long)

    @torch.no_grad()
    def features(self, frames: bytes):
        x = torch.frombuffer(bytearray(frames), dtype=torch.uint8).reshape(1, -1, 1, 88, 88)
        return self.video.frontend((x.float() / 255 - 0.421) / 0.165)

    def encode(self, features, adapter=None):
        projected = self.video.proj_encoder(features)
        if adapter is not None:
            projected = projected + adapter(features)
        return self.video.encoder(projected, None)[0]

    def adapter_for(self, speaker):
        path = speaker_dir(speaker) / "adapter.pt"
        if not path.is_file():
            return None
        packet = torch.load(path, map_location="cpu", weights_only=True)
        if packet["base_id"] != self.base_id:
            return None
        adapter = ProjectionAdapter(self.video.proj_encoder)
        adapter.load_state_dict(packet["weights"])
        return adapter.eval()

    def audio_scores(self, pcm, candidates):
        # Late fusion: score each visual token sequence against the audio CTC head.
        # Skip very short, silent, or unalignable audio rather than inventing words.
        if self.audio is None or len(pcm) < 6400:
            return [0.0] * len(candidates)
        samples = torch.frombuffer(bytearray(pcm), dtype=torch.int16).float() / 32768
        if samples.std() < 0.0001:
            return [0.0] * len(candidates)
        x = F.layer_norm(samples, samples.shape, eps=1e-8).view(1, -1, 1)
        projected = self.audio.proj_encoder(self.audio.frontend(x))
        encoded = self.audio.encoder(projected, None)[0]
        logits = self.audio.ctc.log_softmax(encoded).transpose(0, 1)
        scores = [
            -F.ctc_loss(logits, ids, [len(logits)], [len(ids)], reduction="sum").item()
            for _, _, ids in candidates
        ]
        if not all(torch.isfinite(torch.tensor(scores))):
            return [0.0] * len(candidates)
        return scores

    @torch.no_grad()
    def hypotheses(self, features, adapter=None, pcm=b""):
        encoded = self.encode(features, adapter)
        candidates = []
        for h in self.beam(encoded.squeeze(0)):
            ids = [i for i in h.yseq.tolist()[1:] if 0 < i < len(self.tokens)-1]
            text = "".join(self.tokens[i] for i in ids).replace("▁", " ").strip().capitalize()
            if text and "<unk>" not in text.lower() and all(text != item[0] for item in candidates):
                candidates.append((text, float(h.score), torch.tensor(ids)))
                if len(candidates) == 3:
                    break
        audio = self.audio_scores(pcm, candidates)
        ranked = sorted(zip(candidates, audio), key=lambda pair: pair[0][1] + 0.25 * pair[1], reverse=True)
        return [item[0] for item, _ in ranked]

    def decode(self, frames: bytes, pcm: bytes, speaker: str):
        return self.hypotheses(self.features(frames), self.adapter_for(speaker), pcm)

    @torch.inference_mode()
    def preview(self, frames: bytes, speaker: str):
        encoded = self.encode(self.features(frames), self.adapter_for(speaker))
        winners = self.video.ctc.ctc_lo(encoded).squeeze(0).argmax(dim=-1)
        # Collapse consecutive IDs before dropping blanks so "l blank l" keeps both letters.
        ids = torch.unique_consecutive(winners).tolist()
        pieces = (self.tokens[i] for i in ids if not self.tokens[i].startswith("<"))
        return "".join(pieces).replace("▁", " ").strip().capitalize()
