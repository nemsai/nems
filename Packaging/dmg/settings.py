# dmgbuild settings for the release DMG's window, used by scripts/release.sh:
#
#   dmgbuild -s Packaging/dmg/settings.py -D app=<Nems.app> -D background=<tiff> Nems <out.dmg>
#
# dmgbuild writes the window's layout (.DS_Store) itself, so it doesn't depend on
# scripting Finder, which on recent macOS saves the icon positions but drops the
# background picture and icon size.
#
# Positions are icon centers from the window's top left, and match
# scripts/make-dmg-background.swift, which draws the arrow between them.
import os.path

app = defines["app"]  # noqa: F821 (dmgbuild provides `defines`)
app_name = os.path.basename(app)

format = "UDZO"
filesystem = "HFS+"
files = [app]
symlinks = {"Applications": "/Applications"}
hide_extensions = [app_name]

background = defines["background"]  # noqa: F821
window_rect = ((200, 120), (660, 400))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False

icon_size = 128
text_size = 13
arrange_by = None
icon_locations = {
    app_name: (180, 190),
    "Applications": (480, 190),
}
