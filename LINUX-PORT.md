# Search on Fedora: a port plan

Status: plan only, no code yet. Written 2026-11-29. Revised the same day:
the Linux app doesn't have to use WebKit; this is a fork of
[driceroland/Search](https://github.com/driceroland/Search); the larger
download is fine; and the Linux app should match the Mac app as closely as
it can.

**The goal is parity.** Every feature in the README's "What it does" list
gets a Linux version that looks and works the same way. A feature is
dropped only where Linux, or being a fork, makes it impossible, and the
"Apple services" table below says why for each of those.

## Where it stands (2026-11-29)

A first working Linux app is in `Linux/` (see `Linux/README.md`): a GTK 4
window drawing windowless CEF 158, an HTML interface copying the Mac
column, tabs, private tabs, find, zoom, the site card, and Glass. Running on
Fedora 45 (GNOME, Wayland). Found on the way:

- **Windowless means Alloy, and Alloy has no Chrome extensions**, and it
  blocks `chrome-extension://` outright. Search now has an extension system
  of its own (`Linux/README.md`, "Chrome extensions"): its own scheme,
  background workers as hidden pages, content scripts through a loader run
  in every new page context, the `chrome.*` API answered by Swift, and
  declarativeNetRequest. uBlock Origin Lite installs from the Web Store and
  works. The gaps that remain are listed in the README; the one that
  matters most is that content scripts share the page's world, since CEF has
  no isolated worlds.
- **GNOME blurs behind windows now.** GNOME 49+ offers
  `ext-background-effect-v1`, and GTK 4.24 requests it itself for a window
  whose CSS has `backdrop-filter`. Requesting it a second time from our own
  code is a protocol error that drops the connection, so on GTK 4.24+ the
  CSS does it; KDE's protocol and the wallpaper fallback cover the rest.
- **GPU frames don't work yet.** With shared textures on, CEF 158's GPU
  process can't allocate the buffers on GNOME Wayland ("Unable to allocate
  frame… OOM?"), so frames are copied through memory for now. Fine on one
  screen; worth fixing for 4K and video.
- **Upstream's model isn't separable yet.** History, sessions, pins, spaces
  and sync merging all depend on `Store`, `Disk`, `Address`, `Space` and
  `Profile`, which live in files that also hold AppKit code. Only 9 files
  compile on their own today (`Linux/Sources/SearchLinux/Core`). Step 1
  below is still the real work: moving those types into files of their own,
  as small upstream pull requests.

## The short version

Search can't be made to build on Linux with small fixes. Of its ~209k lines
of Swift, the interface (AppKit + SwiftUI, ~180 files each) and the browser
core (Apple's `WebKit` framework, 108 files) only exist on macOS. A Fedora
Search means:

1. **Splitting out a platform-neutral core** that both apps share (history,
   bookmarks, sessions, sync merge, imports, the address field's logic, the
   blocker's rules).
2. **Building a new Linux app on Chromium through CEF** (the Chromium
   Embedded Framework, which Spotify, Steam and many others are built on),
   written in Swift against CEF's C API.
3. **Replacing each Apple service with the closest Linux equivalent**
   (Keychain, iCloud, Translation, and so on), and dropping only the few
   that have none. Each one is listed below.

The Mac app stays the way it is, on WebKit. The port only adds to it.

## Working as a fork

Upstream keeps moving (`CHANGELOG.md` is 550 KB), and the Linux app has to
keep up with it to stay at parity. So the fork is set up to take upstream's
changes with as few merge conflicts as possible:

- **Get git in place first.** This folder isn't a git repository yet. Clone
  the fork, add `https://github.com/driceroland/Search.git` as the
  `upstream` remote, and merge `upstream/main` regularly.
- **Leave upstream's files alone wherever possible.** New code goes in new
  folders (`Sources/SearchCore`, `Sources/SearchLinux`,
  `Sources/SearchRenderer`, `Linux/`). The shared core doesn't move
  upstream's files. `Sources/SearchCore` holds **symlinks** to the files in
  `Sources/Search` (SwiftPM follows them), so upstream's edits reach Linux
  on the next merge with nothing to resolve.
- **Keep the edits to upstream files small.** Some upstream files will need
  `#if canImport(CryptoKit)`-style changes to compile on Linux. Keep each
  one small, and offer them upstream as pull requests. If they're accepted,
  the fork stops carrying them.
- **Keep a parity checklist.** `Linux/PARITY.md` lists each upstream
  feature and its Linux status. After each upstream merge, read the new
  `CHANGELOG.md` entries and add whatever they bring to the list.
- **Licence and name.** Upstream is MIT, so a fork and a Linux version are
  fine as long as `LICENSE` keeps Office Commun's copyright notice. The
  Linux build shouldn't present itself as Office Commun's: it needs its own
  app ID (not `com.officecommun.search`) and an "unofficial Linux port"
  line in About.
- **Upstream's own servers.** `OptIn.swift` sends sign-ups to
  searchbrowser.app, and `Updater.swift` downloads builds signed by Office
  Commun. The Linux build turns both off, so it never speaks for upstream or
  installs Mac builds.

## Choosing the engine

The Linux app has to embed a different engine whichever one we pick, so
staying with WebKit gains nothing. The options:

| Engine | Chrome extensions | Wayland | Size | Notes |
|---|---|---|---|---|
| **CEF, Chrome style** (recommended) | Yes, from the Chrome Web Store | Yes, through Ozone | ~250 MB installed | Chromium's site compatibility, DevTools, PDF viewer and video picture-in-picture all come with it. C API, so Swift can call it. |
| WebKitGTK 6.0 | No API for them | Yes | ~0 extra (in the GNOME runtime) | Closest to the Mac app. Extensions would mean writing our own runtime. |
| Qt WebEngine | Limited | Yes | ~200 MB | Also Chromium, but the whole interface would have to be Qt (C++/QML). |
| Electron | A subset of the APIs | Yes | ~250 MB | Also Chromium, but the app would be JavaScript, and none of the Swift core could be reused. |
| Servo | No | Yes | Small | Its embedding API is young and too many sites still break for daily use. |
| Gecko (Firefox) | — | — | — | Has no supported way to embed it. |

**Why CEF:** Chromium's site compatibility, DevTools and PDF viewer, and an
engine that can render windowless, which the blur needs. (CEF's Chrome
style would also load Chrome extensions itself, but only for windowed
browsers; see "Where it stands".) We also
get Chromium's own DevTools, which means the 73k lines of `Sources/DevTools*`
don't need porting.

**What it costs:**

- **Size.** The Linux app is about 250 MB, against about 14 MB on the Mac.
  Accepted.
- **Security updates.** Chromium has security releases every few weeks, and
  Search would have to move to each new CEF build and ship it soon after.
  That's a lasting release chore, not something done once. Flatpak makes the
  shipping part easy; the rebuild and testing still has to happen each time.
- **Two engines.** The page scripts (reader mode, hide-element, forms, find)
  have to work in both WebKit and Chromium. Mostly they already will, but
  each needs testing in both.

Check before committing: which CEF branch is current, how far its Chrome
style supports extensions and Wayland at that point, and whether its
licence terms (BSD, plus Chromium's third-party notices) fit
`THIRD_PARTY_NOTICES.md`.

## What carries over

About 50 files in `Sources/Search` import nothing beyond Foundation, Security,
CryptoKit, SQLite and Compression. With small changes they can be compiled
into a shared `SearchCore` target that also builds on Linux. They stay where
they are, linked in by symlink (see "Working as a fork"):

| Area | Files |
|---|---|
| Address field and search | `AddressCommands`, `Engine`, `EngineSuggest`, `Keyword`, `Fuzzy`, `SiteSearch`, `Registrable`, `EmailTypo` |
| History, pins, sessions | `History`, `Pins`, `PinFolders`, `BrowserPinFolders`, `Session`, `Split`, `TabGroup`, `Closing`, `AtRest`, `MovePicked`, `Twins` |
| Bookmarks and import | `BookmarksFile`, `Import`, `ImportArc`, `ImportFile`, `ImportGeckoTabs`, `ImportRecord`, `ImportSession`, `ImportSidebars`, `ImportWebKit`, `ImportZen` |
| Sync logic | `SyncMerge`, `SyncDefault` (the merging, not the iCloud transport) |
| Text | `Markdown`, `PageOutline`, `LocalText`, `DateOrder` |
| Extensions (packaging) | `Crx` (reading and checking `.crx` files; CEF installs them, but our own checks still apply) |
| AI | `AI`, `AIClient`, `AIEngine`, `AISignIn` |
| Themes data | `DuskColours` |

Also portable: the injected JavaScript (reader mode, hide-element, page find,
forms), `Engine/search-ai-engine.cpp`, and `search-mcp`.

What blocks those files today, and the Linux replacement for each:

| macOS dependency | On Linux |
|---|---|
| `CryptoKit` | `swift-crypto` (`import Crypto`, same API) |
| `Security` (SecItem, SecKey) | libsecret for stored secrets, swift-crypto for keys |
| `Combine` | OpenCombine, or swap to `AsyncStream` / observation |
| `CommonCrypto` | swift-crypto (PBKDF2 and AES are in `_CryptoExtras`) |
| `Compression` | zlib or lz4 through a system-library target |
| `SQLite` module | the same SQLite, as a `systemLibrary` target (`sqlite-devel`) |
| `Darwin` | `Glibc` behind `#if canImport` |
| `OSLog` | `swift-log`, or a thin wrapper that prints to the journal |
| `~/Library/Application Support/Search` | `$XDG_DATA_HOME/search` (`~/.local/share/search`), with config in `$XDG_CONFIG_HOME` |

## What has to be rewritten

Everything else, about 180 files (~115k lines in `Sources/Search`). Most of
it is window chrome: the tab bar and sidebar (`TabBar`, `Side`, `Pins` views,
`TabDrag`, `Spaces`), the omnibox (`Omnibox`, `AddressLine`), panels
(bookmarks, history, downloads), settings (`Settings` and its pages), the
welcome and what's-new screens, split view, and the find bar.

The two biggest files hold most of the logic that matters, and that logic
should be pulled apart from the AppKit code before porting, not after:

- `Browser.swift` (11,089 lines): window, tab model, commands, navigation.
- `Tab.swift` (4,292 lines): one tab's web view, its delegates, sleep and wake.

**DevTools (`Sources/DevTools*`, ~73k lines):** don't port this. Chromium's
DevTools come with CEF.

## How to draw the interface

The Mac app has two kinds of blur, and the Linux app needs both:

- **Glass, behind the window** (`Glass.swift`, Settings › Appearance ›
  Window › Glass): the window's ground lets the desktop and other windows
  through, blurred, under the space's tint and a grain. The page itself stays
  opaque.
- **Blur inside the window**: the site card, menus and Liquid tabs
  (`SiteCard.swift`, `LiquidTab.swift`) blur whatever page is under them.

Neither works if CEF owns the window: a page in its own CEF view can't be
blurred by another view drawn over it, and CEF doesn't reliably make its
windows transparent on Linux. So **Search draws the window itself, and CEF
only renders**:

- **The window is GTK4**, with a transparent background. GTK handles
  Wayland and X11, input methods, drag and drop, the clipboard and the
  portals.
- **CEF runs windowless** (its off-screen rendering mode). Each browser
  (the page, each split pane, and Search's own interface) hands over its
  frames, and Search puts them into the GTK window as textures. With GPU
  rendering on, CEF hands over the frames as GPU buffers (dmabuf), which GTK
  4.14+ shows without copying them (`GdkDmabufTexture`). Check that the CEF
  branch used supports accelerated off-screen rendering on Linux; without it,
  frames are copied through the CPU, which works but costs speed on
  high-resolution screens.
- **Search's interface is HTML**, in its own windowless CEF browser with a
  transparent background: the tab list, address field and panels as local
  HTML/CSS/JS served through a custom scheme, talking to Swift through
  `CefMessageRouter`. It copies the Mac app's look on purpose.
- **Blur inside the window comes from GTK.** Search composes the frame
  itself, so it can blur the page under a card or menu with GTK's own blur
  node (`gtk_snapshot_push_blur`), clipped to the card's shape, then draw
  the card's tint and grain over it. That's the same stack as the Mac's
  `NSVisualEffectView` and matches it closely.
- **Glass behind the window is asked of the desktop.** Only the compositor
  can see what's behind the window, so Search marks the window's ground as
  transparent and asks the compositor to blur behind it:

  | Desktop | How |
  |---|---|
  | KDE Plasma (Wayland) | the `org_kde_kwin_blur` protocol, or `ext-background-effect-v1` where offered, on the window's `wl_surface` (from `gdk_wayland_surface_get_wl_surface`) |
  | KDE Plasma (X11) | the `_KDE_NET_WM_BLUR_BEHIND_REGION` window property |
  | Hyprland, and other compositors with blur | they blur transparent windows themselves, or through `ext-background-effect-v1` |
  | GNOME (Fedora's default) | GNOME has no way for an app to ask for blur. With the *Blur my Shell* extension, its application blur does it. Without it, Search falls back to the wallpaper (below). |

- **The fallback, so Glass always looks like Glass:** where the compositor
  can't blur, Search blurs the desktop wallpaper itself and draws it as the
  window's ground, under the same tint and grain, the way Windows 11 draws
  Mica. It reads GNOME's wallpaper setting (`org.gnome.desktop.background`,
  light and dark) and watches it for changes. Wayland doesn't tell an app
  where its window is, so the wallpaper can't line up exactly with the
  desktop. Under that much blur the difference doesn't show. Other windows
  don't show through, only the wallpaper.

Settings › Appearance › Window › Glass on Linux says which of these is in
use ("Blurred by KDE", "Blurred wallpaper") so nobody wonders why it looks
different between desktops.

What windowless rendering costs, to plan for in the prototype (step 3):

- **Input is forwarded by hand.** Mouse, scroll, keyboard, touchpad pinch
  and swipe, and input methods (`CefBrowserHost::ImeSetComposition`) all go
  from GTK to CEF in Swift. IME and drag and drop are the parts most often
  broken in windowless CEF apps, so test them early with a Japanese or
  Chinese input method.
- **Accessibility.** In windowless mode CEF doesn't publish the page to
  screen readers itself. Search has to pass CEF's accessibility tree on to
  AT-SPI (CEF hands it over through `CefAccessibilityHandler`). This is real
  work, and it's needed for parity with the Mac's VoiceOver support.
- **Popups** (`<select>` lists, date pickers) arrive as separate frames and
  are drawn by Search in the right place.

For parity, the interface copies the Mac app's look: the same layout,
spacing, type sizes, colours (`Design.swift`, `DuskColours`), themes and
motion, so someone who knows Search on the Mac finds everything in the same
place. Side-by-side screenshots of the two apps are the test. Keyboard
shortcuts change in one way: `⌘` becomes `Ctrl` throughout, as Chrome and
Firefox do on Linux. Where that clashes with a shortcut Linux keeps for
itself, the Linux shortcuts page says what replaced it.

It won't look like a GNOME (libadwaita) app. That's acceptable for a
browser; Chrome and Firefox don't either.

## Engine API mapping

| Search on macOS (WebKit) | CEF |
|---|---|
| `WKWebView` | a windowless `CefBrowser`, its frames drawn into the GTK window |
| `WKWebViewConfiguration`, data store | `CefRequestContext` (one per profile, its own cache path) |
| Private tab's own cookie jar | a `CefRequestContext` with no cache path (in memory) |
| `WKUserScript` | JavaScript run in `CefRenderProcessHandler::OnContextCreated`, or `Page.addScriptToEvaluateOnNewDocument` over the DevTools protocol |
| `WKScriptMessageHandler` | `CefMessageRouter` (JavaScript ↔ browser process) |
| `WKContentRuleList` (`Shield.swift`) | No equivalent. Block in `CefResourceRequestHandler::OnBeforeResourceLoad` using a filter engine (`adblock-rust`, Brave's, through its C API) with the same lists. Hiding elements stays in the injected scripts. |
| `WKNavigationDelegate`, `WKUIDelegate` | `CefLoadHandler`, `CefRequestHandler::OnBeforeBrowse`, `CefLifeSpanHandler::OnBeforePopup`, `CefJSDialogHandler` |
| `WKDownload` | `CefDownloadHandler` |
| `evaluateJavaScript` | `CefFrame::ExecuteJavaScript`, with results returned through the message router |
| Snapshots (capture, tab previews) | the last frame CEF handed over; `Page.captureScreenshot` over the DevTools protocol for whole pages |
| Find in page | `CefBrowserHost::Find` |
| Client certificates | `CefRequestHandler::OnSelectClientCertificate` |
| Proxy (`Proxy.swift`) | the request context's `proxy` preference |
| `WKWebExtension` (Chrome extensions) | Chrome style loads them itself; most of `Extension*.swift` isn't needed |
| Picture in picture (`NativePiP`) | Chromium's own video picture-in-picture. On Wayland it can't be kept above other apps. |
| Passkeys | Chromium's WebAuthn: security keys, and phones over the hybrid (QR code) flow. Linux has no built-in platform authenticator. |
| Web Inspector | Chromium DevTools (`CefBrowserHost::ShowDevTools`) |
| Agent tools (`AgentControl`, `PageHands`) | The DevTools protocol (`Input.dispatchMouseEvent`, `Accessibility.getFullAXTree`), which is a better fit than the Mac's approach |

CEF runs pages in separate renderer processes, and scripts that have to run
before the page does need code in the renderer. So Search on Linux is two
executables: the app, and a small renderer helper (also Swift) that CEF
starts.

**Swift and CEF:** call CEF's C API (`include/capi`) through a SwiftPM
`systemLibrary` or binary target, with a hand-written Swift wrapper that
handles its reference counting. Swift's C++ interop could use CEF's C++ API
instead, but `CefRefPtr` and virtual handler classes are where that interop
is weakest.

## Apple services

| Feature | Plan for Linux |
|---|---|
| Passwords (Keychain) | Keep Search's own password manager, storing in libsecret (GNOME Keyring / KWallet through the Secret Service API). Turn Chromium's built-in password saving off, so there's only one. |
| Apple Passwords app | Drop it. Apple has no Linux version and no API for it. |
| Import from Chrome/Brave/Edge | Their Linux profiles live under `~/.config/<browser>`. Chromium on Linux encrypts saved passwords with a key it keeps in libsecret ("Chrome Safe Storage"), so `Import.swift` needs a Linux code path for that. |
| iCloud sync (`ICloudSync`) | None on Linux, decided. Linux can't sync with upstream's Mac app anyway: its records live in Office Commun's iCloud container (`iCloud.com.officecommun.search`), which only their developer account can reach. Settings › General leaves the Sync switch out. `SyncMerge` is still compiled into the core, so a transport can be added later without new merge logic. |
| Handoff | Drop it. It's Apple's own protocol between Apple devices. |
| Updater (`Updater.swift`) | Turned off on Linux. Updates come from the package (Flatpak or RPM), with a notice like `UpdateNotice` when a new one is installed. |
| News by email (`OptIn.swift`) | Turned off. It signs people up with upstream's servers. |
| Notifications | Chromium shows web notifications itself; the app's own go through the notification portal |
| Global hotkey (`HotKey`, Carbon) | The GlobalShortcuts portal (Wayland). Not every desktop supports it. |
| Media keys | Chromium answers MPRIS already |
| Sharing | Copy link, email (`mailto:`) and "Send to device" through KDE Connect / GSConnect where installed. Linux has no shared share menu like macOS has. |
| AppleScript (`Search.sdef`, `Scripting`) | A D-Bus interface with the same commands as `Search.sdef` |
| Keep selected sites awake, sleeping tabs | The same logic, with memory pressure read from `/proc/pressure/memory` instead of macOS's memory-pressure events |
| Picture in picture above other apps | Works on X11 and KDE. GNOME on Wayland gives the window no way to stay on top; it opens there as a normal small window. |
| Translation (`Translate.swift`) | The Mac app uses Apple's on-device Translation, so nothing leaves the Mac. To match that on Linux, use Bergamot (the on-device translation models Firefox uses), downloaded per language the first time it's needed. Don't use Chromium's built-in translation, which sends pages to Google. |
| Default browser | A `.desktop` file plus `xdg-settings set default-web-browser` |
| Location, contacts, `MeCard` | The location portal; drop contacts |
| Agent socket (`AgentControl`) | Same Unix socket, under `$XDG_RUNTIME_DIR/search/agent.sock` |

## Building and packaging

Fedora build dependencies:

```
sudo dnf install swift-lang sqlite-devel zlib-devel libsecret-devel \
    nss-devel at-spi2-atk-devel libxkbcommon-devel mesa-libgbm-devel \
    alsa-lib-devel cups-devel
```

CEF itself comes as a prebuilt "minimal" distribution for linux64 from the
CEF builds site. Pin a version in a script (like `engine.sh` pins
llama.cpp), check its checksum, and unpack it outside the repo.

`Package.swift` changes:

- Add `SearchCore` (the shared files), a `CEF` binary/system target, and
  `SearchLinux` and `SearchRenderer` executables, with
  `.when(platforms: [.linux])` conditions.
- Keep `Search`, `DevTools*` and `NoWindows` macOS-only.
- Make `platforms:` and the AppKit linker settings conditional.

Ship it as a **Flatpak** using the Freedesktop runtime and Chromium's
Flatpak sandbox workaround (zypak, as Chrome and Electron apps on Flathub
use), with an RPM later if people ask for one. Flathub handles updates; each
CEF security release means a new build there.

## Order of work

0. **Set up the fork.** Clone it into git, add the `upstream` remote, and
   start `Linux/PARITY.md` from the README's feature list.
1. **Build the core from symlinks.** `Sources/SearchCore` links to the
   files listed above, which stay in `Sources/Search`. Where a file needs
   macOS-only code on the Mac (storage paths, the keychain, logging), wrap
   it in `#if os(macOS)` with the Linux version beside it, kept small enough
   to offer upstream. The Mac app must still build and pass its test suite
   (`Tests/SearchTests`, 263 files), so upstream's Mac app is never broken
   by the fork.
2. **Get the core building on Linux.** Swap in swift-crypto, OpenCombine,
   Glibc, XDG paths and SQLite as a system library. Run the core's unit
   tests, and the upstream tests that cover core files, in a Fedora
   container in CI.
3. **Prove CEF from Swift.** A Swift wrapper over the C API, a renderer
   helper, and a GTK4 window drawing two windowless browsers (an HTML
   address field over a page), with the message router between them. It
   has to show: GPU frames without copies, a card blurring the page under
   it, Glass on KDE and the wallpaper fallback on GNOME, typing through an
   input method, and a screen reader reading the page. If this is painful, this
   is the point to reconsider the engine.
4. **Build a minimal browser.** A tab list, the address field (using the
   core's suggestions), back/forward/reload, a session that survives a
   restart, and history.
5. **Bring the defining features across.** Pins and Spaces, the blocker
   (adblock-rust in the request handler), hide-element, reader mode, find,
   downloads, private tabs, light and dark following the system.
6. **Add the rest.** Passwords through libsecret, import from Linux
   browsers, Chrome extensions, split view, bookmarks bar, settings, themes,
   the AI add-on (`engine.sh` built for Linux: CPU or Vulkan, no codesign).
7. **Package it.** Flatpak manifest, a `.desktop` file, AppStream metadata,
   icons, and a routine for moving to each CEF security release.
8. **Close the gaps in `PARITY.md`.** Work through what's left on the list
   (themes, the welcome and what's-new screens, live folders, the AI pages,
   the agent tools) until only the "can't be done" rows remain. After that,
   each upstream merge adds its new features to the list, and they get
   ported as they come.

The Python UI tests in `Tests/*.py` drive the Mac app through its own probe
hooks, so they won't run against the Linux app. Linux needs its own, smaller
set, written against the DevTools protocol.

## Decisions

- **Sync:** none on Linux (see "Apple services").
- **A Mac build of the fork:** no. The fork ships only the Linux app; Mac
  users use upstream's.
- **Upstreaming:** yes. Every small portability change to an upstream file
  (the `#if os(macOS)` / `#if canImport` guards in step 1) is also offered
  to driceroland/Search as a pull request, one small change per request,
  with the Mac's behaviour unchanged. Each one upstream accepts is one fewer
  change the fork carries and one fewer source of merge conflicts. Anything
  bigger (the Linux app itself) stays in the fork.

## Keeping up (no owner yet)

Who ports each new upstream feature and ships each Chromium security
release is still open. Until someone owns it, automate the noticing so
nothing slips by unseen:

- **A weekly GitHub Action** that fetches `upstream/main`, tries the merge,
  and opens a pull request with the result. When the merge conflicts or the
  Linux build breaks, the pull request says so, and lists the new
  `CHANGELOG.md` entries as a checklist to copy into `Linux/PARITY.md`.
- **A daily check of the CEF builds feed.** When a new CEF build for the
  pinned Chromium branch appears (that's how security fixes arrive), it
  opens a pull request that bumps the pinned version and checksum, so a
  build and test run starts on its own.
