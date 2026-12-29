"""Finder layout for dmgbuild. All paths come from the private staging directory."""

from pathlib import Path

# dmgbuild injects -D arguments into this namespace.
root = Path(globals()["defines"]["stage"])
app = root / "Sightline.app"
files = [str(app)]
symlinks = {"Applications": "/Applications"}
icon = str(app / "Contents" / "Resources" / "Sightline.icns")
background = str(root / "install.png")
window_rect = ((180, 180), (624, 372))
icon_locations = {"Sightline.app": (160, 192), "Applications": (464, 192)}
icon_size = 112
text_size = 14
format = "ULFO"
filesystem = "HFS+"
