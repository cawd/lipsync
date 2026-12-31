"""Read-only CPU reranking study for the cached public WildVSR beams.

This does not train, import the app or read personal data. Run using the command
in cleanup-study.sh. The test threshold is frozen at the highest margin
tied for the lowest SmolLM2 development error count and reused for BERT. References are used only for
evaluation. Scores measure language preference, not the probability of a
correct visual decode. No visual confidence scores exist in the input logs.
"""

import argparse
import difflib
import json
from pathlib import Path
import re
import statistics
import time

import torch
from torch.nn import functional as F
from safetensors.torch import load_file
from tokenizers import Tokenizer


class Scorer:
    """SmolLM2 135M, frozen float32 CPU inference without a generation step."""

    def __init__(self, folder):
        config = json.loads((folder / "config.json").read_text())
        assert config["num_attention_heads"] == 9 and config["num_key_value_heads"] == 3
        assert config["hidden_size"] == 576 and config["tie_word_embeddings"]
        self.tokenizer = Tokenizer.from_file(str(folder / "tokenizer.json"))
        weights = load_file(str(folder / "model.safetensors"))
        self.embedding = weights["model.embed_tokens.weight"].float()
        self.norm = weights["model.norm.weight"].float()
        self.layers = []
        for i in range(config["num_hidden_layers"]):
            prefix = f"model.layers.{i}."
            self.layers.append({key[len(prefix):-7]: value.float() for key, value in weights.items()
                                if key.startswith(prefix)})
        self.eps = config["rms_norm_eps"]
        self.bos = config["bos_token_id"]
        self.freq = 1 / (config["rope_theta"] ** (torch.arange(0, 64, 2).float() / 64))

    @torch.inference_mode()
    def score(self, texts):
        batch = [[self.bos] + self.tokenizer.encode(text, add_special_tokens=False).ids
                 for text in texts]
        batch_size, length = len(batch), max(map(len, batch)) - 1
        ids = torch.tensor([tokens + [0] * (length + 1 - len(tokens)) for tokens in batch])
        x = self.embedding[ids[:, :-1]]
        phase = torch.outer(torch.arange(length).float(), self.freq).repeat(1, 2)
        cos, sin = phase.cos(), phase.sin()

        def rotary(values):
            first, second = values.chunk(2, dim=-1)
            return values * cos + torch.cat((-second, first), dim=-1) * sin

        def norm(x, scale):
            return F.rms_norm(x, (576,), scale, eps=self.eps)

        for weights in self.layers:
            z = norm(x, weights["input_layernorm"])
            q, k, v = [F.linear(z, weights[f"self_attn.{name}_proj"]).reshape(
                batch_size, length, -1, 64).transpose(1, 2) for name in "qkv"]
            y = F.scaled_dot_product_attention(rotary(q), rotary(k).repeat_interleave(3, dim=1),
                                               v.repeat_interleave(3, dim=1), is_causal=True)
            x = x + F.linear(y.transpose(1, 2).reshape_as(x), weights["self_attn.o_proj"])
            z = norm(x, weights["post_attention_layernorm"])
            gate = F.silu(F.linear(z, weights["mlp.gate_proj"]))
            x = x + F.linear(gate * F.linear(z, weights["mlp.up_proj"]), weights["mlp.down_proj"])
        logits = F.linear(norm(x, self.norm), self.embedding)
        logp = -F.cross_entropy(logits.flatten(0, 1), ids[:, 1:].flatten(), reduction="none")
        return [row[:len(tokens) - 1].double().sum().item()
                for row, tokens in zip(logp.reshape(batch_size, -1), batch)]


class MaskedScorer:
    """Pseudo log-likelihood. Mask one WordPiece at a time, including both
    left and right context. Batch the positions of each sentence together."""

    def __init__(self, folder):
        from tokenizers import BertWordPieceTokenizer
        self.tokenizer = BertWordPieceTokenizer(str(folder / "vocab.txt"), lowercase=True)
        self.weights = load_file(str(folder / "masked.safetensors"))

    @torch.inference_mode()
    def score(self, texts):
        return [self.sentence(text) for text in texts]

    def sentence(self, text):
        w = self.weights

        def dense(x, key):
            return F.linear(x, w[key + ".weight"], w[key + ".bias"])

        def norm(x, key):
            return F.layer_norm(x, (256,), w[key + ".weight"], w[key + ".bias"], 1e-12)

        tokens = torch.tensor(self.tokenizer.encode(text).ids)
        count = len(tokens) - 2  # omit [CLS] and [SEP]
        if not 0 < count <= 128:
            raise ValueError("Input outside the study length range")
        rows = torch.arange(count)
        positions = rows + 1
        ids = tokens.repeat(count, 1)
        ids[rows, positions] = self.tokenizer.token_to_id("[MASK]")
        embedding = w["bert.embeddings.word_embeddings.weight"]
        x = embedding[ids] + w["bert.embeddings.token_type_embeddings.weight"][0]
        x = norm(x + w["bert.embeddings.position_embeddings.weight"][:len(tokens)], "bert.embeddings.LayerNorm")
        for i in range(4):
            p = f"bert.encoder.layer.{i}."
            qkv = [dense(x, p + "attention.self." + name).reshape(count, len(tokens), 4, 64).transpose(1, 2)
                   for name in ("query", "key", "value")]
            z = F.scaled_dot_product_attention(*qkv).transpose(1, 2).reshape_as(x)
            x = norm(x + dense(z, p + "attention.output.dense"), p + "attention.output.LayerNorm")
            z = F.gelu(dense(x, p + "intermediate.dense"))
            x = norm(x + dense(z, p + "output.dense"), p + "output.LayerNorm")
        z = F.gelu(dense(x[rows, positions], "cls.predictions.transform.dense"))
        z = norm(z, "cls.predictions.transform.LayerNorm")
        logits = F.linear(z, embedding, w["cls.predictions.bias"])
        return -F.cross_entropy(logits, tokens[positions], reduction="sum").item()


def read_beams(root, split):
    source = root / ("first.log" if split == "dev" else "set/test/output.log")
    rows = []
    for line in source.read_text().splitlines():
        if line.startswith('["'):
            identifier, current, *beams = json.loads(line)
            rows.append((identifier, current, beams))
        elif rows and line.startswith("original raw "):
            break
    assert len(rows) == (48 if split == "dev" else 120)
    assert len({i for i, _, _ in rows}) == len(rows)
    return rows


def scores(rows, scorer, guard):
    """Screen every alternative before spending any compute on the LM."""
    values, times, active = [], [], []
    for _, current, beams in rows:
        start = time.perf_counter()
        eligible = [b for b in beams[1:] if current == beams[0] and guard.accepts(current, b)]
        gains = {}
        if eligible:
            options = [current, *eligible]
            # The fixed per-word offset prevents always rewarding shorter
            # hypotheses simply because they have fewer probabilities to sum.
            ranked = [score + 4 * len(text.split())
                      for text, score in zip(options, scorer.score(options))]
            gains = {text: score - ranked[0] for text, score in zip(eligible, ranked[1:])}
        values.append(gains)
        times.append(1000 * (time.perf_counter() - start))
        if eligible:
            active.append(times[-1])
    print(f"LM calls {len(active)}/{len(times)}, warm CPU ms per clip: "
          f"median {statistics.median(times):.2f}, mean {statistics.mean(times):.1f}, "
          f"p95 {sorted(times)[int(.95*len(times))]:.1f}; "
          f"median when called {statistics.median(active) if active else 0:.1f}")
    return values


def tokens(text):
    return re.findall("[a-z0-9]+", text.lower())


def distance(a, b):
    row = list(range(len(b) + 1))
    for i, x in enumerate(a):
        previous = row
        row = [i + 1]
        for j, y in enumerate(b):
            row.append(min(previous[j] + (x != y), previous[j+1] + 1, row[j] + 1))
    return row[-1]


def words(path):
    return set(Path(path).read_text(encoding="utf-8").splitlines())


class Guard:
    """Reject changes to identifying, numeric, temporal and polarity-bearing spans.

    Use only static, distribution-supplied English word lists. No spellchecker
    API or personalized dictionary is consulted. This is a conservative screen,
    not a guarantee of named-entity recognition for lowercased ASR output.
    """

    protected = frozenset("""
        no nor never neither not without nothing nobody cannot none cancel false true yes
        do dont cant wont should must might could would can will may always only except unless
        before after above below near under left right start stop increase decrease more less
        zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen
        sixteen seventeen eighteen nineteen twenty thirty forty fifty sixty seventy eighty ninety
        hundred thousand million billion trillion dozen first second third fourth fifth sixth seventh
        eighth ninth tenth eleventh twelfth half quarter double single triple once twice
        day week month year hour minute second seconds minutes hours days weeks months years
        monday tuesday wednesday thursday friday saturday sunday today tomorrow yesterday
        january february march april may june july august september october november december
        east west north south am pm dollars cents pounds euros
        i me he him she her we they them us my you your our their his
    """.split())

    address = frozenset("""
        name named called call ask tell message text email invite hello dear hi hey meet thanks
        mr mrs ms professor dr doctor miss sir contact welcome send visit
    """.split())

    def __init__(self):
        self.lexicon = words("/usr/share/dict/web2")
        self.names = {name.lower() for name in words("/usr/share/dict/propernames")}

    def editable(self, word):
        if (not re.fullmatch("[a-z]+", word) or word in self.protected or word in self.names
                or word.endswith(("teenth", "tieth"))):
            return False
        # The dictionary lists many nouns only in the singular.
        return word in self.lexicon or (word.endswith("s") and word[:-1] in self.lexicon)

    def accepts(self, primary, alternative):
        a, b = primary.split(), alternative.split()
        if min(len(a), len(b)) < 5 or abs(len(a) - len(b)) > 1:
            return False
        # Keep explicit introductions and quoted, multi-line content intact.
        if re.search(r"\b(?:name is|call me)\b", primary, re.I):
            return False
        if any(c in primary + alternative for c in '\n\r"@#'):
            return False
        changes = [op for op in difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes()
                   if op[0] != "equal"]
        if not changes or len(changes) > 3:
            return False
        replaced = 0
        if len(changes) > 1:
            # A repeated recognition error may affect multiple occurrences.
            # Do not combine unrelated edits in distant parts of the sentence.
            if len({tuple(b[p:q]) for _, _, _, p, q in changes}) != 1:
                return False
        for _, i, j, p, q in changes:
            source, target = a[i:j], b[p:q]
            if not source or not target or max(len(source), len(target)) > 3:
                return False
            if not all(self.editable(w) for w in source + target):
                return False
            if i == 0 or any(w.lower() in self.address for w in a[max(0, i-2):i]):
                return False
            if (a[i - 1].lower() not in {"a", "an", "the"} and
                    re.search(r"\b(?:i am|i['’]m|this is)(?: \w+){0,2}$", " ".join(a[:i]), re.I)):
                return False
            # Unequal spans must preserve a common stem or collapse a repetition.
            if len(source) != len(target) and not (
                    any(len(x) >= 4 and x.rstrip("s") == y.rstrip("s") for x in source for y in target)
                    or len(set(x.rstrip("s") for x in source)) < len(source)):
                return False
            replaced += max(len(source), len(target))
        return replaced * 4 <= max(len(a), len(b))


def consensus(rows, guard):
    """Language-free control. Prefer an eligible beam closer to the third."""
    values = []
    for _, current, beams in rows:
        gains = {}
        if len(beams) == 3 and current == beams[0]:
            for i in (1, 2):
                candidate = beams[i]
                if guard.accepts(current, candidate):
                    other = tokens(beams[3 - i])
                    gains[candidate] = distance(tokens(current), other) - distance(tokens(candidate), other)
        values.append(gains)
    return values


def report(rows, targets, values, threshold, detailed=False):
    raw = previous = trial = total = changed = wins = losses = oracle = 0
    exact = old_exact = 0
    for (key, current, beams), gains in zip(rows, values):
        best = max(gains, key=gains.get, default=None)
        hypothesis = best if best and gains[best] > threshold else current
        truth = tokens(targets[key])
        errors = [distance(tokens(beam), truth) for beam in beams]
        before, after = distance(tokens(current), truth), distance(tokens(hypothesis), truth)
        raw += errors[0]
        oracle += min(errors)
        total += len(truth)
        changed += current != hypothesis
        previous += before
        trial += after
        wins += after < before
        losses += after > before
        exact += after == 0
        old_exact += before == 0
        if detailed and current != hypothesis:
            print(f"  {key}: {before} -> {after}")
    print(f"threshold={threshold:g} raw={raw} previous={previous} trial={trial}/{total} "
          f"({trial / total:.2%}) top3_oracle={oracle} changed={changed} "
          f"wins={wins} losses={losses} exact={old_exact}->{exact}")


def self_check(guard):
    for primary, alternate in [
        ("Please let Jordan join our meeting", "Please let Gordon join our meeting"),
        ("I think my name is taylor stone", "I think my name is taylor stowe"),
        ("Can you text jane before dinner", "Can you text jade before dinner"),
        ("I do not want to leave now", "I do want to leave now"),
        ("They never want us to call", "They always want us to call"),
        ("They have four good reasons to stay", "They have five good reasons to stay"),
        ("She said 34 is the limit", "She said 35 is the limit"),
        ("The second file is on my desk", "The third file is on my desk"),
        ("They plan to come on sunday", "They plan to come on monday"),
    ]:
        assert not guard.accepts(primary, alternate)
    primary = "They found a hole in the boat"
    other = "They found a mole in the boat"
    assert guard.accepts(primary, other)
    assert guard.accepts(other, primary)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--corpus", type=Path, default=Path("/tmp/ls-wild"))
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--split", default="both", choices=("dev", "test", "both"))
    parser.add_argument("--details", action="store_true", help="Print changed row IDs and error counts only")
    parser.add_argument("--masked", action="store_true", help="Use BERT Mini instead of SmolLM2")
    args = parser.parse_args()
    torch.set_num_threads(2)
    guard = Guard()
    self_check(guard)
    scorer = (MaskedScorer if args.masked else Scorer)(args.model)
    scorer.score(["Please call when you get home."])
    previous_targets = {}
    for split in (["dev", "test"] if args.split == "both" else [args.split]):
        print(f"{split}, two CPU threads")
        rows = read_beams(args.corpus, split)
        values = scores(rows, scorer, guard)
        targets = {row["id"]: row["reference"]
                   for row in json.loads((args.corpus / "set" / split / "manifest.json").read_text())}
        assert set(targets) == {i for i, _, _ in rows}
        assert targets.keys().isdisjoint(previous_targets)
        assert set(targets.values()).isdisjoint(previous_targets.values())
        previous_targets = targets
        print("Consensus baseline (no LM)")
        report(rows, targets, consensus(rows, guard), 0, args.details)
        print("BERT Mini" if args.masked else "SmolLM2")
        for threshold in ([0, 2, 4, 6, 8, 10, 12] if split == "dev" else [8]):
            report(rows, targets, values, threshold, args.details)


if __name__ == "__main__":
    main()
