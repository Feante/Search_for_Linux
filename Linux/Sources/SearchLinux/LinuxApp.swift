import CGtk
import CShell
import Foundation

/// A tab: its own page browser, painting into the view only while it's in
/// front. A tab with nothing loaded yet has no browser at all and shows the
/// wall (the glass, or the ground), as the Mac app's blank tab does.
final class LinuxTab {
    static var nextID = 1
    let id: Int
    let isPrivate: Bool
    var pane: LinuxPane?
    var url = ""
    var title = ""
    var loading = false
    var canBack = false
    var canForward = false

    init(isPrivate: Bool) {
        id = LinuxTab.nextID
        LinuxTab.nextID += 1
        self.isPrivate = isPrivate
    }

    var blank: Bool { url.isEmpty }
}

/// What the interface (UI/index.html) is told, whenever anything changes.
private struct UIState: Encodable {
    struct Tab: Encodable {
        let id: Int
        let title: String
        let url: String
        let host: String
        let loading: Bool
        let isPrivate: Bool
    }
    let tabs: [Tab]
    let active: Int
    let canBack: Bool
    let canForward: Bool
    let loading: Bool
    let dark: Bool
    let glass: Bool
    let glassMode: String
    let grain: Double
    let maximized: Bool
}

/// What the interface says about where things are, after each layout.
private struct UILayout: Decodable {
    struct Rect: Decodable { let x, y, w, h: Double; let r: Double? }
    let page: Rect
    let drag: [Rect]
    let over: [Rect]   // cards and menus over the page: input goes to the interface
    let blur: [Rect]   // and the page under each is blurred
}

private final class Box {
    let body: () -> Void
    init(_ body: @escaping () -> Void) { self.body = body }
}

final class LinuxApp {
    let window: UnsafeMutablePointer<GtkWidget>
    let view: OpaquePointer
    private(set) var scale = 1.0
    private var size = (width: 1200, height: 800)
    private var interface: LinuxPane!
    private var interfaceReady = false
    private var tabs: [LinuxTab] = []
    private var active = 0
    private var pageRect = (x: 240.0, y: 8.0, w: 952.0, h: 784.0, r: 10.0)
    private var glass = true
    private var grain = 0.5
    private var glassMode = SEARCH_GLASS_OFF
    private var dark = false
    private var interfaceSettings: UnsafeMutablePointer<GSettings>?
    private var closing = false
    private var open = 0
    private let loop: OpaquePointer
    private var retained: Unmanaged<LinuxApp>?

    init(loop: OpaquePointer, ui: URL) {
        self.loop = loop
        window = gtk_window_new()
        view = OpaquePointer(search_view_new())
        gtk_window_set_title(gwindow, "Search")
        gtk_window_set_default_size(gwindow, Int32(size.width), Int32(size.height))
        // No title bar: the column is the top of the window, as on the Mac.
        // An empty one keeps GTK's resize edges and shadow.
        gtk_window_set_titlebar(gwindow, gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0))
        gtk_window_set_child(gwindow, UnsafeMutablePointer(view))
        retained = Unmanaged.passRetained(self)

        dark = LinuxApp.systemDark(&interfaceSettings)
        applyGround()
        connect(window, "close-request", unsafeBitCast(LinuxApp.closeRequest, to: GCallback.self))
        connect(window, "notify::maximized", unsafeBitCast(LinuxApp.maximizedChanged, to: GCallback.self))
        if let interfaceSettings {
            connect(UnsafeMutableRawPointer(interfaceSettings), "changed::color-scheme",
                    unsafeBitCast(LinuxApp.schemeChanged, to: GCallback.self))
        }

        var input = SearchViewInput()
        input.context = retained!.toOpaque()
        input.mouse_move = { ctx, layer, x, y, mods, leave in
            guard let pane = LinuxApp.from(ctx).pane(at: layer), let b = pane.browser else { return }
            shell_browser_mouse_move(b, x, y, mods, leave)
        }
        input.mouse_button = { ctx, layer, x, y, mods, button, up, clicks in
            guard let pane = LinuxApp.from(ctx).pane(at: layer), let b = pane.browser else { return }
            shell_browser_mouse_button(b, x, y, mods, button, up, clicks)
        }
        input.mouse_wheel = { ctx, layer, x, y, mods, dx, dy in
            guard let pane = LinuxApp.from(ctx).pane(at: layer), let b = pane.browser else { return }
            shell_browser_mouse_wheel(b, x, y, mods, dx, dy)
        }
        input.key = { ctx, layer, type, mods, vkey, native, ch, unmod in
            guard let pane = LinuxApp.from(ctx).pane(at: layer), let b = pane.browser else { return }
            shell_browser_key(b, type, mods, vkey, native, ch, unmod)
        }
        input.ime_preedit = { ctx, layer, text, cursor in
            guard let pane = LinuxApp.from(ctx).pane(at: layer), let b = pane.browser else { return }
            if let text, text.pointee != 0 { shell_browser_ime_set(b, text, cursor) }
            else { shell_browser_ime_cancel(b) }
        }
        input.ime_commit = { ctx, layer, text in
            guard let pane = LinuxApp.from(ctx).pane(at: layer), let b = pane.browser, let text else { return }
            shell_browser_ime_commit(b, text)
        }
        input.focus = { ctx, layer in
            let app = LinuxApp.from(ctx)
            if let b = app.interface?.browser { shell_browser_focus(b, layer == Int32(SEARCH_LAYER_UI.rawValue) ? 1 : 0) }
            if let b = app.current?.pane?.browser { shell_browser_focus(b, layer == Int32(SEARCH_LAYER_PAGE.rawValue) ? 1 : 0) }
        }
        input.resized = { ctx, w, h, scale in LinuxApp.from(ctx).resized(Int(w), Int(h), scale) }
        input.shortcut = { ctx, keyval, mods in LinuxApp.from(ctx).shortcut(keyval, mods) ? 1 : 0 }
        search_view_set_input(view, input)

        interface = LinuxPane(kind: .interface, app: self)
        interface.layer = SEARCH_LAYER_UI
        interface.onMessage = { [weak self] name, json in self?.message(name, json) }
        interface.onClosed = { [weak self] in self?.paneClosed() }
        open += 1
        interface.start(url: ui.absoluteString, transparent: true, trusted: true, privateSession: false)

        newTab(isPrivate: false, url: nil)
        gtk_window_present(gwindow)
        glassMode = search_window_request_blur(gwindow)
        applyGlass()
        debugHooks()
    }

    /// For tests: SEARCH_OPEN loads an address in the first tab,
    /// SEARCH_CARD=1 opens the site card over it, and SEARCH_SNAPSHOT saves
    /// what the window draws to that PNG after SEARCH_SNAPSHOT_AFTER seconds
    /// (8 by default), then quits.
    private func debugHooks() {
        let env = ProcessInfo.processInfo.environment
        if let url = env["SEARCH_OPEN"], let tab = current { load(tab, url) }
        if env["SEARCH_CARD"] == "1" {
            after(5) { [weak self] in self?.interface.run("document.getElementById('site').click()") }
        }
        if let path = env["SEARCH_SNAPSHOT"] {
            after(Double(env["SEARCH_SNAPSHOT_AFTER"] ?? "8") ?? 8) { [weak self] in
                guard let self else { return }
                let ok = search_view_save_png(self.view, path) != 0
                FileHandle.standardError.write(Data("snapshot \(ok ? "saved" : "failed"): \(path) glass=\(LinuxApp.name(self.glassMode))\n".utf8))
                gtk_window_close(self.gwindow)
            }
        }
    }

    private func after(_ seconds: Double, _ body: @escaping () -> Void) {
        let box = Unmanaged.passRetained(Box(body)).toOpaque()
        g_timeout_add_full(G_PRIORITY_DEFAULT, guint(seconds * 1000), { data in
            let box = Unmanaged<Box>.fromOpaque(data!).takeRetainedValue()
            box.body()
            return 0
        }, box, nil)
    }

    private var gwindow: UnsafeMutablePointer<GtkWindow> {
        UnsafeMutableRawPointer(window).assumingMemoryBound(to: GtkWindow.self)
    }

    private var current: LinuxTab? { tabs.indices.contains(active) ? tabs[active] : nil }

    private func pane(at layer: Int32) -> LinuxPane? {
        layer == Int32(SEARCH_LAYER_UI.rawValue) ? interface : current?.pane
    }

    // MARK: Tabs

    private func newTab(isPrivate: Bool, url: String?, foreground: Bool = true) {
        let tab = LinuxTab(isPrivate: isPrivate)
        let at = tabs.isEmpty ? 0 : active + 1
        tabs.insert(tab, at: at)
        if let url { load(tab, url) }
        if foreground { select(at) }
        if url == nil && foreground { interface?.run("window.searchApp && searchApp.focusField('')") }
        publish()
    }

    private func makePane(for tab: LinuxTab) -> LinuxPane {
        let pane = LinuxPane(kind: .page, app: self)
        pane.size = (Int(pageRect.w), Int(pageRect.h))
        pane.onAddress = { [weak self, weak tab] url in tab?.url = url; self?.publish() }
        pane.onTitle = { [weak self, weak tab] title in tab?.title = title; self?.publish() }
        pane.onLoading = { [weak self, weak tab] loading, back, forward in
            tab?.loading = loading
            tab?.canBack = back
            tab?.canForward = forward
            self?.publish()
        }
        pane.onOpen = { [weak self, weak tab] url, foreground in
            self?.newTab(isPrivate: tab?.isPrivate ?? false, url: url, foreground: foreground)
        }
        pane.onClosed = { [weak self] in self?.paneClosed() }
        open += 1
        return pane
    }

    private func load(_ tab: LinuxTab, _ url: String) {
        tab.url = url
        if let pane = tab.pane, let b = pane.browser {
            shell_browser_load(b, url)
        } else if tab.pane == nil {
            let pane = makePane(for: tab)
            tab.pane = pane
            pane.start(url: url, transparent: false, trusted: false, privateSession: tab.isPrivate)
            if tab === current { show(tab) }
        }
        publish()
    }

    private func select(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        if let old = current, old !== tabs[index], let pane = old.pane {
            pane.layer = nil
            if let b = pane.browser { shell_browser_hidden(b, 1) }
        }
        active = index
        show(tabs[index])
        publish()
    }

    private func show(_ tab: LinuxTab) {
        guard let pane = tab.pane else {
            search_view_set_layer_rect(view, SEARCH_LAYER_PAGE, pageRect.x, pageRect.y, pageRect.w, pageRect.h, pageRect.r, 0)
            return
        }
        pane.layer = SEARCH_LAYER_PAGE
        pane.resize(width: Int(pageRect.w), height: Int(pageRect.h))
        search_view_set_layer_rect(view, SEARCH_LAYER_PAGE, pageRect.x, pageRect.y, pageRect.w, pageRect.h, pageRect.r, 1)
        if let b = pane.browser {
            shell_browser_hidden(b, 0)
            shell_browser_resized(b)
        }
    }

    private func close(tab id: Int) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs.remove(at: index)
        tab.pane?.layer = nil
        tab.pane?.close()
        if tabs.isEmpty {
            newTab(isPrivate: false, url: nil)
            return
        }
        select(index <= active ? max(active - 1, 0) : active)
    }

    // MARK: The address field

    /// What was typed, as a page to open: an address as it is, a host with
    /// https:// in front, and anything else a search with the engine.
    static func destination(for typed: String) -> String {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "" }
        if let url = URL(string: text), let scheme = url.scheme?.lowercased(),
           ["http", "https", "file", "about", "chrome", "data", "view-source"].contains(scheme) {
            return text
        }
        let hostish = !text.contains(" ") && (text.contains(".") || text.hasPrefix("localhost"))
        if hostish, URL(string: "https://\(text)")?.host != nil { return "https://\(text)" }
        let template = Engine.standard.template(custom: "")
        return Engine.url(for: text, template: template)?.absoluteString ?? "about:blank"
    }

    // MARK: Messages from the interface

    private func message(_ name: String, _ json: String) {
        let data = Data(json.utf8)
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        switch name {
        case "ready":
            interfaceReady = true
            publish()
            if current?.blank ?? true { interface.run("searchApp.focusField('')") }
        case "layout":
            if let layout = try? JSONDecoder().decode(UILayout.self, from: data) { apply(layout) }
        case "navigate":
            guard let text = body["text"] as? String, let tab = current else { return }
            let url = LinuxApp.destination(for: text)
            if url.isEmpty { return }
            load(tab, url)
            search_view_focus_layer(view, SEARCH_LAYER_PAGE)
        case "newTab": newTab(isPrivate: body["private"] as? Bool ?? false, url: nil)
        case "closeTab": if let id = body["id"] as? Int { close(tab: id) }
        case "selectTab":
            if let id = body["id"] as? Int, let i = tabs.firstIndex(where: { $0.id == id }) { select(i) }
        case "back": if let b = current?.pane?.browser { shell_browser_back(b) }
        case "forward": if let b = current?.pane?.browser { shell_browser_forward(b) }
        case "reload": if let b = current?.pane?.browser { shell_browser_reload(b) }
        case "stop": if let b = current?.pane?.browser { shell_browser_stop(b) }
        case "focusPage": search_view_focus_layer(view, SEARCH_LAYER_PAGE)
        case "find":
            guard let b = current?.pane?.browser, let text = body["text"] as? String else { return }
            shell_browser_find(b, text, (body["forward"] as? Bool ?? true) ? 1 : 0, 1)
        case "findStop": if let b = current?.pane?.browser { shell_browser_find_stop(b) }
        case "glass":
            if let on = body["on"] as? Bool { glass = on }
            if let g = body["grain"] as? Double { grain = g }
            applyGlass()
            publish()
        case "window":
            switch body["action"] as? String {
            case "close": gtk_window_close(gwindow)
            case "minimize": gtk_window_minimize(gwindow)
            case "maximize":
                if gtk_window_is_maximized(gwindow) != 0 { gtk_window_unmaximize(gwindow) }
                else { gtk_window_maximize(gwindow) }
            default: break
            }
        default:
            FileHandle.standardError.write(Data("interface: unknown message \(name)\n".utf8))
        }
    }

    private func apply(_ layout: UILayout) {
        let p = layout.page
        pageRect = (p.x, p.y, p.w, p.h, p.r ?? 10)
        let drag: [Double] = layout.drag.flatMap { [$0.x, $0.y, $0.w, $0.h] }
        drag.withUnsafeBufferPointer { search_view_set_drag_regions(view, $0.baseAddress, Int32(layout.drag.count)) }
        let over: [Double] = layout.over.flatMap { [$0.x, $0.y, $0.w, $0.h] }
        over.withUnsafeBufferPointer { search_view_set_ui_regions(view, $0.baseAddress, Int32(layout.over.count)) }
        let blur: [Double] = layout.blur.flatMap { [$0.x, $0.y, $0.w, $0.h, $0.r ?? 12] }
        // The card's own wash, as NSVisualEffectView's .menu material lays it.
        let wash = dark ? (0.12, 0.12, 0.12, 0.55) : (1.0, 1.0, 1.0, 0.55)
        blur.withUnsafeBufferPointer {
            search_view_set_blur_regions(view, $0.baseAddress, Int32(layout.blur.count), 24,
                                         wash.0, wash.1, wash.2, wash.3)
        }
        if let tab = current { show(tab) }
    }

    // MARK: State to the interface

    private func publish() {
        guard interfaceReady else { return }
        let state = UIState(
            tabs: tabs.map {
                UIState.Tab(id: $0.id, title: $0.title, url: $0.url,
                            host: URL(string: $0.url)?.host ?? "", loading: $0.loading,
                            isPrivate: $0.isPrivate)
            },
            active: current?.id ?? 0,
            canBack: current?.canBack ?? false,
            canForward: current?.canForward ?? false,
            loading: current?.loading ?? false,
            dark: dark,
            glass: glass,
            glassMode: LinuxApp.name(glassMode),
            grain: grain,
            maximized: gtk_window_is_maximized(gwindow) != 0
        )
        guard let data = try? JSONEncoder().encode(state), let json = String(data: data, encoding: .utf8) else { return }
        interface.run("window.searchApp && searchApp.update(\(json))")
        if let tab = current {
            gtk_window_set_title(gwindow, tab.title.isEmpty ? "Search" : tab.title)
        }
    }

    static func name(_ mode: SearchGlassMode) -> String {
        switch mode {
        case SEARCH_GLASS_COMPOSITOR: return "compositor"
        case SEARCH_GLASS_WALLPAPER: return "wallpaper"
        default: return "off"
        }
    }

    // MARK: Glass and the ground

    private func applyGlass() {
        // The tint is the Mac's neutral glass when no space has a colour of
        // its own: a light or dark wash that leaves the blur readable.
        let tint = dark ? (0.10, 0.10, 0.11, 0.62) : (0.97, 0.97, 0.98, 0.72)
        search_view_set_glass(view, glass ? 1 : 0, tint.0, tint.1, tint.2, tint.3, grain)
    }

    private func applyGround() {
        // Design.swift's frame grey, light and dark.
        let g = dark ? 0.075 : 0.955
        search_view_set_ground(view, g, g, g)
    }

    private func resized(_ w: Int, _ h: Int, _ s: Double) {
        size = (w, h)
        let scaleChanged = s != scale
        scale = s
        interface?.resize(width: w, height: h)
        if scaleChanged {
            if let b = interface?.browser { shell_browser_resized(b) }
            for tab in tabs { if let b = tab.pane?.browser { shell_browser_resized(b) } }
        }
    }

    // MARK: Shortcuts

    /// The window's own keys, before the page sees them: Ctrl stands where
    /// the Mac has ⌘ (Shortcuts.swift).
    private func shortcut(_ keyval: guint, _ mods: UInt32) -> Bool {
        let ctrl = mods & (1 << 2) != 0
        let shift = mods & (1 << 1) != 0
        let alt = mods & (1 << 3) != 0
        let key = Int32(bitPattern: gdk_keyval_to_lower(keyval))
        let b = current?.pane?.browser
        switch (ctrl, shift, alt, key) {
        case (true, false, false, GDK_KEY_t): newTab(isPrivate: false, url: nil)
        case (true, true, false, GDK_KEY_n): newTab(isPrivate: true, url: nil)
        case (true, false, false, GDK_KEY_w): if let id = current?.id { close(tab: id) }
        case (true, false, false, GDK_KEY_l):
            search_view_focus_layer(view, SEARCH_LAYER_UI)
            interface.run("searchApp.focusField(null)")
        case (true, false, false, GDK_KEY_r), (false, false, false, GDK_KEY_F5): if let b { shell_browser_reload(b) }
        case (false, false, true, GDK_KEY_Left): if let b { shell_browser_back(b) }
        case (false, false, true, GDK_KEY_Right): if let b { shell_browser_forward(b) }
        case (_, _, _, GDK_KEY_Back): if let b { shell_browser_back(b) }
        case (_, _, _, GDK_KEY_Forward): if let b { shell_browser_forward(b) }
        case (true, false, false, GDK_KEY_Tab), (true, false, false, GDK_KEY_Page_Down):
            if !tabs.isEmpty { select((active + 1) % tabs.count) }
        case (true, true, false, GDK_KEY_ISO_Left_Tab), (true, true, false, GDK_KEY_Tab), (true, false, false, GDK_KEY_Page_Up):
            if !tabs.isEmpty { select((active - 1 + tabs.count) % tabs.count) }
        case (true, true, false, GDK_KEY_i), (false, false, false, GDK_KEY_F12): if let b { shell_browser_devtools(b) }
        case (true, false, false, GDK_KEY_f): interface.run("searchApp.find()")
        case (true, false, false, GDK_KEY_s): interface.run("searchApp.toggleColumn()")
        case (true, false, false, GDK_KEY_plus), (true, false, false, GDK_KEY_equal): zoom(+1)
        case (true, false, false, GDK_KEY_minus): zoom(-1)
        case (true, false, false, GDK_KEY_0): zoom(0)
        default:
            if ctrl, !shift, !alt, key >= GDK_KEY_1, key <= GDK_KEY_9 {
                let n = Int(key - GDK_KEY_1)
                select(n == 8 ? tabs.count - 1 : min(n, tabs.count - 1))
                return true
            }
            return false
        }
        return true
    }

    private var zoomLevels: [Int: Double] = [:]
    private func zoom(_ step: Int) {
        guard let tab = current, let b = tab.pane?.browser else { return }
        let level = step == 0 ? 0 : (zoomLevels[tab.id] ?? 0) + Double(step) * 0.5
        zoomLevels[tab.id] = level
        shell_browser_zoom(b, level)
    }

    // MARK: Closing

    private func paneClosed() {
        open -= 1
        if closing && open <= 0 { g_main_loop_quit(loop) }
    }

    private func shutDown() {
        guard !closing else { return }
        closing = true
        for tab in tabs { tab.pane?.close() }
        interface.close()
        if open <= 0 { g_main_loop_quit(loop) }
    }

    // MARK: GLib glue

    private static func from(_ ctx: UnsafeMutableRawPointer?) -> LinuxApp {
        Unmanaged<LinuxApp>.fromOpaque(ctx!).takeUnretainedValue()
    }

    private func connect(_ instance: UnsafeMutableRawPointer, _ signal: String, _ handler: GCallback) {
        g_signal_connect_data(instance, signal, handler, retained!.toOpaque(), nil, GConnectFlags(rawValue: 0))
    }
    private func connect(_ instance: UnsafeMutablePointer<GtkWidget>, _ signal: String, _ handler: GCallback) {
        connect(UnsafeMutableRawPointer(instance), signal, handler)
    }

    private static let closeRequest: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> gboolean = { _, ctx in
        LinuxApp.from(ctx).shutDown()
        return 1  // the window goes once every browser has closed
    }

    private static let maximizedChanged: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void = { _, _, ctx in
        let app = LinuxApp.from(ctx)
        let maximized = gtk_window_is_maximized(app.gwindow) != 0
        search_view_set_window_radius(app.view, maximized ? 0 : 12)
        app.publish()
    }

    private static let schemeChanged: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Void = { _, _, ctx in
        let app = LinuxApp.from(ctx)
        app.dark = LinuxApp.systemDark(&app.interfaceSettings)
        app.applyGround()
        app.applyGlass()
        app.publish()
    }

    /// Light or dark, as the desktop has it (GNOME's color-scheme; KDE and
    /// others set the same key through the settings portal's GTK bridge).
    static func systemDark(_ settings: inout UnsafeMutablePointer<GSettings>?) -> Bool {
        if let forced = ProcessInfo.processInfo.environment["SEARCH_DARK"] { return forced == "1" }
        if settings == nil,
           let source = g_settings_schema_source_get_default(),
           let schema = g_settings_schema_source_lookup(source, "org.gnome.desktop.interface", 1) {
            g_settings_schema_unref(schema)
            settings = g_settings_new("org.gnome.desktop.interface")
        }
        guard let settings, let scheme = g_settings_get_string(settings, "color-scheme") else { return false }
        defer { g_free(scheme) }
        return String(cString: scheme) == "prefer-dark"
    }
}
