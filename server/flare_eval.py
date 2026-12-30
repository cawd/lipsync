"""Experimental offline FLARE Transformer inference for existing 88x88 crops.

Independent PyTorch inference path based on the released architecture at
https://github.com/jxzhanggg/FLARE/tree/7c8f76c788a01f9270a3badfd2eeab45a979c44a/flare
No Fairseq installation, downloaded Python, audio, full face, or LLM required.
This port is for comparative research. It has not been validated for parity
with the authors' complete CUDA/Fairseq system.
"""
import hashlib
import math
from pathlib import Path

import torch
from torch.nn import functional as F

REV = "4274a85d71186eda7ac425e13e0de27596b3265a"
RELEASES = {
    "large": ("exp_22_2_large", "ceaaf364ab47cda05dddc05dc109752cede57c989d7f9481b765e29e227cbf25"),
    "base": ("exp_22_base", "fe8c8ecab633bd4e3e490924e2bc917420b4d18d7309a5cd612902ccc842853b"),
}


class _Metadata:
    """Discard custom Fairseq/SentencePiece object behavior, keep plain fields."""
    def __setstate__(self, state):
        self.state = state


def load_release(size, checkpoint=None):
    folder, expected = RELEASES[size]
    path = (Path(checkpoint) if checkpoint is not None else
            Path(__file__).parent / "models" / "experiments" / f"flare-{size}.pt")
    if not path.is_file():
        url = f"https://huggingface.co/Anony94/FLARE-checkpoints/resolve/{REV}/{folder}/finetuned/checkpoints/checkpoint_last.pt"
        raise FileNotFoundError(f"Place {url} at {path}")
    with path.open("rb") as f:
        if hashlib.file_digest(f, "sha256").hexdigest() != expected:
            raise ValueError("Wrong FLARE checkpoint. See the pinned release.")
    classes = ["fairseq.data.dictionary.Dictionary",
               "fairseq.data.encoders.sentencepiece_bpe.SentencepieceBPE",
               "sentencepiece.SentencePieceProcessor"]
    with torch.serialization.safe_globals([(_Metadata, name) for name in classes]):
        raw = torch.load(path, weights_only=True, mmap=True, map_location="cpu")
    pieces = raw["task_state"]["target_dictionary"].state["symbols"]
    if pieces[:4] != ["<s>", "<pad>", "</s>", "<unk>"] or len(pieces) != 1000:
        raise ValueError("Unexpected FLARE vocabulary.")
    weights = {k.removeprefix("encoder.w2v_model."): v for k, v in raw["model"].items()}
    return weights, pieces


class Flare:
    def __init__(self, size, checkpoint=None):
        self.w, self.pieces = load_release(size, checkpoint)
        self.depth = 18 if size == "large" else 12

    def linear(self, x, p):
        return F.linear(x, self.w[p+".weight"], self.w.get(p+".bias"))

    def norm(self, x, p, eps=1e-5):
        return F.layer_norm(x, (x.size(-1),), self.w[p+".weight"], self.w[p+".bias"], eps)

    def rms(self, x, p):
        return x * torch.rsqrt(x.square().mean(-1, keepdim=True) + 1e-6) * self.w[p+".weight"]

    def frontend(self, x, *, face=False):
        # The release shares one ConvNeXt between both streams. The two
        # projection layers are distinct (upstream AVHubertModel.__init__).
        root = "feature_extractor_video_lip.resnet."
        x = F.conv3d(x[None, None], self.w[root+"frontend3D.0.weight"],
                     stride=(1, 4, 4), padding=(2, 0, 0))[0].transpose(0, 1)
        x = self.norm(x.movedim(1, -1), root+"frontend3D.1", 1e-6).movedim(-1, 1)
        root += "trunk."
        for i in range(4):
            if i:
                p = root+f"downsample_layers.{i}."
                x = self.norm(x.movedim(1, -1), p+"0", 1e-6).movedim(-1, 1)
                x = F.conv2d(x, self.w[p+"1.weight"], self.w[p+"1.bias"], stride=2, padding=int(i == 2))
            j = 0
            while (p := root+f"stages.{i}.{j}.")+"gamma" in self.w:
                kernel = self.w[p+"dwconv.weight"]
                y = F.conv2d(x, kernel, self.w[p+"dwconv.bias"], padding=kernel.size(-1)//2, groups=x.size(1))
                y = self.norm(y.movedim(1, -1), p+"norm", 1e-6)
                y = self.linear(F.gelu(self.linear(y, p+"pwconv1")), p+"pwconv2")
                x = x + (y*self.w[p+"gamma"]).movedim(-1, 1)
                j += 1
        x = self.norm(x.mean((2, 3)), root+"norm", 1e-6)
        return self.linear(x, "feature_extractor_video_face.proj" if face else "feature_extractor_video_lip.proj")

    def visual_streams(self, frames, *, face=None):
        """Match the released [audio, face, lip] feature order before normalization."""
        lips = self.frontend((frames.float()/255 - 0.421)/0.165)
        if face is None:
            return F.pad(lips, (2*lips.size(1), 0))
        if frames.shape != face.shape:
            raise ValueError("Expected synchronized mouth and face frames")
        features = self.frontend((face.float()/255 - 0.421)/0.165, face=True)
        return torch.cat((torch.zeros_like(lips), features, lips), dim=1)

    def encode(self, frames, *, face=None):
        streams = self.visual_streams(frames, face=face)
        x = self.linear(self.norm(streams, "layer_norm"), "post_extract_proj")
        t = x.size(0)
        angles = torch.outer(torch.arange(t).float(), 1e6 ** (-torch.arange(0, 64, 2).float()/64)).repeat(1, 2)
        cos, sin = angles.cos(), angles.sin()

        def rotate(a):
            l, r = a.chunk(2, -1)
            return a*cos + torch.cat((-r, l), -1)*sin

        def mlp(y, p):
            return self.linear(F.silu(self.linear(y, p+"gate_proj"))*self.linear(y, p+"up_proj"), p+"down_proj")

        for index in range(self.depth):
            root = f"encoder.layers.{index}."
            x = x + 0.5*mlp(self.rms(x, root+"input_layernorm1"), root+"mlp1.")
            y = self.rms(x, root+"input_layernorm2")
            p = root+"self_attn."
            q, k, v = (self.linear(y, p+c+"_proj").view(t, -1, 64).transpose(0, 1) for c in "qkv")
            repeats = q.size(0)//k.size(0)
            y = F.scaled_dot_product_attention(rotate(q)[None], rotate(k).repeat_interleave(repeats, 0)[None],
                                                v.repeat_interleave(repeats, 0)[None])
            x = x + self.linear(y[0].transpose(0, 1).flatten(1), p+"o_proj")
            p = root+"conv.net."
            y = F.glu(self.linear(self.rms(x, p+"0"), p+"1"))
            y = F.conv1d(y.T[None], self.w[p+"4.conv.weight"], self.w[p+"4.conv.bias"], padding=7, groups=y.size(1))
            x = x + self.linear(F.silu(self.rms(y[0].T, p+"6")), p+"8")
            x = x + 0.5*mlp(self.rms(x, root+"input_layernorm3"), root+"mlp2.")
            x = self.rms(x, root+"post_layernorm")
        return x

    def next_token(self, tokens, context):
        table = self.w["decoder.embed_tokens.weight"]
        x = F.embedding(tokens, table)
        half = x.size(-1)//2
        freq = torch.exp(torch.arange(half)*(-math.log(10000)/(half-1)))
        pos = torch.outer(torch.arange(2, 2+x.size(1)).float(), freq)
        x = x + torch.cat((pos.sin(), pos.cos()), -1)

        def heads(a):
            return a.view(a.size(0), a.size(1), 4, -1).transpose(1, 2)

        for index, kv in enumerate(context):
            root = f"decoder.layers.{index}."
            for name, causal in (("self_attn", True), ("encoder_attn", False)):
                p = root+name+"."
                z = self.norm(x, root+name+"_layer_norm")
                q = heads(self.linear(z, p+"q_proj"))
                if causal:
                    k, v = (heads(self.linear(z, p+c+"_proj")) for c in "kv")
                else:
                    k, v = kv
                y = F.scaled_dot_product_attention(q, k, v, is_causal=causal)
                x = x + self.linear(y.transpose(1, 2).flatten(2), p+"out_proj")
            z = self.norm(x, root+"final_layer_norm")
            x = x + self.linear(F.relu(self.linear(z, root+"fc1")), root+"fc2")
        return F.linear(self.norm(x[:, -1], "decoder.layer_norm"), table).log_softmax(-1)

    @torch.inference_mode()
    def hypotheses(self, clip, beam=5, *, face=None):
        x = torch.frombuffer(bytearray(clip), dtype=torch.uint8).view(-1, 88, 88)
        device = self.w["decoder.embed_tokens.weight"].device
        if face is None:
            h = self.encode(x.to(device))
        else:
            full = torch.frombuffer(bytearray(face), dtype=torch.uint8).view(-1, 88, 88)
            h = self.encode(x.to(device), face=full.to(device))
        context = [tuple(self.linear(h, f"decoder.layers.{i}.encoder_attn.{c}_proj")
                         .view(1, len(x), 4, -1).transpose(1, 2) for c in "kv") for i in range(6)]
        tokens = torch.tensor([[2]])
        total = torch.zeros(1)
        finished = []
        for step in range(min(128, len(x)+5)):
            scores = self.next_token(tokens, context)
            scores[:, :2] = -torch.inf
            if step == 0:
                scores[:, 2] = -torch.inf
            values, indices = (scores + total[:, None]).flatten().topk(beam*2)
            parent, word = indices//len(self.pieces), indices % len(self.pieces)
            for i in (word[:beam] == 2).nonzero().flatten().tolist():
                seq = tokens[parent[i], 1:].tolist()
                text = "".join(self.pieces[w] for w in seq).replace("▁", " ").strip()
                if text:
                    finished.append((values[i].item()/(step+1), text))
            if len(finished) >= beam:
                break
            keep = (word != 2).nonzero().flatten()[:beam]
            tokens = torch.cat((tokens[parent[keep]], word[keep, None]), dim=1)
            total = values[keep]
        return list(dict.fromkeys(text for _, text in sorted(finished, reverse=True)))[:3]
