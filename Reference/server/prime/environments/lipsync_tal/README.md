# LipSync visual speech · TaL
Private, noncommercial research. 97 development clips from 12 speakers. External visual predictions are scored on normalized words. Reward is the larger of zero and one minus the clip word error rate. We retain exact matches, insertion penalties, raw edit distance, reference word count and word error rate separately. The working dataset includes only public IDs and prompt text. Source and transformations follow.

TaL1 and TaL80, The Tongue and Lips Corpus, UltraSuite.
Manuel Sam Ribeiro, Jennifer Sanger, Jing-Xuan Zhang, Aciel Eshky,
Alan Wrench, Korin Richmond and Steve Renals (2021).
https://ultrasuite.github.io/data/tal_corpus/
https://doi.org/10.1109/SLT48900.2021.9383619
CC BY-NC 4.0 https://creativecommons.org/licenses/by-nc/4.0/
Derived only from core silent and shared silent lip video and the first
line of each prompt. Grayscale, 25 fps nearest timestamp, 88 x 66 plus
11 rows of edge extension above and below. No audio or ultrasound.
TaL80 has 81 speakers. TaL1 contains six sessions of one speaker.
TaL1 day1_no_vid_sync is retained for visual recognition only.
Shared prompts repeat across speakers. Clips are distinct recordings.
rsync://ultrasuite-rsync.inf.ed.ac.uk/tal-corpus/
