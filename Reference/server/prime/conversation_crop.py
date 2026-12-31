"""Low-memory public SoniSpeech cropper for a Linux training worker.

One Cropper per spawned process, reused across clips. Before spawning workers
call fetch_task(path) once. Decode each public interval with PyAV and pass a
list of VideoFrame objects and their strictly increasing absolute PTS seconds.
Only the 25 Hz source slots are sampled. Fit geometry on alternate slots and
warp the original Y plane directly to 88x88. No speech reader or GPU context.

    # Minimal Ubuntu GPU images also need the shared libraries below.
    apt-get install -y --no-install-recommends libgles2 libegl1 libgl1 libglib2.0-0
    pip install 'av==16.1.0' 'opencv-python-headless==4.11.0.86' 'numpy<2.3' absl-py flatbuffers matplotlib
    pip install --no-deps 'mediapipe==0.10.33'

Set OMP_NUM_THREADS, OPENBLAS_NUM_THREADS and MKL_NUM_THREADS to 1. Start with
three workers and one codec thread each on a six-CPU GPU host. The official
MediaPipe Face Landmarker task and digest match scripts/melder_eval.py.
"""
from hashlib import sha256
from pathlib import Path
import subprocess

import numpy as np

RECIPE = "soni-mediapipe-v1"
TASK = "https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/1/face_landmarker.task"
TASK_SHA = "64184e229b263107bc2b804c6625db1341ff2bb731874b0bcc2fe6544e0bc9ff"
TASK_SIZE = 3_758_596

# Eye corners and mouth corners in the Auto-AVSR 256-pixel mean face, in
# image order. Their least-squares similarity fit mirrors crop_replication.swift.
REFERENCE = np.array([92.522+94.369j, 112.772+94.944j, 145.525+94.535j,
                      166.677+93.566j, 107.168+157.196j, 152.193+156.987j])
CORNERS = [33, 133, 362, 263, 61, 291]
LIPS = [61, 185, 40, 39, 37, 0, 267, 269, 270, 409, 291, 375, 321, 405, 314, 17, 84, 181, 91, 146]
FULL_RANGE = np.clip(((np.arange(256) - 16) * 255 + 109) // 219, 0, 255).astype(np.uint8)


class TrackingError(ValueError):
    """Unusable public clip. Count this failure separately from setup errors."""


def _checked(data):
    if len(data) != TASK_SIZE or sha256(data).hexdigest() != TASK_SHA:
        raise ValueError("MediaPipe task size or SHA-256 mismatch")
    return data


def _task_bytes(path):
    if path.is_symlink() or not path.is_file() or path.stat().st_size != TASK_SIZE:
        raise ValueError("Invalid Face Landmarker task file")
    return _checked(path.read_bytes())


def fetch_task(path):
    """Prepare the fixed public non-pickle task once, before launching workers."""
    path = Path(path)
    if path.exists() or path.is_symlink():
        _task_bytes(path)
    else:
        data = subprocess.check_output(["curl", "--disable", "--fail", "--silent", "--show-error",
                                       "--max-time", "90", "--max-filesize", str(TASK_SIZE), TASK])
        _checked(data)
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        with path.open("xb") as f:
            f.write(data)
    return path


def timeline(times):
    """Current Swift FrameTimeline tie handling. Require all 25 Hz slots for training."""
    times = np.asarray(times, dtype=np.float64)
    if (times.ndim != 1 or len(times) < 5 or not np.isfinite(times).all()
            or np.any(np.diff(times) <= 0) or times[-1] - times[0] >= 15):
        raise TrackingError("invalid_timestamps")
    micros = np.floor((times - times[0]) * 1_000_000 + .5).astype(np.int64)
    slots, source = np.unique((micros + 20_000) // 40_000, return_index=True)
    if not 5 <= len(slots) <= 375 or slots[-1] != len(slots) - 1:
        raise TrackingError("missing_or_excess_slots")
    return source


def transforms(indices, anchors, count):
    """Interpolate landmarks only. Preserve head translation in the 13-frame fit."""
    if (len(indices) < 3 or indices[0] > 2 or indices[-1] < count-3
            or np.max(np.diff(indices)) > 5):
        raise TrackingError("tracking_gap")
    # Columns are six stable corners, centroid of the lip outline and face mean.
    xy = np.asarray(anchors, dtype=np.complex128)
    eyes = (xy[:, 2:4].mean(axis=1) - xy[:, :2].mean(axis=1)).real
    if not np.isfinite(xy).all() or np.any(eyes < 32):
        raise TrackingError("invalid_landmarks")
    if (np.any(abs(np.diff(xy[:, 7])) > .5 * eyes[:-1])
            or np.any(abs(np.diff(eyes)) > .25 * eyes[:-1])):
        raise TrackingError("unstable_track")
    ticks = np.arange(count)
    values = np.stack([np.interp(ticks, indices, col) for col in xy.T], axis=1)
    radius = np.minimum(6, np.minimum(ticks, count - 1 - ticks))
    prefix = np.vstack((np.zeros((1, 8)), values.cumsum(axis=0)))
    smooth = (prefix[ticks + radius + 1] - prefix[ticks - radius]) / (2 * radius[:, None] + 1)
    center = smooth[:, 6] + values[:, 7] - smooth[:, 7]
    ref = REFERENCE - REFERENCE.mean()
    scale = (smooth[:, :6] @ ref.conj()) / np.vdot(ref, ref).real
    if np.any(scale.real <= 0) or np.any(abs(scale.imag) > .6 * scale.real):
        raise TrackingError("invalid_pose")
    return center, scale


def matrices(center, scale, width, height):
    """Map output pixel centers into source coordinates, without edge padding."""
    a, b = scale.real, scale.imag
    radius = 43.5 * (abs(a) + abs(b))
    if (np.any(center.real - radius < 0) or np.any(center.real + radius >= width - 1)
            or np.any(center.imag - radius < 0) or np.any(center.imag + radius >= height - 1)):
        raise TrackingError("crop_out_of_bounds")
    return np.stack((a, -b, center.real - 43.5*(a-b),
                     b, a, center.imag - 43.5*(a+b)), axis=1).reshape(-1, 2, 3)


def quality(pixels):
    """Detect black intervals and static output without consulting transcript length."""
    core = pixels[:, 25:63, 15:73].astype(np.float32)
    contrast = core.std(axis=(1, 2))
    motion = float(np.mean(np.abs(np.diff(core, axis=0))))
    if float(contrast.min()) < 3 or motion < .5:
        raise TrackingError("flat_or_static_crop")
    return dict(luma=round(float(core.mean()), 3), contrast=round(float(contrast.mean()), 3),
                motion=round(motion, 3))


class Cropper:
    def __init__(self, task_path):
        raw = _task_bytes(Path(task_path))
        import av
        import cv2
        import mediapipe as mp
        from mediapipe.tasks.python import vision
        cv2.setNumThreads(1)
        self.cv = cv2
        self.mp = mp
        self.reformat = av.video.reformatter.VideoReformatter()
        # IMAGE mode carries no previous-face state across separate recordings.
        options = vision.FaceLandmarkerOptions(
            base_options=mp.tasks.BaseOptions(model_asset_buffer=raw), num_faces=2)
        self.detector = vision.FaceLandmarker.create_from_options(options)
        self.last_report = {}

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def close(self):
        self.detector.close()

    def _anchor(self, frame, width, height):
        w, h = 512, round(512 * height / width)
        if isinstance(frame, np.ndarray):
            preview = self.cv.resize(frame, (w, h), interpolation=self.cv.INTER_AREA)
        else:
            preview = self.reformat.reformat(frame, width=w, height=h, format="rgb24",
                                             interpolation="FAST_BILINEAR").to_ndarray()
        image = self.mp.Image(image_format=self.mp.ImageFormat.SRGB, data=np.ascontiguousarray(preview))
        faces = self.detector.detect(image).face_landmarks
        if len(faces) > 1:
            raise TrackingError("multiple_faces")
        if not faces:
            return None
        points = np.asarray([complex(p.x * width, p.y * height) for p in faces[0]])
        return np.r_[points[CORNERS], points[LIPS].mean(), points.mean()]

    def _render(self, frame, matrix):
        cv = self.cv
        if isinstance(frame, np.ndarray):
            pixels = cv.warpAffine(frame, matrix, (88, 88), flags=cv.INTER_LINEAR | cv.WARP_INVERSE_MAP)
            return cv.cvtColor(pixels, cv.COLOR_RGB2GRAY)
        # The original 1080p luma plane stays in the decoder. Respect row padding.
        plane = frame.planes[0]
        y = np.ndarray((frame.height, frame.width), dtype=np.uint8, buffer=plane,
                       strides=(plane.line_size, 1))
        pixels = cv.warpAffine(y, matrix, (88, 88), flags=cv.INTER_LINEAR | cv.WARP_INVERSE_MAP)
        if frame.color_range == 2 or frame.format.name == "yuvj420p":
            return pixels
        # The Cornell yuv420p streams may omit an explicit range tag.
        return cv.LUT(pixels, FULL_RANGE)

    def crop(self, frames, times):
        """One utterance, [start, end). Input is PyAV 8-bit YUV or uint8 RGB."""
        self.last_report = dict(source_frames=len(frames))
        try:
            return self._clip(frames, times)
        except TrackingError as error:
            self.last_report["failure"] = str(error)
            raise

    def _clip(self, frames, times):
        if len(frames) != len(times):
            raise TrackingError("timestamp_count")
        source = timeline(times)
        selected = [frames[i] for i in source]
        first = selected[0]
        if isinstance(first, np.ndarray):
            if (first.ndim != 3 or first.shape[2] != 3 or any(
                    not isinstance(f, np.ndarray) or f.shape != first.shape or f.dtype != np.uint8 for f in selected)):
                raise ValueError("Expected uniform uint8 RGB frames")
            height, width = first.shape[:2]
        else:
            width, height = first.width, first.height
            if any((f.width, f.height) != (width, height) or f.rotation != 0
                   or f.format.name not in ("yuv420p", "yuvj420p", "nv12") for f in selected):
                raise ValueError("Expected constant upright 8-bit YUV frames")
        indices, anchors = [], []
        probes = list(range(0, len(source), 2))
        if probes[-1] != len(source) - 1:
            probes.append(len(source) - 1)
        self.last_report.update(probes=len(probes), frames=len(source))
        for i in probes:
            point = self._anchor(selected[i], width, height)
            if point is not None:
                indices.append(i)
                anchors.append(point)
        self.last_report["detections"] = len(anchors)
        if len(anchors) < .8 * len(probes):
            raise TrackingError("low_coverage")
        center, scale = transforms(indices, anchors, len(source))
        warp = matrices(center, scale, width, height)
        pixels = np.stack([self._render(f, m) for f, m in zip(selected, warp, strict=True)])
        self.last_report.update(quality(pixels))
        return pixels.tobytes()
