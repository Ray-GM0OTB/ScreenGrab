# dmgbuild settings for the ScreenGrab installer window.
# Values passed in with -D on the command line arrive in `defines`.
import os.path

app = defines.get("app", "build/ScreenGrab.app")
appname = os.path.basename(app)

format = "UDZO"                 # compressed, read-only
filesystem = "HFS+"
files = [app]
symlinks = {"Applications": "/Applications"}
icon = defines.get("volicon")   # volume icon shown on the Desktop / in Finder's sidebar
hide_extension = [appname]

background = defines.get("background")
window_rect = ((200, 140), (660, 400))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
show_icon_preview = False
include_icon_view_settings = True
arrange_by = None
icon_size = 128
text_size = 13
label_pos = "bottom"
icon_locations = {
    appname: (165, 205),
    "Applications": (495, 205),
}
