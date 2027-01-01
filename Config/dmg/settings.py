# dmgbuild settings. dmgbuild writes the Finder layout itself, without scripting Finder.
# scripts/lib/lipsync_build.py passes the app and this folder in `defines`.
import json
import os

here = defines["here"]  # noqa: F821
app = defines["app"]  # noqa: F821
with open(os.path.join(here, "layout.json")) as stream:
    layout = json.load(stream)

format = "ULFO"
filesystem = "HFS+"
files = [app]
symlinks = {"Applications": "/Applications"}
# dmgbuild joins background.png and background@2x.png into one Retina TIFF.
background = os.path.join(here, "background.png")
icon = os.path.join(app, "Contents/Resources/LipSync.icns")
if not os.path.isfile(icon):
    icon = None

# The rectangle includes the title bar. The background extends below the
# content area to cover macOS versions with a shorter title bar.
window_rect = ((200, 200), (layout["width"], layout["height"] + layout["titleBar"]))
default_view = "icon-view"
show_toolbar = False
show_sidebar = False
show_status_bar = False
show_pathbar = False
show_tab_view = False
arrange_by = None
icon_size = layout["iconSize"]
text_size = layout["textSize"]
label_pos = "bottom"
icon_locations = {
    os.path.basename(app): tuple(layout["app"]),
    "Applications": tuple(layout["applications"]),
}
