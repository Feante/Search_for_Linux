import CShell
import Foundation

/// One CEF browser and where its frames go: Search's interface, or a tab's
/// page. Holds the C callbacks' context, so it lives as long as its browser.
final class LinuxPane {
    enum Kind { case interface, page }

    let kind: Kind
    weak var app: LinuxApp?
    var browser: OpaquePointer?
    /// Which layer of the view this pane paints right now, if any: a page
    /// paints only while its tab is the one in front.
    var layer: SearchLayer?
    var size = (width: 800, height: 600)

    var onAddress: ((String) -> Void)?
    var onTitle: ((String) -> Void)?
    var onLoading: ((Bool, Bool, Bool) -> Void)?
    var onMessage: ((String, String) -> Void)?
    var onOpen: ((String, Bool) -> Void)?
    var onClosed: (() -> Void)?
    /// A message from an extension context or content script in this
    /// browser: the JSON, the frame's id and address, and whether it's the
    /// main frame (LinuxExtensions).
    var onExtension: ((String, String, String, Bool) -> Void)?
    /// The extension this browser belongs to (its background or popup),
    /// or nil for a tab or Search's interface.
    var extensionID: String?
    /// Never shown (a background): CEF is told so as soon as it exists.
    var startsHidden = false

    /// The id CEF gives the browser, as the request filter names it.
    var browserID: Int32 { browser.map { shell_browser_id($0) } ?? -1 }

    private var retained: Unmanaged<LinuxPane>?

    init(kind: Kind, app: LinuxApp) {
        self.kind = kind
        self.app = app
    }

    /// What a browser needs to host extensions: the loader every page runs,
    /// the folder it may read from, and what it's told (LinuxExtensions).
    struct ExtensionHost {
        let loader: String
        let root: String
        let config: String
    }

    func start(url: String, transparent: Bool, trusted: Bool, privateSession: Bool,
               extensions: ExtensionHost? = nil) {
        // CEF holds the context until the browser is gone (see closed).
        let me = Unmanaged.passRetained(self)
        retained = me
        var cbs = ShellBrowserCallbacks()
        cbs.context = me.toOpaque()
        cbs.paint = { ctx, popup, bgra, w, h, stride in
            let pane = LinuxPane.from(ctx)
            guard let layer = pane.layer, let view = pane.app?.view, let bgra else { return }
            if popup != 0 { search_view_set_popup(view, layer, bgra, w, h, stride) }
            else { search_view_set_frame(view, layer, bgra, w, h, stride) }
        }
        cbs.paint_dmabuf = { ctx, popup, w, h, fourcc, modifier, planes, fds, strides, offsets in
            let pane = LinuxPane.from(ctx)
            guard let layer = pane.layer, let view = pane.app?.view, popup == 0 else { return }
            search_view_set_frame_dmabuf(view, layer, w, h, fourcc, modifier, planes, fds, strides, offsets)
        }
        cbs.popup = { ctx, shown, x, y, w, h in
            let pane = LinuxPane.from(ctx)
            guard let layer = pane.layer, let view = pane.app?.view else { return }
            search_view_set_popup_rect(view, layer, shown, x, y, w, h)
        }
        cbs.address = { ctx, url in LinuxPane.from(ctx).onAddress?(String(cString: url!)) }
        cbs.title = { ctx, title in LinuxPane.from(ctx).onTitle?(String(cString: title!)) }
        cbs.loading = { ctx, loading, back, forward in
            LinuxPane.from(ctx).onLoading?(loading != 0, back != 0, forward != 0)
        }
        cbs.cursor = { ctx, type in
            let pane = LinuxPane.from(ctx)
            guard let view = pane.app?.view else { return }
            search_view_set_cursor(view, LinuxPane.cursorName(Int(type)))
        }
        cbs.message = { ctx, name, json in
            LinuxPane.from(ctx).onMessage?(String(cString: name!), String(cString: json!))
        }
        cbs.open = { ctx, url, foreground in
            LinuxPane.from(ctx).onOpen?(String(cString: url!), foreground != 0)
        }
        cbs.created = { ctx in
            let pane = LinuxPane.from(ctx)
            if pane.startsHidden, let b = pane.browser { shell_browser_hidden(b, 1) }
            // A page starts at the zoom Settings names; Ctrl+0 comes back to it.
            let zoom = SearchSettings.shared.values.zoom
            if pane.kind == .page, pane.extensionID == nil, zoom != 0, let b = pane.browser { shell_browser_zoom(b, zoom) }
        }
        cbs.closed = { ctx in
            let pane = LinuxPane.from(ctx)
            pane.browser = nil
            pane.onClosed?()
            pane.retained?.release()
            pane.retained = nil
        }
        cbs.view_size = { ctx, w, h, scale in
            let pane = LinuxPane.from(ctx)
            w?.pointee = Int32(pane.size.width)
            h?.pointee = Int32(pane.size.height)
            scale?.pointee = Float(pane.app?.scale ?? 1)
        }
        if let extensions {
            browser = shell_browser_new_with_ext(url, cbs, transparent ? 1 : 0, privateSession ? 1 : 0,
                                                 extensions.loader, extensions.root, extensions.config)
            shell_browser_set_ext_listener(browser, { ctx, json, frame, url, main in
                LinuxPane.from(ctx).onExtension?(String(cString: json!), String(cString: frame!),
                                                 String(cString: url!), main != 0)
            }, me.toOpaque())
        } else {
            browser = shell_browser_new(url, cbs, transparent ? 1 : 0, trusted ? 1 : 0, privateSession ? 1 : 0)
        }
    }

    func resize(width: Int, height: Int) {
        let changed = width != size.width || height != size.height
        size = (max(width, 1), max(height, 1))
        if changed, let browser { shell_browser_resized(browser) }
    }

    func close() {
        guard let browser else { onClosed?(); return }
        shell_browser_close(browser)
    }

    func run(_ script: String) { if let browser { shell_browser_run_js(browser, script) } }

    /// To the extension listener in a frame ("*" for all of them).
    func deliver(_ json: String, frame: String?) {
        if let browser { shell_browser_ext_deliver(browser, frame, json) }
    }

    func setExtensionConfig(_ host: ExtensionHost) {
        if let browser { shell_browser_set_ext_config(browser, host.root, host.config) }
    }

    private static func from(_ ctx: UnsafeMutableRawPointer?) -> LinuxPane {
        Unmanaged<LinuxPane>.fromOpaque(ctx!).takeUnretainedValue()
    }

    /// CEF's cursor types (cef_cursor_type_t) as CSS cursor names, which
    /// is what GTK takes.
    static func cursorName(_ type: Int) -> String {
        let names = [
            "default", "crosshair", "pointer", "text", "wait", "help",
            "e-resize", "n-resize", "ne-resize", "nw-resize", "s-resize", "se-resize",
            "sw-resize", "w-resize", "ns-resize", "ew-resize", "nesw-resize", "nwse-resize",
            "col-resize", "row-resize", "all-scroll",
            "e-resize", "n-resize", "ne-resize", "nw-resize", "s-resize", "se-resize",
            "sw-resize", "w-resize",  // the panning arrows
            "move", "vertical-text", "cell", "context-menu", "alias", "progress",
            "no-drop", "copy", "none", "not-allowed", "zoom-in", "zoom-out",
            "grab", "grabbing", "all-scroll", "all-scroll",
        ]
        return type >= 0 && type < names.count ? names[type] : "default"
    }
}
