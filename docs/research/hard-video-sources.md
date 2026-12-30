# English video-only speech evaluation sources

Start with **TaL80** for actual silent articulation and **Tears of Steel** for cinematic dialogue. Keep their scores separate. Muting an actor who spoke aloud tests visual recognition of voiced speech. Silent mouthing changes how the speaker articulates.

## Genuine silent speech available by individual file

[UltraSuite’s TaL corpus](https://ultrasuite.github.io/data/tal_corpus/) includes 82 English speakers across TaL1 and TaL80. The [authors specify CC BY-NC 4.0](https://www.research.ed.ac.uk/en/publications/tal-a-synchronised-multi-speaker-corpus-of-ultrasound-tongue-imag/). Use for noncommercial work with attribution and document changes. These are close-up lip videos. Feed the mouth region directly if the full-face detector cannot find a face.

Both pairs below were retrieved from Edinburgh over anonymous rsync and checked for MP4 format and readable prompts. The **first line** of each text file is the reference. Discard the recording date and time on line two.

| TaL80 speaker 01fi | Video | Prompt | Reference |
|---|---|---|---|
| Silent, 596,462 bytes | [037_sil.mp4](rsync://ultrasuite-rsync.inf.ed.ac.uk/tal-corpus/TaL80/core/01fi/037_sil.mp4) | [037_sil.txt](rsync://ultrasuite-rsync.inf.ed.ac.uk/tal-corpus/TaL80/core/01fi/037_sil.txt) | The birch canoe slid on the smooth planks. |
| Shared silent prompt, 692,175 bytes | [033_xsil.mp4](rsync://ultrasuite-rsync.inf.ed.ac.uk/tal-corpus/TaL80/core/01fi/033_xsil.mp4) | [033_xsil.txt](rsync://ultrasuite-rsync.inf.ed.ac.uk/tal-corpus/TaL80/core/01fi/033_xsil.txt) | People look but no one ever finds it. |

For clients that cannot open rsync links, run this in an empty local directory to fetch just the four files. [Subset instructions](https://ultrasuite.github.io/download/)

```sh
rsync -r --include='037_sil.mp4' --include='037_sil.txt' \
  --include='033_xsil.mp4' --include='033_xsil.txt' --exclude='*' \
  rsync://ultrasuite-rsync.inf.ed.ac.uk/tal-corpus/TaL80/core/01fi/ .
```

For full-face silent speech, [Cornell’s SoniSpeech](https://doi.org/10.7298/xjjr-9m85) provides CC BY-NC 4.0 archives of about 8 GB each. The [release README](https://ecommons.cornell.edu/server/api/core/bitstreams/2a42bd4c-dfc8-4326-88a5-a2242052d8b1/content) describes paired voiced and silent sessions. Use `SoniSpeech_silent_eval/session_001/video.mp4` with that session’s `transcript.json` and cut at `start` and `end` in seconds. This tests one speaker. No standalone clip verified.

## Movie and television dialogue

**Tears of Steel** is an English live-action short. The [Blender Institute license statement](https://mango.blender.org/about/) specifies CC BY 3.0 and asks that the credit scroll be retained when showing the film. The [official downloads](https://mango.blender.org/download/) include English subtitles. Both mirrors below returned HTTP 206 and valid QuickTime headers. The full SRT was read from Aachen.

- Aachen [720p MOV, 372 MB](https://ftp.halifax.rwth-aachen.de/blender/demo/movies/ToS/tears_of_steel_720p.mov) and [English SRT, 4,764 bytes](https://ftp.halifax.rwth-aachen.de/blender/demo/movies/ToS/subtitles/TOS-en.srt)
- NLUUG [720p MOV](https://ftp.nluug.nl/pub/graphics/blender/demo/movies/ToS/tears_of_steel_720p.mov) and [English SRT](https://ftp.nluug.nl/pub/graphics/blender/demo/movies/ToS/subtitles/TOS-en.srt)

Inspect cue 1 at 23.0–24.5 seconds, join cues 2–3 at 25.0–30.5 seconds, and try cue 4 at 30.8–34.0 seconds. Cue 9 mixes a time card with dialogue. Check visible mouth motion, shot boundaries and wording before scoring. Label each shot by frontal or oblique view, partial occlusion, mouth width in pixels and competing faces so a failure can be traced to the viewing conditions. These are subtitle candidates, with no visual alignment check performed here.

**MELD** offers multi-speaker scenes from *Friends*. Both the [Michigan archive](https://web.eecs.umich.edu/~mihalcea/downloads/MELD.Raw.tar.gz) and [authors’ mirror](https://huggingface.co/datasets/declare-lab/MELD/resolve/main/MELD.Raw.tar.gz) returned matching gzip headers and a total size of 10.88 GB. Join [test CSV](https://raw.githubusercontent.com/declare-lab/MELD/master/data/MELD/test_sent_emo.csv) field `Utterance` to `dia{Dialogue_ID}_utt{Utterance_ID}.mp4` within the test split. [MELD-FAIR](https://github.com/knowledgetechnologyuhh/MELD-FAIR) supplies realignment and active-speaker information. The [dataset card](https://huggingface.co/datasets/declare-lab/MELD/blob/main/README.md) lists GPL-3.0. I found no separate grant from the show’s rights holder covering the footage. Leave this set out unless rights are confirmed.

## Small acted controls

[CREMA-D](https://github.com/CheyneyComputerScience/CREMA-D) lists ODbL 1.0 for the database and DbCL 1.0 for individual contents. These direct links returned FLV headers via HTTP 206. The second filename field gives the sentence.

- [1001_DFA_ANG_XX](https://media.githubusercontent.com/media/CheyneyComputerScience/CREMA-D/master/VideoFlash/1001_DFA_ANG_XX.flv) — “Don't forget a jacket.”
- [1002_IEO_HAP_HI](https://media.githubusercontent.com/media/CheyneyComputerScience/CREMA-D/master/VideoFlash/1002_IEO_HAP_HI.flv) and [1003_IEO_SAD_LO](https://media.githubusercontent.com/media/CheyneyComputerScience/CREMA-D/master/VideoFlash/1003_IEO_SAD_LO.flv) — “It's eleven o'clock.”

Use these to check sensitivity to expression. The 12 repeated sentences limit open-vocabulary conclusions. For all voiced sources decode only video frames, withhold references until after inference, and report visible-speaker coverage alongside word error rate. Count tracking failures on visible speakers and separate off-screen speech. Large media checks used byte ranges only.
