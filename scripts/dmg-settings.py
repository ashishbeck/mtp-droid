# dmgbuild settings for scripts/make-dmg.sh: the app on the left, an Applications shortcut on the right.
# Paths are relative to the repository root, where make-dmg.sh runs dmgbuild.
files = ["build/MTPdroid.app"]
symlinks = {"Applications": "/Applications"}
icon = "assets/AppIcon.icns"  # the disk's own icon in Finder and on the desktop

format = "ULFO"  # LZFSE-compressed, readable on every macOS the app supports
window_rect = ((200, 200), (560, 320))
default_view = "icon-view"
icon_size = 128
text_size = 13
icon_locations = {"MTPdroid.app": (140, 156), "Applications": (420, 156)}  # the arrow in dmg-background.svg sits between them
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
background = "assets/dmg-background.png"  # dmgbuild adds the @2x file next to it for Retina screens
