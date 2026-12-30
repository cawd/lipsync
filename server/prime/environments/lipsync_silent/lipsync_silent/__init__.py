"""Score external predictions. The model receives only a clip identifier."""
import json
import re
from importlib.resources import files

_REFERENCES = json.loads(files(__package__).joinpath("references.json").read_text("utf-8"))


def _words(text):
    return re.findall(r"\w+", text.casefold())


def _distance(reference, prediction):
    row = list(range(len(prediction) + 1))
    for i, expected in enumerate(reference, start=1):
        previous, row = row, [i]
        for j, observed in enumerate(prediction, start=1):
            row.append(min(row[-1] + 1, previous[j] + 1, previous[j - 1] + (expected != observed)))
    return row[-1]


def score(clip_id: str, prediction: str) -> dict:
    """Look up the authoritative answer and return per-clip metrics."""
    reference = _words(_REFERENCES[clip_id])
    errors = _distance(reference, _words(prediction))
    wer = errors / len(reference)
    return dict(word_errors=errors, reference_words=len(reference), wer=wer,
                exact=float(errors == 0), word_accuracy=max(0.0, 1.0 - wer))


def examples():
    for i, (clip_id, reference) in enumerate(_REFERENCES.items()):
        prompt = f"Transcribe visual speech for clip {clip_id}. Return only the transcript."
        yield dict(example_id=i, task="lipsync-silent", info={"clip_id": clip_id},
                   prompt=[dict(role="user", content=prompt)], answer=reference)


def _transcript(completion):
    if isinstance(completion, str):
        return completion
    if not completion:
        return ""
    last = completion[-1]
    text = last.get("content") if isinstance(last, dict) else last.content
    if text is None:
        return ""
    if not isinstance(text, str):
        raise TypeError("The prediction must be a text transcript")
    return text


def _metric(name):
    async def metric(completion, info, **kwargs):
        return float(score(info["clip_id"], _transcript(completion))[name])
    metric.__name__ = name
    return metric


def load_environment(**kwargs):
    import verifiers as vf
    from datasets import Dataset
    metrics = ("word_accuracy", "exact", "word_errors", "reference_words", "wer")
    rubric = vf.Rubric(funcs=[_metric(k) for k in metrics],
                       weights=[1.0, 0.0, 0.0, 0.0, 0.0])
    return vf.SingleTurnEnv(dataset=Dataset.from_list(list(examples())), rubric=rubric, **kwargs)
