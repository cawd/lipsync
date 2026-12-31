# LipSync silent speech

This scoring environment pairs 24 public SoniSpeech IDs with reference transcripts in manifest order. An external visual speech model decodes each clip and returns its transcript as the assistant message. The text prompt identifies the clip. A text-only model cannot transcribe video from that prompt. No media, weights or personal recordings are included.

Call `lipsync_silent.score("test_00200", prediction)` to score an external prediction. The verifier uses the same scorer. Words are Python Unicode `\w+` tokens after case folding.

Version 0.2.0 uses only `word_accuracy` as the reward. Each clip earns `max(0, 1 - word_errors / reference_words)`. One error in ten words earns 0.9. The separate metrics `exact` (1 for an exact token match, 0 otherwise), `word_errors` (edit distance), `reference_words` and `wer` carry zero weight. Raw `wer` can exceed 1 when the prediction adds extra words.

To calculate corpus word error rate, divide the sum of edit distances by the sum of reference word counts. Lower is better. All clips have nonempty references.

## Attribution

Ruidong Zhang, Jiacheng Liu, François Guimbretière and Cheng Zhang (2026). [Data from SoniSpeech, A Large-Scale Open-Vocabulary Tri-Modal Dataset for Wearable Silent Speech Interfaces](https://doi.org/10.7298/xjjr-9m85). Cornell University Library eCommons. [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/). Noncommercial research use only. This subset retains only IDs and reference transcripts for 24 silent evaluation examples.
