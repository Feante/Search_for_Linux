# Search for Linux

An unofficial Linux port of [Search](https://github.com/driceroland/Search),
on Chromium (CEF) in a GTK 4 window. The plan and its reasoning are in
[`../LINUX-PORT.md`](../LINUX-PORT.md).

Early: one window, tabs, the field, back/forward/reload, private tabs, find,
zoom, the site card, Glass, and Chrome extensions. Not yet: history, pins,
spaces, sessions, passwords, Search's own blocker.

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

The build is an optimised (release) one. `./Linux/run.sh --debug` makes a
debug build, which is several times slower and only for chasing bugs.

`run.sh` downloads the pinned CEF build (about 340 MB, checked against its
SHA-1) into `Linux/.cef` and lays out `Linux/.run`: the binary, CEF's
libraries and resources, the Swift runtime, and the interface. The result
runs on the desktop directly; only building needs the toolbox.

## Settings

The gear at the foot of the column (or `Ctrl+,`) opens them. They are kept in
`~/.local/share/search-linux/settings.json`, and a file that is missing,
damaged or from another version just gives the defaults.

| Section | What it holds |
|---|---|
| Appearance | Theme (System, Light, Dark), Glass and its grain, start with the column folded |
| Search | Search engine (or your own address, with `%s` for the words), what a new tab opens, the zoom a page starts at |
| Performance | How Chromium draws, and the most often a page may redraw (30 to 144 fps) |

Everything applies at once except the graphics mode, which is read when
Search starts. Its card says so when the saved choice differs from the
running one. For a one-off, `SEARCH_GPU=0|1|2` overrides the setting.

Graphics modes: **GPU** (the default) has Chromium rasterize and composite on
the graphics card, and copies each finished frame to the window. **GPU, shared
frames** skips that copy by handing frames over as dmabufs; it is experimental
and shows a blank page on GNOME with CEF 158 (see `../LINUX-PORT.md`).
**Software** uses no graphics card at all.

## Performance notes

An idle Search used to keep one core at 100%. Chromium's own GLib source
(an unnamed idle source libcef attaches to the main context) reported itself
ready on every turn, so the main loop never slept: about 130,000 polls a
second with a zero timeout. Search drives CEF from its own pump and tick, so
`drop_chromium_glib_source` (`cef_shim.c`) detaches that source once CEF has
started (`SEARCH_KEEP_GLIB_SOURCE=1` keeps it, for comparing). Idle went from
100% to about 4% of a core. Together with the release build, this is most of
what made the first version feel slow.

When the desktop reports the window as minimised or covered, Search tells
Chromium to stop drawing until it is visible again.

Still open: GTK recomputes the window's blur region every frame on GTK 4.24
(`compute_background_blur`, about a tenth of the main thread's time while a
page animates). Asking the compositor for a fixed region ourselves does not
work: GTK 4.24 creates the window's `ext_background_effect_surface_v1` itself
when the surface is created, so a second one from Search is a protocol error,
GNOME Shell drops the connection ("WL: error in client communication"), and
Chromium's GTK log hook turns GDK's resulting fatal message into a silent
`_exit(0)`, so the window just vanishes. It would need a GTK change, or
getting hold of GTK's own proxy.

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

## Chrome extensions

The puzzle button at the top of the column lists them. Add one by pasting
its Chrome Web Store link or id there, by pressing **Add to Search** above the
tabs on its Web Store page, or with **Folder…** for an unpacked one (Chrome's
"Load unpacked"; **Reload** in its menu after each change). Store packages
are checked as upstream checks them (`Crx.swift`): the signature has to be
by the key the extension's id is made from.

CEF's windowless style, which Glass needs, has no extension system, so
Search has its own:

| Piece | Where |
|---|---|
| `search-extension://` (Chromium blocks `chrome-extension://` here; `chrome.runtime.getURL` hands out the new one) | `ext_shim.c`, `LinuxExtensions.serve` |
| Background service workers (classic and module) and MV2 background pages, as hidden pages that stay alive | `LinuxExtensions.startBackground`, `UI/ext/loader.js` |
| Content scripts and their CSS, `run_at`, `all_frames`, globs; one scope per extension | `UI/ext/loader.js` |
| `chrome.*`: runtime (messages, ports, onInstalled), storage (local, sync, session), i18n, tabs, scripting, action and popups, declarativeNetRequest, permissions, alarms, offscreen, notifications, windows, webNavigation, and the rest as harmless stand-ins | `UI/ext/chrome.js`, `LinuxExtensions.call` |
| declarativeNetRequest (static rulesets, dynamic and session rules), on every request | `LinuxDNR.swift` |

Tried: uBlock Origin Lite installed from the Web Store (its 19,000 rules
load and block ads and trackers, its popup works; its dashboard is untried)
and `Tests/fixtures/hello-extension`, which checks content script →
background messaging, storage, a network rule and a popup. The Web Store's
own Add to Search button is untried: the store sent the test to Google's
consent page first.

Not yet, or not the same as Chrome:

- **Content scripts share the page's JavaScript world.** CEF has no isolated
  worlds. The bridge to Search never touches the page, and what it uses is
  captured before any page script runs, but a page can still see a content
  script's DOM changes and globals it sets, and could disturb it.
- `web_accessible_resources` isn't enforced: any page can load files from an
  extension it knows the id of.
- No context menu entries, `cookies`, `downloads`, `history`, `bookmarks`,
  `userScripts`, `webRequest` (observing), native messaging, or messages
  between extensions. Calls to these answer with an error or nothing.
- Optional permissions are granted when asked, without a prompt.
- `scripting.executeScript` with `allFrames` runs in the main frame only.
- Private tabs never run extensions.

## For testing

| Variable | Does |
|---|---|
| `SEARCH_GLASS=compositor\|wallpaper\|off` | forces a glass mode |
| `SEARCH_DARK=1` / `0` | forces dark or light |
| `SEARCH_GPU=1` | asks CEF for GPU frames (dmabuf); not working yet, see LINUX-PORT.md |
| `SEARCH_OPEN=<url>` | opens that page in the first tab |
| `SEARCH_CARD=1` | opens the site card after 5 seconds |
| `SEARCH_SNAPSHOT=<file.png>` | saves what the window draws after `SEARCH_SNAPSHOT_AFTER` seconds (8), then quits |
| `SEARCH_LOAD_EXTENSION=<folder>` | loads that folder as an unpacked extension first |
| `SEARCH_INSTALL=<id or link>` | installs that extension from the Web Store |
| `SEARCH_POPUP=1` | opens the first extension's popup after 6 seconds |
| `SEARCH_UI_EVAL=<js>` | runs that in Search's interface after 5 seconds |
| `SEARCH_DEBUG_EXT=1` | logs every extension message, file served and request blocked |

`Tests/fixtures/hello-extension` with `SEARCH_OPEN=https://example.com/`
should show a green banner reading "background: pong (install, …) ·
network rule: blocked · storage: clicks=0".

## Layout

| Path | What |
|---|---|
| `Package.swift` | the Linux package, separate from upstream's, which stays untouched |
| `Sources/SearchLinux/Core/` | upstream files compiled as they are, by symlink into `../Sources/Search` |
| `Sources/SearchLinux/*.swift` | the app: window, tabs, shortcuts, the bridge to the interface |
| `Sources/SearchLinux/UI/` | the interface, HTML, drawn by CEF over the glass |
| `Sources/CShell/cef_shim.c` | CEF's C API behind a small interface for Swift |
| `Sources/CShell/ext_shim.c` | extensions' share of CEF: the scheme, the renderer loader, messages, the request filter |
| `Sources/SearchLinux/LinuxExtensions.swift`, `LinuxDNR.swift`, `UI/ext/` | the extension system |
| `Sources/CShell/search_view.c` | the GTK widget: draws CEF's frames, the glass, the blur; input; asking the desktop for blur |
| `Sources/CShell/protocols/` | generated Wayland protocol code (`wayland-scanner`) |
| `Sources/Shims/` | Apple module names (`CryptoKit`, `Combine`, `OSLog`) standing in for their Linux equivalents, so upstream's imports compile |
| `fetch-cef.sh`, `run.sh` | getting CEF, building and laying it out |
