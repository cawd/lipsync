"""Import 650 new silent SoniSpeech evaluation clips on Apple silicon macOS 15+.

    python scripts/soni_scale.py /tmp/ls5k/soni --workers 3 \
        --exclude /tmp/ls-soni-fit/manifest.json --exclude /tmp/ls-soni-test/manifest.json \
        --exclude /tmp/ls-fullface/manifest.json

Requires Swift 6 command line tools, curl and about 2 GB of free space.
Fetches 1.04 GB from Cornell. For noncommercial use under CC BY-NC 4.0.
The pinned cohort omits sessions 005, 008, 011 entirely. All references
were checked against the 48 training, 24 test and two smoke references from
import-sonispeech.py. Repeat --exclude to check additional local manifests.
"""
import argparse
import concurrent.futures
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile
import threading

CREDIT = """Ruidong Zhang, Jiacheng Liu, François Guimbretière, Cheng Zhang (2026).
Data from SoniSpeech: A Large-Scale Open-Vocabulary Tri-Modal Dataset for
Wearable Silent Speech Interfaces. Cornell University Library eCommons.
https://doi.org/10.7298/xjjr-9m85
CC BY-NC 4.0 https://creativecommons.org/licenses/by-nc/4.0/
SoniSpeech_silent_eval, one speaker, 50 timed utterances per session.
Excluded sessions 005, 008 and 011 used in previous evaluation.
No audio. AVAssetReader decoded the original video at the transcript
boundaries. The LipSync MouthCropper and FrameTimeline produced 88 × 88
aligned grayscale mouth frames at 25 Hz. Failed crops remain in the manifest.
"""

# Uncompressed ZIP payloads. Each byte range contains exactly video.mp4
# and the adjacent transcript.json entry, ending before the audio entry.
# Values are Cornell bitstream ID, video start, video size, JSON size, and
# SHA-256 of the full range including the 108-byte local transcript header.
SESSIONS = {
    1: ('e90a3bf5-9f23-496d-8ab5-38badebf1392', 7997872874, 72017792, 8498,
         'cad84a01ff331286d060678e0b7ece2bc64bda0ac285971406db4201a2a292b2'),
    2: ('5d7032fb-be4c-4410-ad65-dd86c5859186', 4778069167, 80328725, 8576,
         'a8ee3bfcfa06a6da40dc36db86e9a4913ee2482a329da44f8da5bae324de4594'),
    3: ('9e34cdd0-2863-403c-a191-961dde1f0c7b', 7997637891, 79444463, 8468,
         'eb87a3e64f40f65a344f0e489ddf2c6bce72159eda7d6f8054a329e0f6ede13e'),
    4: ('9e34cdd0-2863-403c-a191-961dde1f0c7b', 6221316567, 83998982, 8626,
         '5bc15c97ece3ea720aefc9c3d8bcda56a181b48665b65ba34b1e1491884a2742'),
    6: ('3672ed72-2445-46c5-be2d-fb61ef8bd548', 1464200120, 87181742, 8725,
         '9fab6d2500f762d8dafb49838149f811ed83bea4b6761d8120c83110f4df9489'),
    7: ('c82eb8d5-df79-4452-8ddd-f42e18c24aab', 7613398054, 71150568, 8485,
         '619c556459d34882f29413e01496e2d5d762c7a3bf632525edf3bd095e6de29b'),
    9: ('e90a3bf5-9f23-496d-8ab5-38badebf1392', 8369550721, 71749120, 8417,
         'ddf7448d84351f690599cb5a42c353e90911e8166b1de094479b082a02ff89e0'),
    10: ('12ee7fd8-ad28-42dc-a1df-e09622e86797', 5194998560, 79475070, 8545,
         'ae67bcda023cb195e4d792287ff8b292b82d7944b8699a4316e00495b6d0f81f'),
    12: ('03af8e1a-7a34-4a86-9223-fc9c1868cdf4', 1228102517, 84834143, 8689,
         'ceb3edb6451405fce156c42ab992e89cb6c481c65d98de5d9f8f26718ebf292d'),
    13: ('c82eb8d5-df79-4452-8ddd-f42e18c24aab', 1464333595, 85646707, 8830,
         '8177e5f6ef841d35072d0ddb7b121e3a52210e3e053afd9a44c7068b5dc938f8'),
    14: ('12ee7fd8-ad28-42dc-a1df-e09622e86797', 6018304935, 76901857, 8462,
         'b48d961f6e16bdcb28ae32a84a1761bf244187b368f8c4cefeba3bad5d4797b8'),
    15: ('c69ba806-d68d-469c-bec7-fdd394ca218f', 5192628223, 78391979, 8654,
         '39d0fd9487e1602e804548870c905870148adb40a3be1c2457028e5951925720'),
    16: ('3672ed72-2445-46c5-be2d-fb61ef8bd548', 2608406456, 86028717, 8706,
         '89218dadab870937b4c1d51f416af202820b9d5a8ab8b959cba31aa83cb3beee'),
}


# Sequential native decoding avoids re-encoding 650 full-face clips. Reset
# the tracking state and clock every utterance, just as for a fresh hold.
SWIFT = r'''
import AVFoundation

struct Cue: Decodable { let id: String; let start, end: Double }
struct Report: Encodable {
    let id: String
    var sampled_frames = 0, tracked_frames = 0, output_frames = 0
    var error: String?
}

@main enum Extract {
    static func main() async throws {
        let args = CommandLine.arguments
        let asset = AVURLAsset(url: URL(fileURLWithPath: args[1]), options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        let cues = try JSONDecoder().decode([Cue].self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
        let out = URL(fileURLWithPath: args[3])
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              try await track.load(.preferredTransform) == .identity else { throw CocoaError(.fileReadCorruptFile) }
        let reader = try AVAssetReader(asset: asset)
        let fmt = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let stream = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: fmt])
        stream.alwaysCopiesSampleData = false
        guard reader.canAdd(stream) else { throw CocoaError(.fileReadUnknown) }
        reader.add(stream)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        var sample = stream.copyNextSampleBuffer()
        for cue in cues {
            var cropper = MouthCropper(), timeline = FrameTimeline(), report = Report(id: cue.id)
            var first: CMTime?
            while let s = sample, s.presentationTimeStamp.seconds < cue.end {
                if s.presentationTimeStamp.seconds >= cue.start {
                    let pts = s.presentationTimeStamp
                    if first == nil { first = pts }
                    guard let first, let image = s.imageBuffer, CVPixelBufferGetPixelFormatType(image) == fmt else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    autoreleasepool {
                        timeline.append(at: (pts - first).seconds) {
                            report.sampled_frames += 1
                            let pixels = cropper.crop(image, preview: nil)
                            if pixels != nil { report.tracked_frames += 1 }
                            return pixels
                        }
                    }
                }
                sample = stream.copyNextSampleBuffer()
            }
            if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadUnknown) }
            do {
                let frames = try timeline.finish()
                var data = Data(capacity: frames.count * 7744)
                for frame in frames { data.append(frame) }
                try data.write(to: out.appendingPathComponent(cue.id + ".gray"), options: .atomic)
                report.output_frames = frames.count
            } catch let error as FrameTimeline.Problem {
                report.error = error.localizedDescription
            }
            var line = try JSONEncoder().encode(report)
            line.append(10)
            FileHandle.standardOutput.write(line)
        }
        reader.cancelReading()
    }
}
'''


def build(work):
    root = Path(__file__).resolve().parents[1]
    swift = work / 'Extract.swift'
    swift.write_text(SWIFT)
    subprocess.run([
        'xcrun', 'swiftc', '-O', '-parse-as-library', '-swift-version', '6',
        '-target', 'arm64-apple-macos15.0', swift,
        root / 'LipSyncApp/Capture/MouthCropper.swift',
        root / 'LipSyncApp/Timeline/FrameTimeline.swift', '-o', work / 'extract',
    ], check=True)


def download(work, number):
    bitstream, offset, video_size, json_size, digest = SESSIONS[number]
    size = video_size + 108 + json_size
    url = f'https://ecommons.cornell.edu/server/api/core/bitstreams/{bitstream}/content'
    payload = subprocess.run([
        'curl', '-fsSL', '--max-time', '180', '--max-filesize', str(size),
        '--range', f'{offset}-{offset + size - 1}', url,
    ], check=True, stdout=subprocess.PIPE).stdout
    if len(payload) != size or hashlib.sha256(payload).hexdigest() != digest:
        raise ValueError(f'Unexpected bytes from Cornell for session {number}')
    name = f'SoniSpeech_silent_eval/session_{number:03d}/transcript.json'.encode()
    if payload[video_size + 30:video_size + 80] != name:
        raise ValueError(f'Incorrect split or session for {number}')
    (work / f'{number}.mp4').write_bytes(memoryview(payload)[:video_size])
    return json.loads(payload[-json_size:])


def normalize(reference):
    return re.sub('[^a-z0-9]', '', reference.lower())


def prepare(work, excludes):
    ids, prompts = set(), set()
    for path in excludes:
        for row in json.loads(path.read_text()):
            ids.add(row['id'])
            prompts.add(normalize(row['reference']))
    references = {}
    with concurrent.futures.ThreadPoolExecutor(2) as workers:
        catalogs = workers.map(lambda number: download(work, number), SESSIONS)
        for number, labels in zip(SESSIONS, catalogs):
            cues = []
            for key, row in labels.items():
                if not re.fullmatch('test_[0-9]{5}', key) or int(key[-5:]) // 50 != number - 1:
                    raise ValueError(f'Unexpected evaluation ID {key}')
                start, end = row['start'], row['end']
                text = normalize(row['transcript'])
                if not text or text in prompts or key in ids:
                    raise ValueError(f'Duplicate or previously used prompt {key}')
                if not .2 <= end - start <= 15 or (cues and start < cues[-1]['end'] - .001):
                    raise ValueError(f'Invalid or overlapping timing for {key}')
                ids.add(key)
                prompts.add(text)
                references[key] = row['transcript']
                # The native extractor never receives the expected text.
                cues.append(dict(id=key, start=start, end=end))
            if len(cues) != 50:
                raise ValueError(f'Incomplete session {number}')
            (work / f'{number}.cues').write_text(json.dumps(cues))
    return references


def extract(work, out, references, workers):
    lock = threading.Lock()
    rows = {}

    def run(number):
        cmd = ['nice', '-n', '8', work / 'extract', work / f'{number}.mp4',
               work / f'{number}.cues', out]
        with subprocess.Popen(cmd, stdout=subprocess.PIPE, text=True) as child:
            for line in child.stdout:
                report = json.loads(line)
                key = report['id']
                with lock:
                    if key in rows or key not in references:
                        raise ValueError(f'Unexpected native result {key}')
                    if 'error' not in report:
                        size = (out / f'{key}.gray').stat().st_size
                        if size != report['output_frames'] * 88 * 88:
                            raise ValueError(f'Incomplete crop {key}')
                    with (out / 'metrics.jsonl').open('a') as log:
                        log.write(line)
                    rows[key] = dict(id=key, reference=references[key])
                    # Publish only completed attempts so downstream readers
                    # can start work before every session has finished.
                    tmp = out / '.manifest.json'
                    tmp.write_text(json.dumps([rows[k] for k in sorted(rows)], indent=2))
                    tmp.replace(out / 'manifest.json')
                    if len(rows) % 25 == 0:
                        print(f'{len(rows)}/{len(references)} attempts', flush=True)
            if child.wait():
                raise RuntimeError(f'Native extractor failed for session {number}')

    with concurrent.futures.ThreadPoolExecutor(workers) as pool:
        list(pool.map(run, SESSIONS))
    if rows.keys() != references.keys():
        raise ValueError('Incomplete extraction')
    print(f"{len(list(out.glob('*.gray')))}/{len(rows)} usable clips")


def credit():
    return CREDIT + ''.join(f'session_{n:03d}  Cornell bitstream {row[0]}\n'
                            for n, row in SESSIONS.items())


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('out', type=Path)
    parser.add_argument('--workers', type=int, choices=(1, 2, 3), default=2)
    parser.add_argument('--exclude', action='append', type=Path, default=[], metavar='MANIFEST')
    args = parser.parse_args()
    if args.out.exists():
        parser.error('Use a new output directory')
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        build(work)
        references = prepare(work, args.exclude)
        args.out.mkdir(mode=0o700, parents=True)
        (args.out / 'SOURCE.txt').write_text(credit(), encoding='utf-8')
        extract(work, args.out, references, args.workers)
