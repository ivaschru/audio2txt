"""Finder icon view settings for the drag-to-install image."""

from pathlib import Path

application = Path(defines["app"])
files = [str(application)]
symlinks = {"Applications": "/Applications"}
badge_icon = str(application / "Contents" / "Resources" / "Audio2TXT.icns")

format = "ULMO"
background = defines["background"]
window_rect = ((150, 150), (596, 306))
show_status_bar = False
show_toolbar = False
show_sidebar = False
show_pathbar = False

# Finder displays live icons, so the app and shortcut remain keyboard
# accessible and respond to Drag or Copy as they do on any mounted volume.
default_view = "icon-view"
arrange_by = None
icon_size = 82
text_size = 13
icon_locations = {"Audio2TXT.app": (151, 168), "Applications": (445, 168)}
