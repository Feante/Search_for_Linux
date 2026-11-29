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
    struct EngineChoice: Encodable { let id: String; let title: String }
    let settings: SettingsValues
    let engines: [EngineChoice]
    let restartNeeded: Bool
    let frameRates: [Int]
    struct Extension: Encodable {
        let id: String
        let name: String
        let title: String
        let icon: String?
        let badge: String
        let badgeColor: String
        let hasPopup: Bool
        let enabled: Bool
        let unpacked: Bool
        let hasOptions: Bool
    }
    let extensions: [Extension]
    let storeID: String?
    let storeInstalled: Bool
    let extMessage: String?
    let popup: String?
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
    private var glass = SearchSettings.shared.values.glass
    private var grain = SearchSettings.shared.values.grain
    private var glassMode = SEARCH_GLASS_OFF
    private var dark = false
    private var interfaceSettings: UnsafeMutablePointer<GSettings>?
    private var closing = false
    /// The desktop says nothing of the window can be seen (minimised, or
    /// covered): Chromium is told to stop drawing until it can.
    private var suspended = false
    private var open = 0
    private let loop: OpaquePointer
    private var retained: Unmanaged<LinuxApp>?
    let extensions: LinuxExtensions
    private var hiddenPanes: [LinuxPane] = []
    private var popup: (pane: LinuxPane, ext: String)?
    private var popupAnchor = (x: 0.0, y: 0.0, w: 0.0, h: 0.0)
    private var popupRect: (x: Double, y: Double, w: Double, h: Double)?
    private var lastLayout: UILayout?
    private var extMessage: String?

    init(loop: OpaquePointer, ui: URL, extensions: LinuxExtensions) {
        self.loop = loop
        self.extensions = extensions
        window = gtk_window_new()
        view = OpaquePointer(search_view_new())
        gtk_window_set_title(gwindow, "Search")
        gtk_window_set_default_size(gwindow, Int32(size.width), Int32(size.height))
        // No title bar: the column is the top of the window, as on the Mac.
        // An empty one keeps GTK's resize edges and shadow.
        gtk_window_set_titlebar(gwindow, gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0))
        gtk_window_set_child(gwindow, UnsafeMutablePointer(view))
        retained = Unmanaged.passRetained(self)

        dark = resolveDark()
        applyGround()
        connect(window, "close-request", unsafeBitCast(LinuxApp.closeRequest, to: GCallback.self))
        connect(window, "notify::maximized", unsafeBitCast(LinuxApp.maximizedChanged, to: GCallback.self))
        connect(window, "notify::suspended", unsafeBitCast(LinuxApp.suspendedChanged, to: GCallback.self))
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
            let app = LinuxApp.from(ctx)
            // A popup goes away when anything else is pressed, as in Chrome.
            if up == 0, layer != Int32(SEARCH_LAYER_POPUP.rawValue), app.popup != nil, layer != Int32(SEARCH_LAYER_UI.rawValue) {
                app.closePopup()
            }
            guard let pane = app.pane(at: layer), let b = pane.browser else { return }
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

        extensions.app = self
        extensions.onChange = { [weak self] in self?.publish() }
        extensions.onPopupSize = { [weak self] id, w, h in self?.placePopup(id, w, h) }
        extensions.start()

        shell_set_default_frame_rate(Int32(SearchSettings.shared.values.frameRate))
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
        // SEARCH_LOAD_EXTENSION: a folder loaded unpacked first;
        // SEARCH_POPUP=1 opens the first extension's popup after 6 seconds.
        if let folder = env["SEARCH_LOAD_EXTENSION"] {
            extensions.install(unpacked: URL(fileURLWithPath: folder)) { result in
                if case .failure(let e) = result { FileHandle.standardError.write(Data("extension: \(e)\n".utf8)) }
            }
        }
        // SEARCH_INSTALL: a Chrome Web Store id or link, fetched and added.
        if let store = env["SEARCH_INSTALL"] {
            extensions.install(fromStore: store) { result in
                switch result {
                case .success(let ext): FileHandle.standardError.write(Data("extension: added \(ext.name) \(ext.version)\n".utf8))
                case .failure(let e): FileHandle.standardError.write(Data("extension: \(e.localizedDescription)\n".utf8))
                }
            }
        }
        if env["SEARCH_POPUP"] == "1" {
            after(6) { [weak self] in
                guard let self, let ext = self.extensions.list.first else { return }
                self.popupAnchor = (Double(self.size.width) - 60, 0, 40, 30)
                self.openPopup(ext)
            }
        }
        if let url = env["SEARCH_OPEN"], let tab = current { load(tab, url) }
        // SEARCH_UI_EVAL: JavaScript run in Search's interface after 5 seconds.
        if let script = env["SEARCH_UI_EVAL"] {
            after(5) { [weak self] in self?.interface.run(script) }
        }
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
        if layer == Int32(SEARCH_LAYER_POPUP.rawValue) { return popup?.pane }
        return layer == Int32(SEARCH_LAYER_UI.rawValue) ? interface : current?.pane
    }

    // MARK: Tabs

    private func newTab(isPrivate: Bool, url: String?, foreground: Bool = true) {
        let tab = LinuxTab(isPrivate: isPrivate)
        let at = tabs.isEmpty ? 0 : active + 1
        tabs.insert(tab, at: at)
        // A new tab starts blank, or at the home page Settings names.
        var url = url
        let home = SearchSettings.shared.values.homepage
        if url == nil, foreground, !isPrivate, !home.isEmpty {
            let target = LinuxApp.destination(for: home)
            if !target.isEmpty { url = target }
        }
        if let url { load(tab, url) }
        extensions.tabEvent("tabs.onCreated", tab)
        if foreground { select(at) }
        if url == nil && foreground { interface?.run("window.searchApp && searchApp.focusField('')") }
        publish()
    }

    private func makePane(for tab: LinuxTab) -> LinuxPane {
        let pane = LinuxPane(kind: .page, app: self)
        pane.size = (Int(pageRect.w), Int(pageRect.h))
        pane.onAddress = { [weak self, weak tab] url in
            guard let self, let tab else { return }
            tab.url = url
            self.extensions.tabEvent("tabs.onUpdated", tab, change: ["url": url])
            self.publish()
        }
        pane.onTitle = { [weak self, weak tab] title in
            guard let self, let tab else { return }
            tab.title = title
            self.extensions.tabEvent("tabs.onUpdated", tab, change: ["title": title])
            self.publish()
        }
        pane.onLoading = { [weak self, weak tab] loading, back, forward in
            guard let self, let tab else { return }
            let changed = tab.loading != loading
            tab.loading = loading
            tab.canBack = back
            tab.canForward = forward
            if changed {
                self.extensions.tabEvent("tabs.onUpdated", tab, change: ["status": loading ? "loading" : "complete"])
                if !loading { self.extensions.navigationEvent("webNavigation.onCompleted", tab) }
            }
            self.publish()
        }
        pane.onExtension = { [weak self, weak pane] json, frame, url, main in
            guard let self, let pane else { return }
            self.extensions.receive(json, pane: pane, frame: frame, url: url, main: main)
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
            // Private tabs run no extensions, as Chrome has it by default.
            pane.start(url: url, transparent: false, trusted: false, privateSession: tab.isPrivate,
                       extensions: tab.isPrivate ? nil : extensions.pageHost())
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
        let changed = active != index || current !== tabs[index]
        active = index
        show(tabs[index])
        if changed { extensions.tabEvent("tabs.onActivated", tabs[index]) }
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
            shell_browser_hidden(b, suspended ? 1 : 0)
            shell_browser_resized(b)
        }
    }

    private func close(tab id: Int) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs.remove(at: index)
        tab.pane?.layer = nil
        tab.pane?.close()
        extensions.tabEvent("tabs.onRemoved", tab)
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
        let template = SearchSettings.shared.searchTemplate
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
            SearchSettings.shared.update { $0.glass = self.glass; $0.grain = self.grain }
            applyGlass()
            publish()
        case "setting": change(setting: body["key"] as? String ?? "", to: body["value"])
        case "settings.reset":
            SearchSettings.shared.update { $0 = SettingsValues() }
            applySettings()
        case "ext.install":
            guard let text = body["text"] as? String else { return }
            extMessage = "Adding…"
            publish()
            extensions.install(fromStore: text) { [weak self] result in self?.installed(result) }
        case "ext.loadFolder":
            chooseFolder { [weak self] url in
                guard let self, let url else { return }
                self.extensions.install(unpacked: url) { [weak self] result in self?.installed(result) }
            }
        case "ext.remove":
            if let ext = (body["id"] as? String).flatMap(extensions.find) {
                if popup?.ext == ext.id { closePopup() }
                extensions.remove(ext)
            }
        case "ext.toggle":
            if let ext = (body["id"] as? String).flatMap(extensions.find) { extensions.setEnabled(ext, body["on"] as? Bool ?? !ext.enabled) }
        case "ext.reload":
            if let ext = (body["id"] as? String).flatMap(extensions.find) { extensions.reload(ext) }
        case "ext.options":
            if let ext = (body["id"] as? String).flatMap(extensions.find), let page = ext.optionsPage {
                openTab("search-extension://\(ext.id)/\(page)", active: true)
            }
        case "ext.click":
            guard let ext = (body["id"] as? String).flatMap(extensions.find) else { return }
            popupAnchor = (body["x"] as? Double ?? 0, body["y"] as? Double ?? 0, body["w"] as? Double ?? 0, body["h"] as? Double ?? 0)
            if popup?.ext == ext.id { closePopup(); return }
            if ext.popup != nil { openPopup(ext) }
            else if let tab = current, !tab.isPrivate {
                extensions.grantActiveTab(ext, tab)
                ext.grantedHost = URL(string: tab.url)?.host
                extensions.fire(ext, "action.onClicked", [extensions.tabInfo(tab, for: ext)])
            }
        case "ext.closePopup":
            closePopup()
        case "ext.dismissMessage":
            extMessage = nil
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
        lastLayout = layout
        let p = layout.page
        pageRect = (p.x, p.y, p.w, p.h, p.r ?? 10)
        let drag: [Double] = layout.drag.flatMap { [$0.x, $0.y, $0.w, $0.h] }
        drag.withUnsafeBufferPointer { search_view_set_drag_regions(view, $0.baseAddress, Int32(layout.drag.count)) }
        let over: [Double] = layout.over.flatMap { [$0.x, $0.y, $0.w, $0.h] }
        over.withUnsafeBufferPointer { search_view_set_ui_regions(view, $0.baseAddress, Int32(layout.over.count)) }
        var blur: [Double] = layout.blur.flatMap { [$0.x, $0.y, $0.w, $0.h, $0.r ?? 12] }
        if let r = popupRect { blur += [r.x, r.y, r.w, r.h, 12] }
        let blurCount = blur.count / 5
        // The card's own wash, as NSVisualEffectView's .menu material lays it.
        let wash = dark ? (0.12, 0.12, 0.12, 0.55) : (1.0, 1.0, 1.0, 0.55)
        blur.withUnsafeBufferPointer {
            search_view_set_blur_regions(view, $0.baseAddress, Int32(blurCount), 24,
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
            maximized: gtk_window_is_maximized(gwindow) != 0,
            settings: SearchSettings.shared.values,
            engines: Engine.allCases.map { .init(id: $0.rawValue, title: $0.title) },
            restartNeeded: SearchSettings.shared.values.gpuMode != SearchSettings.shared.launchedGPUMode,
            frameRates: SettingsValues.frameRates,
            extensions: extensions.list.map { e in
                UIState.Extension(
                    id: e.id, name: e.name, title: e.title,
                    icon: e.icon.map { "search-extension://\(e.id)/\($0.hasPrefix("/") ? String($0.dropFirst()) : $0)" },
                    badge: e.badgeText, badgeColor: e.badgeColor, hasPopup: e.popup != nil,
                    enabled: e.enabled, unpacked: e.unpacked, hasOptions: e.optionsPage != nil)
            },
            storeID: current.flatMap { URL(string: $0.url) }.flatMap { Crx.storeID(of: $0) },
            storeInstalled: current.flatMap { URL(string: $0.url) }.flatMap { Crx.storeID(of: $0) }.flatMap { extensions.find($0) } != nil,
            extMessage: extMessage,
            popup: popup?.ext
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

    // MARK: Extensions: what LinuxExtensions asks of the window

    var allTabs: [LinuxTab] { tabs }
    var activeTab: LinuxTab? { current }
    var pageSize: (width: Int, height: Int) { (Int(pageRect.w), Int(pageRect.h)) }

    func tab(of pane: LinuxPane) -> LinuxTab? { tabs.first { $0.pane === pane } }
    func tab(id: Int) -> LinuxTab? { tabs.first { $0.id == id } }

    @discardableResult
    func openTab(_ url: String, active: Bool) -> LinuxTab? {
        newTab(isPrivate: false, url: url.isEmpty ? nil : url, foreground: active)
        return tabs.first { $0.url == url && !url.isEmpty } ?? (active ? current : tabs.last)
    }

    func updateTab(_ tab: LinuxTab, url: String?, active: Bool?) {
        if let url { load(tab, url) }
        if active == true, let i = tabs.firstIndex(where: { $0 === tab }) { select(i) }
    }

    func closeTab(_ id: Int) { close(tab: id) }

    func reloadTab(_ tab: LinuxTab) { if let b = tab.pane?.browser { shell_browser_reload(b) } }

    /// A browser that never shows: an extension's background or offscreen
    /// document.
    func makeHiddenPane() -> LinuxPane {
        let pane = LinuxPane(kind: .page, app: self)
        pane.startsHidden = true
        pane.onClosed = { [weak self, weak pane] in
            self?.hiddenPanes.removeAll { $0 === pane }
            self?.paneClosed()
        }
        hiddenPanes.append(pane)
        open += 1
        return pane
    }

    func openPopup(_ ext: LinuxExtension) {
        closePopup()
        guard let page = ext.popup else { return }
        let pane = LinuxPane(kind: .page, app: self)
        pane.extensionID = ext.id
        pane.size = (360, 480)
        pane.onExtension = { [weak self, weak pane] json, frame, url, main in
            guard let self, let pane else { return }
            self.extensions.receive(json, pane: pane, frame: frame, url: url, main: main)
        }
        // window.close() in the popup, or the popup's browser going any other way.
        pane.onClosed = { [weak self, weak pane] in
            guard let self else { return }
            if self.popup?.pane === pane { self.popupGone() }
            self.paneClosed()
        }
        pane.onOpen = { [weak self] url, foreground in self?.openTab(url, active: foreground) }
        open += 1
        popup = (pane, ext.id)
        extensions.grantActiveTab(ext, current)
        ext.grantedHost = current.flatMap { URL(string: $0.url)?.host }
        let config = LinuxPane.ExtensionHost(loader: extensions.loader, root: extensions.readable([ext]),
                                             config: extensionConfig(role: "popup", ext))
        pane.start(url: "search-extension://\(ext.id)/\(page.hasPrefix("/") ? String(page.dropFirst()) : page)",
                   transparent: false, trusted: false, privateSession: false, extensions: config)
        publish()
    }

    private func extensionConfig(role: String, _ ext: LinuxExtension) -> String {
        let config: [String: Any] = ["role": role, "runtime": extensions.runtime, "extensions": [ext.descriptor]]
        return (try? JSONSerialization.data(withJSONObject: config)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    /// The popup's content decided its size: 25 to 800 by 600, as Chrome's.
    private func placePopup(_ id: String, _ w: Int, _ h: Int) {
        guard let popup, popup.ext == id else { return }
        let width = Double(min(max(w, 25), 800)), height = Double(min(max(h, 25), 600))
        var x = popupAnchor.x + popupAnchor.w - width
        if x < 8 { x = popupAnchor.x }
        x = min(max(8, x), Double(size.width) - width - 8)
        let y = min(popupAnchor.y + popupAnchor.h + 6, Double(size.height) - height - 8)
        popupRect = (x, y, width, height)
        popup.pane.layer = SEARCH_LAYER_POPUP
        popup.pane.resize(width: Int(width), height: Int(height))
        search_view_set_layer_rect(view, SEARCH_LAYER_POPUP, x, y, width, height, 12, 1)
        if let lastLayout { apply(lastLayout) }
        search_view_focus_layer(view, SEARCH_LAYER_POPUP)
    }

    func closePopup() {
        guard let popup else { return }
        let pane = popup.pane
        popupGone()
        pane.close()
    }

    private func popupGone() {
        popup = nil
        popupRect = nil
        search_view_set_layer_rect(view, SEARCH_LAYER_POPUP, 0, 0, 0, 0, 0, 0)
        if let lastLayout { apply(lastLayout) }
        publish()
    }

    private func installed(_ result: Result<LinuxExtension, Error>) {
        switch result {
        case .success(let ext): extMessage = "Added \(ext.name)."
        case .failure(let error): extMessage = error.localizedDescription
        }
        publish()
    }

    /// GTK's own folder chooser (the desktop's, through the portal).
    private var folderChosen: ((URL?) -> Void)?
    private func chooseFolder(_ done: @escaping (URL?) -> Void) {
        folderChosen = done
        let dialog = gtk_file_dialog_new()
        gtk_file_dialog_set_title(dialog, "Load an unpacked extension")
        gtk_file_dialog_select_folder(dialog, gwindow, nil, { source, result, ctx in
            let app = LinuxApp.from(ctx)
            var error: UnsafeMutablePointer<GError>?
            let file = gtk_file_dialog_select_folder_finish(OpaquePointer(source), result, &error)
            if let error { g_error_free(error) }
            var url: URL?
            if let file, let path = g_file_get_path(file) {
                url = URL(fileURLWithPath: String(cString: path))
                g_free(path)
                g_object_unref(UnsafeMutableRawPointer(file))
            }
            app.folderChosen?(url)
            app.folderChosen = nil
            g_object_unref(source)
        }, retained!.toOpaque())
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
        case (true, false, false, GDK_KEY_comma): interface.run("searchApp.settings()")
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
        let start = SearchSettings.shared.values.zoom
        let level = step == 0 ? start : (zoomLevels[tab.id] ?? start) + Double(step) * 0.5
        zoomLevels[tab.id] = level
        shell_browser_zoom(b, level)
    }

    // MARK: Settings

    /// Light or dark: the Settings choice, or the desktop's.
    private func resolveDark() -> Bool {
        switch SearchSettings.shared.values.theme {
        case "light": return false
        case "dark": return true
        default: return LinuxApp.systemDark(&interfaceSettings)
        }
    }

    /// One change from the Settings card.
    private func change(setting key: String, to value: Any?) {
        let store = SearchSettings.shared
        switch key {
        case "gpuMode": if let v = value as? Int { store.update { $0.gpuMode = Int32(v) } }
        case "frameRate": if let v = value as? Int { store.update { $0.frameRate = v } }
        case "theme": if let v = value as? String { store.update { $0.theme = v } }
        case "glass": if let v = value as? Bool { store.update { $0.glass = v } }
        case "grain": if let v = value as? Double { store.update { $0.grain = v } }
        case "engine": if let v = value as? String { store.update { $0.engine = v } }
        case "customEngine": if let v = value as? String { store.update { $0.customEngine = v } }
        case "homepage": if let v = value as? String { store.update { $0.homepage = v.trimmingCharacters(in: .whitespacesAndNewlines) } }
        case "zoom": if let v = value as? Double { store.update { $0.zoom = v } }
        case "foldColumn": if let v = value as? Bool { store.update { $0.foldColumn = v } }
        default:
            FileHandle.standardError.write(Data("interface: unknown setting \(key)\n".utf8))
            return
        }
        applySettings()
    }

    /// Puts the saved settings to work in what's already running.
    private func applySettings() {
        let v = SearchSettings.shared.values
        glass = v.glass
        grain = v.grain
        dark = resolveDark()
        applyGround()
        applyGlass()
        shell_set_default_frame_rate(Int32(v.frameRate))
        for pane in allPanes { if let b = pane.browser { shell_browser_frame_rate(b, Int32(v.frameRate)) } }
        publish()
    }

    private var allPanes: [LinuxPane] {
        var panes: [LinuxPane] = [interface]
        panes += tabs.compactMap { $0.pane }
        panes += hiddenPanes
        if let popup { panes.append(popup.pane) }
        return panes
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
        for pane in hiddenPanes { pane.close() }
        popup?.pane.close()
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

    private static let suspendedChanged: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void = { _, _, ctx in
        let app = LinuxApp.from(ctx)
        app.setSuspended(gtk_window_is_suspended(app.gwindow) != 0)
    }

    private func setSuspended(_ on: Bool) {
        guard on != suspended else { return }
        suspended = on
        let hidden: Int32 = on ? 1 : 0
        if let b = interface?.browser { shell_browser_hidden(b, hidden) }
        if let b = current?.pane?.browser { shell_browser_hidden(b, hidden) }
        if let b = popup?.pane.browser { shell_browser_hidden(b, hidden) }
    }

    private static let schemeChanged: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Void = { _, _, ctx in
        let app = LinuxApp.from(ctx)
        app.dark = app.resolveDark()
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
