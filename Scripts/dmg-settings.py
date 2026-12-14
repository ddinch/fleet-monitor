# Layout in Finder points, measured from the top left of the content area.
files = ["build/Fleet Monitor.app"]
symlinks = {"Applications": "/Applications"}
badge_icon = "build/Fleet Monitor.app/Contents/Resources/Fleet.icns"
background = "build/Installer.png"
window_rect = ((160, 140), (720, 468))
icon_locations = {
    "Fleet Monitor.app": (180, 188),
    "Applications": (540, 188),
    # Keep Finder metadata outside the scene even with Show Hidden Files on.
    ".background.tiff": (150, 690),
    ".VolumeIcon.icns": (360, 690),
    ".DS_Store": (570, 690),
}
icon_size = 120
text_size = 14
show_icon_preview = False
format = "UDZO"
filesystem = "HFS+"
