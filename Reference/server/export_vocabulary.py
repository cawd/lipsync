"""Export unigram log probabilities in the app's token order for native hints."""
import json
from pathlib import Path

import sentencepiece

from samples import atomic_writer


def main():
    root = Path(__file__).resolve().parent
    model = sentencepiece.SentencePieceProcessor(
        model_file=str(root / "vendor/auto_avsr/spm/unigram/unigram5000.model"))
    tokens = json.loads((root / "models/tokens.json").read_text())
    scores = []
    for token in tokens:
        if token.startswith("<") or token.isdigit():
            scores.append(0.0)
            continue
        index = model.piece_to_id(token)
        if model.id_to_piece(index) != token:
            raise ValueError("Model and token vocabulary differ")
        scores.append(model.get_score(index))
    with atomic_writer(root / "models/unigram-scores.json") as f:
        f.write(json.dumps(scores, separators=(",", ":")).encode())


if __name__ == "__main__":
    main()
