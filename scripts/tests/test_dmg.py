import json
from pathlib import Path
import runpy
import struct
import sys
import unittest
import zlib

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import lipsync_build as lb  # noqa: E402

FOLDER = lb.ROOT / "Config" / "dmg"
LAYOUT = json.loads((FOLDER / "layout.json").read_text())


def read_png(path):
    """Returns (width, height, pixel) for an 8-bit RGB or RGBA PNG."""
    data = Path(path).read_bytes()
    at, idat = 8, b""
    while at < len(data):
        size, kind = struct.unpack(">I4s", data[at:at + 8])
        body = data[at + 8:at + 8 + size]
        if kind == b"IHDR":
            width, height, depth, color = struct.unpack(">IIBB", body[:10])
            assert depth == 8 and color in (2, 6)
            step = 3 if color == 2 else 4
        elif kind == b"IDAT":
            idat += body
        at += size + 12

    def pixel(x, y):
        raw, stride = zlib.decompress(idat), width * step
        prev = bytearray(stride)
        for row in range(y + 1):
            start = row * (stride + 1)
            mode, line = raw[start], bytearray(raw[start + 1:start + 1 + stride])
            for i in range(stride):
                a = line[i - step] if i >= step else 0
                b, c = prev[i], prev[i - step] if i >= step else 0
                if mode == 1:
                    line[i] = (line[i] + a) & 255
                elif mode == 2:
                    line[i] = (line[i] + b) & 255
                elif mode == 3:
                    line[i] = (line[i] + (a + b) // 2) & 255
                elif mode == 4:
                    p = a + b - c
                    near = min((abs(p - a), 0, a), (abs(p - b), 1, b), (abs(p - c), 2, c))[2]
                    line[i] = (line[i] + near) & 255
            prev = line
        return tuple(prev[x * step:x * step + 3])
    return width, height, pixel


def luminance(rgb):
    r, g, b = (v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4 for v in (c / 255 for c in rgb))
    return 0.2126 * r + 0.7152 * g + 0.0722 * b


class DmgTests(unittest.TestCase):
    def test_background_sizes(self):
        for scale, name in ((1, "background.png"), (2, "background@2x.png")):
            width, height, _ = read_png(FOLDER / name)
            self.assertEqual((width, height), (LAYOUT["width"] * scale, (LAYOUT["height"] + LAYOUT["bleed"]) * scale))

    def test_labels_readable_in_black_and_white(self):
        _, _, pixel = read_png(FOLDER / "background.png")
        for key in ("app", "applications"):
            x, y = LAYOUT[key]
            light = luminance(pixel(x, y + LAYOUT["labelOffset"]))
            self.assertGreater(1.05 / (light + 0.05), 4.0)
            self.assertGreater((light + 0.05) / 0.05, 4.0)

    def test_settings(self):
        s = runpy.run_path(str(FOLDER / "settings.py"),
                           init_globals={"defines": {"here": str(FOLDER), "app": "/x/LipSync Lab.app"}})
        self.assertEqual(s["icon_locations"], {"LipSync Lab.app": tuple(LAYOUT["app"]),
                                               "Applications": tuple(LAYOUT["applications"])})
        self.assertEqual(s["symlinks"], {"Applications": "/Applications"})
        self.assertFalse(s["show_toolbar"] or s["show_sidebar"] or s["show_status_bar"])
        self.assertTrue(Path(s["background"]).is_file())

    def test_command(self):
        cmd = [str(c) for c in lb.dmg_command("/x/LipSync.app", "/y/out.dmg", "LipSync")]
        self.assertIn(str(FOLDER / "requirements.txt"), cmd)
        self.assertEqual(cmd[-2:], ["LipSync", "/y/out.dmg"])
        self.assertIn("--hash=sha256:", (FOLDER / "requirements.txt").read_text())


if __name__ == "__main__":
    unittest.main()
