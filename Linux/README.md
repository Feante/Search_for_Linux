# Search for Linux

An unofficial Linux port of [Search](https://github.com/driceroland/Search),
on Chromium (CEF) in a GTK 4 window. The plan and its reasoning are in
[`../LINUX-PORT.md`](../LINUX-PORT.md).

Early: one window, tabs, the field, back/forward/reload, private tabs, find,
zoom, the site card, and Glass. Not yet: history, pins, spaces, sessions,
passwords, the blocker, extensions, settings.

## Build and run (Fedora)

The build runs in a toolbox, so nothing is installed on the system itself:

```sh
toolbox create search-linux
toolbox run -c search-linux sudo dnf install -y swift-lang gtk4-devel \
    libsecret-devel zlib-devel sqlite-devel wayland-devel libX11-devel \
    wayland-protocols-devel plasma-wayland-protocols-devel
toolbox run -c search-linux ./Linux/run.sh --build-only
./Linux/.run/search
```

`run.sh` downloads the pinned CEF build (about 340 MB, checked against its
SHA-1) into `Linux/.cef` and lays out `Linux/.run`: the binary, CEF's
libraries and resources, the Swift runtime, and the interface. The result
runs on the desktop directly; only building needs the toolbox.

## Glass

Glass blurs what's behind the window, as on the Mac (Settings › Appearance ›
Window › Glass there; the switch at the foot of the column here). How the
blur is done depends on the desktop, and the label next to the switch says
which one is in use:

| Desktop | Blur |
|---|---|
| GNOME 49+ (Fedora 45), KDE Plasma 6, and others with `ext-background-effect-v1` | **Blurred by the desktop**: GTK 4.24 asks for it through the window's CSS `backdrop-filter` |
| KDE Plasma without that protocol | **Blurred by the desktop**, through KDE's own blur protocol (Wayland) or window property (X11) |
| Hyprland | **Blurred by the desktop**: it blurs see-through windows itself |
| Anything else | **Blurred wallpaper**: Search blurs the desktop's wallpaper itself |

Cards over the page (the site card, find) blur the page under them, drawn
by Search itself (`search_view.c`), as NSVisualEffectView does on the Mac.

## For testing

| Variable | Does |
|---|---|
| `SEARCH_GLASS=compositor\|wallpaper\|off` | forces a glass mode |
| `SEARCH_DARK=1` / `0` | forces dark or light |
| `SEARCH_GPU=1` | asks CEF for GPU frames (dmabuf); not working yet, see LINUX-PORT.md |
| `SEARCH_OPEN=<url>` | opens that page in the first tab |
| `SEARCH_CARD=1` | opens the site card after 5 seconds |
| `SEARCH_SNAPSHOT=<file.png>` | saves what the window draws after `SEARCH_SNAPSHOT_AFTER` seconds (8), then quits |

## Layout

| Path | What |
|---|---|
| `Package.swift` | the Linux package, separate from upstream's, which stays untouched |
| `Sources/SearchLinux/Core/` | upstream files compiled as they are, by symlink into `../Sources/Search` |
| `Sources/SearchLinux/*.swift` | the app: window, tabs, shortcuts, the bridge to the interface |
| `Sources/SearchLinux/UI/` | the interface, HTML, drawn by CEF over the glass |
| `Sources/CShell/cef_shim.c` | CEF's C API behind a small interface for Swift |
| `Sources/CShell/search_view.c` | the GTK widget: draws CEF's frames, the glass, the blur; input; asking the desktop for blur |
| `Sources/CShell/protocols/` | generated Wayland protocol code (`wayland-scanner`) |
| `Sources/Shims/` | Apple module names (`CryptoKit`, `Combine`, `OSLog`) standing in for their Linux equivalents, so upstream's imports compile |
| `fetch-cef.sh`, `run.sh` | getting CEF, building and laying it out |
