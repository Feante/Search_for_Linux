import CGtk
import CShell
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Crx.swift fetches through this, so a proxy, once Search has one on
/// Linux, applies to the Web Store too.
enum ProxyNetwork {
    static let session = URLSession(configuration: .ephemeral)
}

/// One installed extension.
final class LinuxExtension {
    let id: String
    let root: URL
    let unpacked: Bool
    let manifest: [String: Any]
    let messages: [String: Any]
    var enabled: Bool

    var background: LinuxPane?
    var backgroundReady = false
    var waiting: [() -> Void] = []
    var offscreen: LinuxPane?

    var badgeText = ""
    var badgeColor = "#5f6368"
    var title: String
    var icon: String?
    var popup: String?

    var enabledRulesets: Set<String>
    var dynamicRules: [[String: Any]] = []
    var sessionRules: [[String: Any]] = []
    var registeredScripts: [[String: Any]] = []
    /// activeTab: the tab whose page it may reach because the person used
    /// its button there, until that tab goes somewhere else.
    var activeTabGrant: Int? { didSet { grantedHost = nil } }
    var grantedHost: String?

    init(id: String, root: URL, unpacked: Bool, enabled: Bool) throws {
        self.id = id
        self.root = root
        self.unpacked = unpacked
        self.enabled = enabled
        let data = try Data(contentsOf: root.appendingPathComponent("manifest.json"))
        // Chrome accepts comments in manifest.json.
        let text = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: #"(?m)^\s*//.*$"#, with: "", options: .regularExpression)
        guard let raw = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw LinuxExtensions.Failure("manifest.json isn't an object")
        }
        let messages = LinuxExtension.messages(root: root, defaultLocale: raw["default_locale"] as? String)
        self.messages = messages
        manifest = LinuxExtension.localize(raw, messages: messages) as! [String: Any]
        let action = (manifest["action"] ?? manifest["browser_action"] ?? manifest["page_action"]) as? [String: Any]
        title = action?["default_title"] as? String ?? (manifest["name"] as? String ?? id)
        popup = action?["default_popup"] as? String
        icon = LinuxExtension.bestIcon(action?["default_icon"]) ?? LinuxExtension.bestIcon(manifest["icons"])
        let dnr = manifest["declarative_net_request"] as? [String: Any]
        let resources = dnr?["rule_resources"] as? [[String: Any]] ?? []
        enabledRulesets = Set(resources.filter { $0["enabled"] as? Bool ?? false }.compactMap { $0["id"] as? String })
    }

    var name: String { manifest["name"] as? String ?? id }
    var version: String { manifest["version"] as? String ?? "0" }
    var manifestVersion: Int { manifest["manifest_version"] as? Int ?? 2 }

    var permissions: Set<String> {
        Set((manifest["permissions"] as? [Any] ?? []).compactMap { $0 as? String })
    }

    /// Hosts it may read and change: MV3's host_permissions, MV2's
    /// patterns among its permissions.
    var hostPermissions: [String] {
        let mv3 = manifest["host_permissions"] as? [String] ?? []
        let mv2 = permissions.filter { $0.contains("://") || $0 == "<all_urls>" }
        return mv3 + mv2
    }

    func mayRead(_ url: String) -> Bool {
        hostPermissions.contains { LinuxExtensions.matches(pattern: $0, url: url) }
    }

    var contentScripts: [[String: Any]] {
        (manifest["content_scripts"] as? [[String: Any]] ?? []) + registeredScripts
    }

    var backgroundHTML: String? {
        guard let bg = manifest["background"] as? [String: Any] else { return nil }
        // Paths are from the package's root, written with or without a /.
        let rooted = { (path: String) in "/" + path.drop(while: { $0 == "/" }) }
        if let worker = bg["service_worker"] as? String {
            let module = (bg["type"] as? String) == "module" ? " type=\"module\"" : ""
            return "<!doctype html><meta charset=utf-8><script src=\"\(rooted(worker))\"\(module)></script>"
        }
        if let scripts = bg["scripts"] as? [String] {
            return "<!doctype html><meta charset=utf-8>" + scripts.map { "<script src=\"\(rooted($0))\"></script>" }.joined()
        }
        return nil
    }

    var backgroundURL: String? {
        guard let bg = manifest["background"] as? [String: Any] else { return nil }
        if let page = bg["page"] as? String { return "search-extension://\(id)/\(page.drop(while: { $0 == "/" }))" }
        return backgroundHTML == nil ? nil : "search-extension://\(id)/_generated_background_page.html"
    }

    var optionsPage: String? {
        (manifest["options_ui"] as? [String: Any])?["page"] as? String ?? manifest["options_page"] as? String
    }

    /// What loader.js and chrome.js are told about it.
    var descriptor: [String: Any] {
        [
            "id": id, "root": root.path, "name": name, "version": version,
            "manifest": manifest, "messages": messages,
            "contentScripts": contentScripts,
        ]
    }

    // MARK: Reading the package

    static func messages(root: URL, defaultLocale: String?) -> [String: Any] {
        guard let fallback = defaultLocale else { return [:] }
        let ui = (Locale.preferredLanguages.first ?? "en").replacingOccurrences(of: "-", with: "_")
        var merged: [String: Any] = [:]
        for locale in [fallback, String(ui.prefix(2)), ui] {
            let file = root.appendingPathComponent("_locales/\(locale)/messages.json")
            guard let data = try? Data(contentsOf: file),
                  let table = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            for (key, value) in table { merged[key.lowercased()] = value }
        }
        return merged
    }

    /// __MSG_name__ in the manifest's strings, as Chrome fills them in.
    static func localize(_ value: Any, messages: [String: Any]) -> Any {
        switch value {
        case let s as String where s.contains("__MSG_"):
            guard let re = try? NSRegularExpression(pattern: "__MSG_(\\w+)__") else { return s }
            var out = s
            for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
                guard let r = Range(m.range, in: s), let k = Range(m.range(at: 1), in: s) else { continue }
                let entry = messages[s[k].lowercased()] as? [String: Any]
                out.replaceSubrange(r, with: entry?["message"] as? String ?? "")
            }
            return out
        case let d as [String: Any]:
            return d.mapValues { localize($0, messages: messages) }
        case let a as [Any]:
            return a.map { localize($0, messages: messages) }
        default:
            return value
        }
    }

    static func bestIcon(_ value: Any?) -> String? {
        if let s = value as? String { return s }
        guard let sizes = value as? [String: Any] else { return nil }
        let ranked = sizes.compactMap { k, v -> (Int, String)? in
            guard let n = Int(k), let path = v as? String else { return nil }
            return (n, path)
        }
        return (ranked.first { $0.0 >= 32 && $0.0 <= 48 } ?? ranked.max { $0.0 < $1.0 })?.1
    }
}

/// Chrome extensions on Linux, without an extension engine underneath:
/// CEF's windowless style has none, so this is the engine. Contexts (the
/// background, popups, extension pages and content scripts) run loader.js
/// and chrome.js in their renderer, and every chrome.* call ends up here.
final class LinuxExtensions {
    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    /// Something that sends and receives: an extension's page or a content
    /// script, in one frame of one browser.
    final class Context {
        weak var pane: LinuxPane?
        let frame: String
        let ext: String
        let role: String
        var url: String
        let main: Bool
        let key: String

        init(pane: LinuxPane, frame: String, ext: String, role: String, url: String, main: Bool) {
            self.pane = pane
            self.frame = frame
            self.ext = ext
            self.role = role
            self.url = url
            self.main = main
            key = "\(ObjectIdentifier(pane).hashValue)|\(frame)|\(ext)"
        }

        func send(_ message: [String: Any]) {
            var m = message
            m["ext"] = ext
            guard let pane else { return LinuxExtensions.log("send: context's browser is gone") }
            guard JSONSerialization.isValidJSONObject(m), let data = try? JSONSerialization.data(withJSONObject: m),
                  let json = String(data: data, encoding: .utf8) else {
                return LinuxExtensions.log("send: not JSON: \(m)")
            }
            LinuxExtensions.log("to \(url) \(json.prefix(160))")
            pane.deliver(json, frame: frame)
        }
    }

    private struct Reply {
        let origin: Context
        let call: Int
        var waiting: Int
        var results: [Any] = []
        let collect: Bool  // executeScript: every frame's result
    }

    private struct Port {
        let a: Context
        var b: [Context]
    }

    weak var app: LinuxApp?
    let folder: URL          // unpacked store extensions
    let storageFolder: URL
    let loader: String
    let runtime: String
    let dnr = LinuxDNR()
    private(set) var list: [LinuxExtension] = []
    private var contexts: [String: Context] = [:]
    private var replies: [String: Reply] = [:]
    private var ports: [String: Port] = [:]
    private var session: [String: [String: Any]] = [:]
    private var nextReply = 1
    private let served = NSLock()
    private var servedRoots: [String: (root: URL, background: String?)] = [:]

    var onChange: (() -> Void)?
    var onPopupSize: ((String, Int, Int) -> Void)?

    init(data: URL, ui: URL) {
        folder = data.appendingPathComponent("Extensions")
        storageFolder = data.appendingPathComponent("ExtensionStorage")
        loader = ui.appendingPathComponent("ext/loader.js").path
        runtime = ui.appendingPathComponent("ext/chrome.js").path
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: storageFolder, withIntermediateDirectories: true)
        load()
    }

    // MARK: The list, kept in extensions.json

    private var stateFile: URL { folder.appendingPathComponent("extensions.json") }

    private func load() {
        guard let data = try? Data(contentsOf: stateFile),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        for e in entries {
            guard let id = e["id"] as? String, let path = e["path"] as? String else { continue }
            if let ext = try? LinuxExtension(id: id, root: URL(fileURLWithPath: path),
                                             unpacked: e["unpacked"] as? Bool ?? false,
                                             enabled: e["enabled"] as? Bool ?? true) {
                if let rulesets = e["rulesets"] as? [String] { ext.enabledRulesets = Set(rulesets) }
                ext.dynamicRules = e["dynamicRules"] as? [[String: Any]] ?? []
                list.append(ext)
            }
        }
        refreshServed()
        rebuildRules()
    }

    private func save() {
        let entries: [[String: Any]] = list.map {
            ["id": $0.id, "path": $0.root.path, "unpacked": $0.unpacked, "enabled": $0.enabled,
             "version": $0.version, "rulesets": Array($0.enabledRulesets), "dynamicRules": $0.dynamicRules]
        }
        if let data = try? JSONSerialization.data(withJSONObject: entries, options: [.prettyPrinted]) {
            try? data.write(to: stateFile, options: .atomic)
        }
    }

    func find(_ id: String) -> LinuxExtension? { list.first { $0.id == id } }

    /// Starts every enabled extension's background, once the window exists.
    func start() {
        for ext in list where ext.enabled { startBackground(ext, reason: nil) }
    }

    // MARK: Adding and removing

    /// A Chrome Web Store link or id: fetched, its signature checked
    /// against the id (Crx.swift, upstream's own), unpacked.
    func install(fromStore text: String, done: @escaping (Result<LinuxExtension, Error>) -> Void) {
        guard let id = Crx.id(in: text) else { return done(.failure(Crx.Refused.notAnID)) }
        let target = folder.appendingPathComponent(id)
        Task.detached {
            do {
                let crx = try await Crx.fetch(id)
                let zip = try Crx.verifiedZip(crx, id: id)
                try Crx.unpack(zip, into: target)
                if Crx.isTheme(target) { throw Crx.Refused.theme }
                LinuxMain.async { self.added(id: id, root: target, unpacked: false, done: done) }
            } catch {
                LinuxMain.async { done(.failure(error)) }
            }
        }
    }

    /// A folder, loaded where it is, as Chrome's "Load unpacked".
    func install(unpacked folder: URL, done: @escaping (Result<LinuxExtension, Error>) -> Void) {
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("manifest.json").path) else {
            return done(.failure(Failure("That folder has no manifest.json")))
        }
        if Crx.isTheme(folder) { return done(.failure(Crx.Refused.theme)) }
        added(id: Crx.unpackedID(for: folder), root: folder, unpacked: true, done: done)
    }

    private func added(id: String, root: URL, unpacked: Bool, done: (Result<LinuxExtension, Error>) -> Void) {
        let previous = find(id)
        do {
            let ext = try LinuxExtension(id: id, root: root, unpacked: unpacked, enabled: true)
            if let previous { remove(previous, deleteFiles: false) }
            list.append(ext)
            save()
            refreshServed()
            rebuildRules()
            pushConfig()
            startBackground(ext, reason: previous == nil ? ["reason": "install"]
                                                          : ["reason": "update", "previousVersion": previous!.version])
            onChange?()
            done(.success(ext))
        } catch {
            done(.failure(Failure("Couldn't read the extension: \(error.localizedDescription)")))
        }
    }

    func remove(_ ext: LinuxExtension, deleteFiles: Bool = true) {
        ext.background?.close()
        ext.background = nil
        ext.offscreen?.close()
        ext.offscreen = nil
        contexts = contexts.filter { $0.value.ext != ext.id }
        list.removeAll { $0 === ext }
        if deleteFiles && !ext.unpacked { try? FileManager.default.removeItem(at: ext.root) }
        if deleteFiles { try? FileManager.default.removeItem(at: storageFile(ext.id)) }
        save()
        refreshServed()
        rebuildRules()
        pushConfig()
        onChange?()
    }

    func setEnabled(_ ext: LinuxExtension, _ on: Bool) {
        ext.enabled = on
        if on { startBackground(ext, reason: nil) } else {
            ext.background?.close()
            ext.background = nil
            ext.backgroundReady = false
        }
        save()
        rebuildRules()
        pushConfig()
        onChange?()
    }

    func reload(_ ext: LinuxExtension) {
        guard let fresh = try? LinuxExtension(id: ext.id, root: ext.root, unpacked: ext.unpacked, enabled: ext.enabled) else { return }
        fresh.enabledRulesets = ext.enabledRulesets
        fresh.dynamicRules = ext.dynamicRules
        ext.background?.close()
        list = list.map { $0 === ext ? fresh : $0 }
        refreshServed()
        rebuildRules()
        pushConfig()
        if fresh.enabled { startBackground(fresh, reason: nil) }
        onChange?()
    }

    // MARK: Hosting: what browsers are told

    var enabled: [LinuxExtension] { list.filter { $0.enabled } }

    /// For a tab's browser: content scripts, and the whole API for any
    /// extension page opened in it.
    func pageHost() -> LinuxPane.ExtensionHost {
        host(role: "page", extensions: enabled)
    }

    private func host(role: String, extensions: [LinuxExtension]) -> LinuxPane.ExtensionHost {
        let config: [String: Any] = ["role": role, "runtime": runtime, "extensions": extensions.map(\.descriptor)]
        let json = (try? JSONSerialization.data(withJSONObject: config)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return LinuxPane.ExtensionHost(loader: loader, root: readable(extensions), config: json)
    }

    /// The folders the loader may read from: Search's own extension
    /// runtime, and the extensions' packages.
    func readable(_ extensions: [LinuxExtension]) -> String {
        ([URL(fileURLWithPath: runtime).deletingLastPathComponent().path] + extensions.map(\.root.path)).joined(separator: "\n")
    }

    /// Every tab's browser gets the new list for its next page.
    private func pushConfig() {
        let host = pageHost()
        for tab in app?.allTabs ?? [] where !tab.isPrivate { tab.pane?.setExtensionConfig(host) }
    }

    private func startBackground(_ ext: LinuxExtension, reason: [String: Any]?) {
        guard ext.enabled, ext.background == nil, let url = ext.backgroundURL, let app else { return }
        let pane = app.makeHiddenPane()
        pane.extensionID = ext.id
        pane.onExtension = { [weak self, weak pane] json, frame, url, main in
            guard let self, let pane else { return }
            self.receive(json, pane: pane, frame: frame, url: url, main: main)
        }
        LinuxExtensions.log("background \(ext.name) at \(url)")
        ext.background = pane
        ext.backgroundReady = false
        pane.start(url: url, transparent: false, trusted: false, privateSession: false,
                   extensions: host(role: "background", extensions: [ext]))
        let event: (String, [Any]) = reason.map { ("runtime.onInstalled", [$0]) } ?? ("runtime.onStartup", [])
        whenReady(ext) { [weak self] in self?.fire(ext, event.0, event.1) }
    }

    private func whenReady(_ ext: LinuxExtension, _ body: @escaping () -> Void) {
        if ext.background == nil || ext.backgroundReady { body() } else { ext.waiting.append(body) }
    }

    // MARK: search-extension://

    private func refreshServed() {
        served.lock()
        servedRoots = Dictionary(list.map { ($0.id, ($0.root, $0.backgroundHTML)) }, uniquingKeysWith: { a, _ in a })
        served.unlock()
    }

    static let debug = ProcessInfo.processInfo.environment["SEARCH_DEBUG_EXT"] == "1"
    static func log(_ text: @autoclosure () -> String) {
        if debug { FileHandle.standardError.write(Data("[ext] \(text())\n".utf8)) }
    }

    /// Called on CEF's IO thread.
    func serve(_ url: String) -> (Data, String)? {
        let found = serveFile(url)
        LinuxExtensions.log("serve \(url) -> \(found.map { "\($0.0.count) bytes \($0.1)" } ?? "not found")")
        return found
    }

    private func serveFile(_ url: String) -> (Data, String)? {
        guard let parts = URLComponents(string: url), let id = parts.host else { return nil }
        served.lock()
        let entry = servedRoots[id]
        served.unlock()
        guard let entry else { return nil }
        var path = parts.path.removingPercentEncoding ?? parts.path
        if path.isEmpty || path == "/" { path = "/index.html" }
        if path == "/_generated_background_page.html", let html = entry.background {
            return (Data(html.utf8), "text/html")
        }
        let file = entry.root.appendingPathComponent(String(path.dropFirst())).standardizedFileURL
        // Nothing outside the extension's own folder, however the path is
        // written.
        let base = entry.root.standardizedFileURL.path
        guard file.path.hasPrefix(base + "/"), let data = try? Data(contentsOf: file) else { return nil }
        return (data, LinuxExtensions.mime(file.pathExtension))
    }

    static func mime(_ ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html"
        case "js", "mjs": return "text/javascript"
        case "css": return "text/css"
        case "json", "map": return "application/json"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "webp": return "image/webp"
        case "ico": return "image/x-icon"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "wasm": return "application/wasm"
        case "txt": return "text/plain"
        case "mp3": return "audio/mpeg"
        case "ogg": return "audio/ogg"
        case "wav": return "audio/wav"
        default: return "application/octet-stream"
        }
    }

    // MARK: declarativeNetRequest

    func rebuildRules() {
        var indexes: [LinuxDNR.Index] = []
        for ext in enabled {
            var rules: [LinuxDNR.Rule] = []
            let resources = (ext.manifest["declarative_net_request"] as? [String: Any])?["rule_resources"] as? [[String: Any]] ?? []
            for r in resources {
                guard let id = r["id"] as? String, ext.enabledRulesets.contains(id), let path = r["path"] as? String,
                      let data = try? Data(contentsOf: ext.root.appendingPathComponent(path)),
                      let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { continue }
                rules += raw.compactMap { LinuxDNR.Rule($0, extensionID: ext.id) }
            }
            rules += (ext.dynamicRules + ext.sessionRules).compactMap { LinuxDNR.Rule($0, extensionID: ext.id) }
            if !rules.isEmpty { indexes.append(LinuxDNR.Index(extensionID: ext.id, rules: rules)) }
        }
        dnr.replace(indexes)
        LinuxExtensions.log("network rules: \(indexes.reduce(0) { $0 + $1.count })")
    }

    // MARK: Messages from contexts

    func receive(_ json: String, pane: LinuxPane, frame: String, url: String, main: Bool) {
        LinuxExtensions.log("from \(url) \(main ? "main" : "sub") \(json.prefix(200))")
        guard let m = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let extID = m["ext"] as? String, let ext = find(extID), ext.enabled,
              let t = m["t"] as? String else { return }

        // Who is speaking decides what it may do: a page of the extension
        // itself (search-extension://its-id/), or a content script, which
        // must be one the extension really has for this page.
        let ownPage = url.hasPrefix("search-extension://\(extID)/")
        if !ownPage && !mayRunContent(ext, at: url, in: pane) {
            return LinuxExtensions.log("refused: \(extID) may not run at \(url)")
        }
        let role = ownPage ? (pane === ext.background ? "background" : (m["role"] as? String ?? "page")) : "content"
        let key = "\(ObjectIdentifier(pane).hashValue)|\(frame)|\(extID)"
        let context: Context
        if let known = contexts[key], known.role == role {
            context = known
            context.url = url
        } else {
            context = Context(pane: pane, frame: frame, ext: extID, role: role, url: url, main: main)
            contexts[key] = context
        }

        switch t {
        case "hello":
            dropStale(pane: pane, keeping: url)
        case "ready":
            if pane === ext.background {
                ext.backgroundReady = true
                let waiting = ext.waiting
                ext.waiting = []
                waiting.forEach { $0() }
            }
        case "size":
            if let w = m["w"] as? Int, let h = m["h"] as? Int { onPopupSize?(extID, w, h) }
        case "call":
            guard let id = m["id"] as? Int, let api = m["api"] as? String else { return LinuxExtensions.log("call without id") }
            LinuxExtensions.log("call \(api) from \(role); contexts: \(contexts.values.map { "\($0.role)@\($0.url.suffix(30))" })")
            let args = m["args"] as? [Any] ?? []
            if role == "content" && !LinuxExtensions.contentAPIs.contains(api) {
                return context.send(["t": "reply", "id": id, "error": "\(api) isn't available to content scripts"])
            }
            call(api, args, ext: ext, from: context, id: id)
        case "respond":
            respond(m, from: context)
        case "port.connect":
            connectPort(m, ext: ext, from: context)
        case "port.post":
            guard let id = m["port"] as? String, let port = ports[id] else { return }
            let out: [String: Any] = ["t": "port.message", "port": id, "message": m["message"] ?? NSNull()]
            if port.a.key == context.key { port.b.forEach { $0.send(out) } } else { port.a.send(out) }
        case "port.disconnect":
            guard let id = m["port"] as? String, let port = ports.removeValue(forKey: id) else { return }
            let out: [String: Any] = ["t": "port.disconnect", "port": id]
            if port.a.key == context.key { port.b.forEach { $0.send(out) } } else { port.a.send(out) }
        default:
            break
        }
    }

    static let contentAPIs: Set<String> = [
        "runtime.sendMessage", "storage.get", "storage.set", "storage.remove", "storage.clear",
        "storage.getBytesInUse", "i18n.getAcceptLanguages", "i18n.detectLanguage",
    ]

    private func mayRunContent(_ ext: LinuxExtension, at url: String, in pane: LinuxPane) -> Bool {
        if app?.tab(of: pane) == nil { return false }
        for cs in ext.contentScripts {
            let matches = cs["matches"] as? [String] ?? []
            if matches.contains(where: { LinuxExtensions.matches(pattern: $0, url: url) }) { return true }
        }
        // chrome.scripting into a page the extension may reach.
        return ext.mayRead(url) || ext.activeTabGrant == app?.tab(of: pane)?.id
    }

    /// A page that moved on leaves its contexts behind; they go once the
    /// frame says hello from somewhere else.
    private func dropStale(pane: LinuxPane, keeping url: String) {
        let id = ObjectIdentifier(pane).hashValue
        let current = LinuxExtensions.withoutFragment(url)
        contexts = contexts.filter { _, c in
            guard c.pane != nil else { return false }
            guard let p = c.pane, ObjectIdentifier(p).hashValue == id, c.main else { return true }
            return LinuxExtensions.withoutFragment(c.url) == current
        }
    }

    static func withoutFragment(_ url: String) -> String {
        url.split(separator: "#", maxSplits: 1).first.map(String.init) ?? url
    }

    private func reply(_ to: Context, _ id: Int, _ result: Any?) {
        to.send(["t": "reply", "id": id, "result": result ?? NSNull()])
    }

    private func fail(_ to: Context, _ id: Int, _ message: String) {
        to.send(["t": "reply", "id": id, "error": message])
    }

    // MARK: Events to contexts

    /// To every page of an extension (its background first), not to content
    /// scripts.
    func fire(_ ext: LinuxExtension, _ name: String, _ args: [Any]) {
        let message: [String: Any] = ["t": "event", "name": name, "args": args]
        for c in contexts.values where c.ext == ext.id && c.role != "content" { c.send(message) }
    }

    func fireAll(_ name: String, _ args: (LinuxExtension) -> [Any]?) {
        for ext in enabled {
            guard let a = args(ext) else { continue }
            whenReady(ext) { [weak self] in self?.fire(ext, name, a) }
        }
    }

    // MARK: runtime.sendMessage and tabs.sendMessage

    private func send(_ message: Any, to targets: [Context], from origin: Context, call: Int, sender: [String: Any]) {
        guard !targets.isEmpty else {
            return fail(origin, call, "Could not establish connection. Receiving end does not exist.")
        }
        let replyID = "r\(nextReply)"
        nextReply += 1
        replies[replyID] = Reply(origin: origin, call: call, waiting: targets.count, collect: false)
        for target in targets {
            target.send(["t": "event", "name": "runtime.onMessage", "args": [message, sender], "reply": replyID])
        }
    }

    private func respond(_ m: [String: Any], from context: Context) {
        guard let id = m["reply"] as? String, var r = replies[id] else { return }
        if r.collect {
            r.results.append(["frameId": context.main ? 0 : 1, "result": m["result"] ?? NSNull()])
            r.waiting -= 1
            if let error = m["error"] as? String, !error.isEmpty, r.waiting == 0, r.results.count == 1 {
                replies[id] = nil
                return fail(r.origin, r.call, error)
            }
            if r.waiting <= 0 {
                replies[id] = nil
                reply(r.origin, r.call, r.results)
            } else {
                replies[id] = r
            }
            return
        }
        if m["none"] as? Bool == true {
            r.waiting -= 1
            if r.waiting <= 0 {
                replies[id] = nil
                reply(r.origin, r.call, nil)
            } else {
                replies[id] = r
            }
            return
        }
        replies[id] = nil
        reply(r.origin, r.call, m["result"])
    }

    private func sender(of c: Context) -> [String: Any] {
        var s: [String: Any] = ["id": c.ext, "url": c.url, "frameId": c.main ? 0 : 1]
        if let origin = URL(string: c.url), let scheme = origin.scheme, let host = origin.host {
            s["origin"] = "\(scheme)://\(host)"
        }
        if c.role == "content", let pane = c.pane, let tab = app?.tab(of: pane), let ext = find(c.ext) {
            s["tab"] = tabInfo(tab, for: ext)
            s["documentId"] = c.frame
        }
        return s
    }

    // MARK: Ports

    private func connectPort(_ m: [String: Any], ext: LinuxExtension, from origin: Context) {
        guard let id = m["port"] as? String else { return }
        let target = m["target"] as? String
        var targets: [Context]
        if let target, target.hasPrefix("tab:"), let tabID = Int(target.dropFirst(4)) {
            targets = contexts.values.filter { c in
                c.ext == ext.id && c.role == "content" && c.pane.flatMap { app?.tab(of: $0)?.id } == tabID
            }
        } else {
            targets = contexts.values.filter { $0.ext == ext.id && $0.role != "content" && $0.key != origin.key }
        }
        guard !targets.isEmpty else {
            if ext.background != nil && !ext.backgroundReady {
                whenReady(ext) { [weak self] in self?.connectPort(m, ext: ext, from: origin) }
                return
            }
            return origin.send(["t": "port.disconnect", "port": id])
        }
        ports[id] = Port(a: origin, b: targets)
        let info: [String: Any] = ["id": id, "name": m["name"] as? String ?? "", "sender": sender(of: origin)]
        for t in targets { t.send(["t": "event", "name": "runtime.onConnect", "args": [info]]) }
    }

    // MARK: Tabs

    func tabInfo(_ tab: LinuxTab, for ext: LinuxExtension) -> [String: Any] {
        guard let app else { return [:] }
        var info: [String: Any] = [
            "id": tab.id, "index": app.allTabs.firstIndex { $0 === tab } ?? 0, "windowId": 1,
            "active": app.activeTab === tab, "highlighted": app.activeTab === tab, "selected": app.activeTab === tab,
            "pinned": false, "audible": false, "discarded": false, "autoDiscardable": true,
            "incognito": tab.isPrivate, "status": tab.loading ? "loading" : "complete",
            "groupId": -1, "mutedInfo": ["muted": false], "width": app.pageSize.width, "height": app.pageSize.height,
        ]
        // A tab's address and title only for an extension that may see
        // them, as in Chrome.
        if ext.permissions.contains("tabs") || ext.mayRead(tab.url) || ext.activeTabGrant == tab.id {
            info["url"] = tab.url
            info["title"] = tab.title
            if let host = URL(string: tab.url)?.host { info["favIconUrl"] = "https://\(host)/favicon.ico" }
        }
        return info
    }

    /// The person used an extension's button on this tab.
    func grantActiveTab(_ ext: LinuxExtension, _ tab: LinuxTab?) {
        guard ext.permissions.contains("activeTab"), let tab, !tab.isPrivate else { return }
        ext.activeTabGrant = tab.id
    }

    func tabEvent(_ name: String, _ tab: LinuxTab, change: [String: Any]? = nil) {
        // Going somewhere else ends an activeTab grant.
        if name == "tabs.onUpdated", change?["url"] != nil {
            for ext in list where ext.activeTabGrant == tab.id {
                if let host = URL(string: tab.url)?.host, host == ext.grantedHost { continue }
                ext.activeTabGrant = nil
            }
        }
        guard tab.isPrivate == false else { return }  // private tabs stay out of extensions
        fireAll(name) { ext in
            let info = self.tabInfo(tab, for: ext)
            switch name {
            case "tabs.onUpdated":
                var c = change ?? [:]
                if info["url"] == nil { c["url"] = nil; c["title"] = nil }
                return c.isEmpty ? nil : [tab.id, c, info]
            case "tabs.onActivated": return [["tabId": tab.id, "windowId": 1]]
            case "tabs.onRemoved": return [tab.id, ["windowId": 1, "isWindowClosing": false]]
            default: return [info]
            }
        }
    }

    func navigationEvent(_ name: String, _ tab: LinuxTab) {
        guard !tab.isPrivate else { return }
        fireAll(name) { ext in
            ext.permissions.contains("webNavigation")
                ? [["tabId": tab.id, "url": tab.url, "frameId": 0, "parentFrameId": -1, "timeStamp": Date().timeIntervalSince1970 * 1000]]
                : nil
        }
    }

    // MARK: The API

    private func call(_ api: String, _ a: [Any], ext: LinuxExtension, from c: Context, id: Int) {
        let arg = { (i: Int) -> Any? in i < a.count && !(a[i] is NSNull) ? a[i] : nil }
        switch api {
        // storage
        case "storage.get":
            let area = arg(0) as? String ?? "local"
            let all = read(ext.id, area)
            var out: [String: Any] = [:]
            switch arg(1) {
            case let key as String: if let v = all[key] { out[key] = v }
            case let keys as [String]: for k in keys { if let v = all[k] { out[k] = v } }
            case let defaults as [String: Any]: for (k, d) in defaults { out[k] = all[k] ?? d }
            default: out = all
            }
            reply(c, id, out)
        case "storage.set":
            let area = arg(0) as? String ?? "local"
            var all = read(ext.id, area)
            var changes: [String: Any] = [:]
            for (k, v) in arg(1) as? [String: Any] ?? [:] {
                var change: [String: Any] = ["newValue": v]
                if let old = all[k] { change["oldValue"] = old }
                changes[k] = change
                all[k] = v
            }
            write(ext.id, area, all)
            reply(c, id, nil)
            storageChanged(ext, changes, area)
        case "storage.remove", "storage.clear":
            let area = arg(0) as? String ?? "local"
            var all = read(ext.id, area)
            let keys: [String] = api == "storage.clear" ? Array(all.keys)
                : (arg(1) as? [String] ?? (arg(1) as? String).map { [$0] } ?? [])
            var changes: [String: Any] = [:]
            for k in keys { if let old = all.removeValue(forKey: k) { changes[k] = ["oldValue": old] } }
            write(ext.id, area, all)
            reply(c, id, nil)
            storageChanged(ext, changes, area)
        case "storage.getBytesInUse":
            let all = read(ext.id, arg(0) as? String ?? "local")
            let data = try? JSONSerialization.data(withJSONObject: all)
            reply(c, id, data?.count ?? 0)

        // runtime
        case "runtime.sendMessage":
            if let other = arg(0) as? String, other != ext.id {
                return fail(c, id, "Messages to other extensions aren't supported yet.")
            }
            let message = arg(1) ?? NSNull()
            let targets = contexts.values.filter { $0.ext == ext.id && $0.role != "content" && $0.key != c.key }
            if targets.isEmpty, ext.background != nil, !ext.backgroundReady {
                return whenReady(ext) { [weak self] in self?.call(api, a, ext: ext, from: c, id: id) }
            }
            send(message, to: Array(targets), from: c, call: id, sender: sender(of: c))
        case "runtime.openOptionsPage":
            if let page = ext.optionsPage { app?.openTab("search-extension://\(ext.id)/\(page)", active: true) }
            reply(c, id, nil)
        case "runtime.reload":
            reload(ext)
        case "runtime.getContexts":
            reply(c, id, contexts.values.filter { $0.ext == ext.id && $0.role != "content" }.map {
                ["contextType": $0.role == "background" ? "BACKGROUND" : $0.role == "popup" ? "POPUP" : "TAB",
                 "documentUrl": $0.url, "frameId": $0.main ? 0 : 1, "incognito": false, "tabId": -1, "windowId": 1]
            })

        // tabs
        case "tabs.query":
            reply(c, id, queryTabs(arg(0) as? [String: Any] ?? [:], ext: ext).map { tabInfo($0, for: ext) })
        case "tabs.get":
            guard let tabID = arg(0) as? Int, let tab = app?.tab(id: tabID) else { return fail(c, id, "No tab with id: \(arg(0) ?? "?").") }
            reply(c, id, tabInfo(tab, for: ext))
        case "tabs.create":
            let props = arg(0) as? [String: Any] ?? [:]
            var url = props["url"] as? String ?? ""
            if !url.isEmpty, !url.contains(":") { url = "search-extension://\(ext.id)/\(url.hasPrefix("/") ? String(url.dropFirst()) : url)" }
            guard let tab = app?.openTab(url, active: props["active"] as? Bool ?? true) else { return fail(c, id, "No window") }
            reply(c, id, tabInfo(tab, for: ext))
        case "tabs.update":
            let tabID = arg(0) as? Int ?? app?.activeTab?.id
            guard let tabID, let tab = app?.tab(id: tabID) else { return fail(c, id, "No tab") }
            let props = arg(1) as? [String: Any] ?? [:]
            app?.updateTab(tab, url: props["url"] as? String, active: props["active"] as? Bool)
            reply(c, id, tabInfo(tab, for: ext))
        case "tabs.remove":
            for tabID in arg(0) as? [Int] ?? [] { app?.closeTab(tabID) }
            reply(c, id, nil)
        case "tabs.reload":
            if let tab = (arg(0) as? Int).flatMap({ app?.tab(id: $0) }) ?? app?.activeTab { app?.reloadTab(tab) }
            reply(c, id, nil)
        case "tabs.duplicate":
            guard let tabID = arg(0) as? Int, let tab = app?.tab(id: tabID),
                  let copy = app?.openTab(tab.url, active: true) else { return fail(c, id, "No tab") }
            reply(c, id, tabInfo(copy, for: ext))
        case "tabs.sendMessage":
            guard let tabID = arg(0) as? Int else { return fail(c, id, "No tab id") }
            let options = arg(2) as? [String: Any]
            let wantFrame = options?["frameId"] as? Int
            let targets = contexts.values.filter { t in
                t.ext == ext.id && t.role == "content" && t.pane.flatMap { app?.tab(of: $0)?.id } == tabID
                    && (wantFrame == nil || (wantFrame == 0) == t.main)
            }
            send(arg(1) ?? NSNull(), to: Array(targets), from: c, call: id, sender: sender(of: c))
        case "tabs.setZoom":
            reply(c, id, nil)

        // scripting
        case "scripting.executeScript", "scripting.insertCSS":
            execute(api, arg(0) as? [String: Any] ?? [:], ext: ext, from: c, id: id)
        case "scripting.removeCSS":
            reply(c, id, nil)
        case "scripting.registerContentScripts":
            for s in arg(0) as? [[String: Any]] ?? [] {
                var script = s
                script["run_at"] = s["runAt"] ?? "document_idle"
                script["all_frames"] = s["allFrames"] ?? false
                script["exclude_matches"] = s["excludeMatches"]
                ext.registeredScripts.removeAll { ($0["id"] as? String) == (s["id"] as? String) }
                ext.registeredScripts.append(script)
            }
            pushConfig()
            reply(c, id, nil)
        case "scripting.unregisterContentScripts":
            let ids = (arg(0) as? [String: Any])?["ids"] as? [String]
            ext.registeredScripts.removeAll { ids == nil || ids!.contains($0["id"] as? String ?? "") }
            pushConfig()
            reply(c, id, nil)
        case "scripting.getRegisteredContentScripts":
            reply(c, id, ext.registeredScripts)

        // action
        case "action.setBadgeText":
            ext.badgeText = (arg(0) as? [String: Any])?["text"] as? String ?? ""
            onChange?()
            reply(c, id, nil)
        case "action.getBadgeText": reply(c, id, ext.badgeText)
        case "action.setBadgeBackgroundColor":
            let color = (arg(0) as? [String: Any])?["color"]
            if let s = color as? String { ext.badgeColor = s }
            if let rgba = color as? [Int], rgba.count >= 3 { ext.badgeColor = String(format: "#%02x%02x%02x", rgba[0], rgba[1], rgba[2]) }
            onChange?()
            reply(c, id, nil)
        case "action.setTitle":
            ext.title = (arg(0) as? [String: Any])?["title"] as? String ?? ext.name
            onChange?()
            reply(c, id, nil)
        case "action.getTitle": reply(c, id, ext.title)
        case "action.setIcon":
            if let path = (arg(0) as? [String: Any])?["path"] { ext.icon = LinuxExtension.bestIcon(path) ?? ext.icon }
            onChange?()
            reply(c, id, nil)
        case "action.setPopup":
            let popup = (arg(0) as? [String: Any])?["popup"] as? String ?? ""
            ext.popup = popup.isEmpty ? nil : popup
            onChange?()
            reply(c, id, nil)
        case "action.getPopup":
            reply(c, id, ext.popup.map { "search-extension://\(ext.id)/\($0)" } ?? "")
        case "action.openPopup":
            app?.openPopup(ext)
            reply(c, id, nil)

        // declarativeNetRequest
        case "dnr.updateDynamicRules", "dnr.updateSessionRules":
            let change = arg(0) as? [String: Any] ?? [:]
            let remove = Set(change["removeRuleIds"] as? [Int] ?? [])
            let add = change["addRules"] as? [[String: Any]] ?? []
            var rules = api == "dnr.updateDynamicRules" ? ext.dynamicRules : ext.sessionRules
            rules.removeAll { remove.contains($0["id"] as? Int ?? -1) }
            rules += add
            if api == "dnr.updateDynamicRules" { ext.dynamicRules = rules; save() } else { ext.sessionRules = rules }
            rebuildRules()
            reply(c, id, nil)
        case "dnr.getDynamicRules": reply(c, id, ext.dynamicRules)
        case "dnr.getSessionRules": reply(c, id, ext.sessionRules)
        case "dnr.updateEnabledRulesets":
            let change = arg(0) as? [String: Any] ?? [:]
            ext.enabledRulesets.subtract(change["disableRulesetIds"] as? [String] ?? [])
            ext.enabledRulesets.formUnion(change["enableRulesetIds"] as? [String] ?? [])
            save()
            rebuildRules()
            reply(c, id, nil)
        case "dnr.getEnabledRulesets": reply(c, id, Array(ext.enabledRulesets))

        // permissions
        case "permissions.contains", "permissions.request":
            let asked = arg(0) as? [String: Any] ?? [:]
            let optional = Set((ext.manifest["optional_permissions"] as? [String] ?? []) + (ext.manifest["optional_host_permissions"] as? [String] ?? []))
            let perms = asked["permissions"] as? [String] ?? []
            let origins = asked["origins"] as? [String] ?? []
            let have = perms.allSatisfy { ext.permissions.contains($0) || (api == "permissions.request" && optional.contains($0)) }
                && origins.allSatisfy { o in ext.hostPermissions.contains(o) || ext.hostPermissions.contains("<all_urls>")
                    || (api == "permissions.request" && optional.contains(o)) }
            reply(c, id, have)
        case "permissions.getAll":
            reply(c, id, ["permissions": Array(ext.permissions.filter { !$0.contains("://") }), "origins": ext.hostPermissions])

        // the rest
        case "commands.getAll":
            let commands = ext.manifest["commands"] as? [String: Any] ?? [:]
            reply(c, id, commands.map { name, v in
                ["name": name, "description": (v as? [String: Any])?["description"] as? String ?? "", "shortcut": ""]
            })
        case "contextMenus.create":
            reply(c, id, nil)
        case "notifications.create":
            let notificationID = arg(0) as? String ?? UUID().uuidString
            let options = arg(1) as? [String: Any] ?? [:]
            LinuxNotify.show(title: options["title"] as? String ?? ext.name, body: options["message"] as? String ?? "")
            reply(c, id, notificationID)
        case "webNavigation.getAllFrames":
            guard let tabID = (arg(0) as? [String: Any])?["tabId"] as? Int, let tab = app?.tab(id: tabID) else { return reply(c, id, []) }
            reply(c, id, [["frameId": 0, "parentFrameId": -1, "url": tab.url, "errorOccurred": false]])
        case "offscreen.createDocument":
            guard ext.offscreen == nil, let app, let path = (arg(0) as? [String: Any])?["url"] as? String else {
                return fail(c, id, "Only a single offscreen document may be created.")
            }
            let pane = app.makeHiddenPane()
            pane.extensionID = ext.id
            pane.onExtension = { [weak self, weak pane] json, frame, url, main in
                guard let self, let pane else { return }
                self.receive(json, pane: pane, frame: frame, url: url, main: main)
            }
            ext.offscreen = pane
            pane.start(url: "search-extension://\(ext.id)/\(path.hasPrefix("/") ? String(path.dropFirst()) : path)",
                       transparent: false, trusted: false, privateSession: false,
                       extensions: host(role: "offscreen", extensions: [ext]))
            reply(c, id, nil)
        case "offscreen.closeDocument":
            ext.offscreen?.close()
            ext.offscreen = nil
            reply(c, id, nil)
        case "offscreen.hasDocument":
            reply(c, id, ext.offscreen != nil)
        default:
            fail(c, id, "\(api) isn't supported in Search on Linux yet.")
        }
    }

    private func queryTabs(_ q: [String: Any], ext: LinuxExtension) -> [LinuxTab] {
        guard let app else { return [] }
        return app.allTabs.filter { tab in
            if tab.isPrivate { return false }
            if let active = q["active"] as? Bool, active != (app.activeTab === tab) { return false }
            if let status = q["status"] as? String, status != (tab.loading ? "loading" : "complete") { return false }
            if let title = q["title"] as? String, !LinuxExtensions.glob(title, tab.title) { return false }
            if let patterns = (q["url"] as? [String]) ?? (q["url"] as? String).map({ [$0] }) {
                guard ext.permissions.contains("tabs") || ext.mayRead(tab.url) else { return false }
                if !patterns.contains(where: { LinuxExtensions.matches(pattern: $0, url: tab.url) }) { return false }
            }
            return true
        }
    }

    private func execute(_ api: String, _ details: [String: Any], ext: LinuxExtension, from c: Context, id: Int) {
        let target = details["target"] as? [String: Any] ?? [:]
        guard let tabID = (target["tabId"] as? Int) ?? app?.activeTab?.id, let tab = app?.tab(id: tabID), let pane = tab.pane else {
            return fail(c, id, "No tab with id: \(target["tabId"] ?? "?").")
        }
        guard ext.mayRead(tab.url) || ext.activeTabGrant == tab.id else {
            return fail(c, id, "Cannot access contents of the page. Extension manifest must request permission to access the respective host.")
        }
        let replyID = "r\(nextReply)"
        nextReply += 1
        var m: [String: Any] = ["t": "exec", "ext": ext.id, "reply": replyID, "world": details["world"] as? String ?? "ISOLATED"]
        if api == "scripting.insertCSS" {
            m["css"] = details["css"] as? String ?? ""
            m["cssFiles"] = details["files"] as? [String] ?? []
        } else {
            m["func"] = details["func"]
            m["args"] = details["args"] ?? []
            m["files"] = details["files"]
            m["code"] = details["code"]
        }
        // A context answers for the frame it's in; the main frame unless
        // every frame was asked for, which this counts as one for now.
        replies[replyID] = Reply(origin: c, call: id, waiting: 1, collect: true)
        guard let data = try? JSONSerialization.data(withJSONObject: m), let json = String(data: data, encoding: .utf8) else { return }
        pane.deliver(json, frame: nil)
    }

    // MARK: Storage

    private func storageFile(_ id: String) -> URL { storageFolder.appendingPathComponent("\(id).json") }

    private func read(_ id: String, _ area: String) -> [String: Any] {
        if area == "session" { return session[id] ?? [:] }
        if area == "managed" { return [:] }
        guard let data = try? Data(contentsOf: storageFile(id)),
              let all = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return all[area] as? [String: Any] ?? [:]
    }

    private func write(_ id: String, _ area: String, _ values: [String: Any]) {
        if area == "session" { session[id] = values; return }
        var all = (try? Data(contentsOf: storageFile(id))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        all[area] = values
        if let data = try? JSONSerialization.data(withJSONObject: all) { try? data.write(to: storageFile(id), options: .atomic) }
    }

    private func storageChanged(_ ext: LinuxExtension, _ changes: [String: Any], _ area: String) {
        guard !changes.isEmpty else { return }
        let message: [String: Any] = ["t": "event", "name": "storage.onChanged", "args": [changes, area]]
        for c in contexts.values where c.ext == ext.id { c.send(message) }
    }

    // MARK: Match patterns

    static func matches(pattern: String, url: String) -> Bool {
        if pattern == "<all_urls>" { return url.hasPrefix("http") || url.hasPrefix("file:") || url.hasPrefix("ws") }
        guard let schemeEnd = pattern.range(of: "://"), let u = URLComponents(string: url), let scheme = u.scheme else { return false }
        let pScheme = String(pattern[..<schemeEnd.lowerBound])
        if pScheme == "*" ? !(scheme == "http" || scheme == "https") : pScheme != scheme { return false }
        let rest = pattern[schemeEnd.upperBound...]
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        let pHost = String(rest[..<slash])
        let pPath = slash < rest.endIndex ? String(rest[slash...]) : "/*"
        let host = u.host ?? ""
        if pHost != "*" && scheme != "file" {
            if pHost.hasPrefix("*.") {
                let base = String(pHost.dropFirst(2))
                if host != base && !host.hasSuffix("." + base) { return false }
            } else if host != pHost { return false }
        }
        return glob(pPath, u.percentEncodedPath + (u.percentEncodedQuery.map { "?" + $0 } ?? ""))
    }

    static func glob(_ pattern: String, _ text: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: pattern)
            .replacingOccurrences(of: "\\*", with: ".*").replacingOccurrences(of: "\\?", with: ".")
        return text.range(of: "^" + escaped + "$", options: .regularExpression) != nil
    }
}

/// Work back onto GTK's main loop from anywhere (a Task, an IO thread).
enum LinuxMain {
    private final class Box {
        let body: () -> Void
        init(_ body: @escaping () -> Void) { self.body = body }
    }

    static func async(_ body: @escaping () -> Void) {
        let box = Unmanaged.passRetained(Box(body)).toOpaque()
        g_idle_add_full(G_PRIORITY_DEFAULT, { data in
            Unmanaged<Box>.fromOpaque(data!).takeRetainedValue().body()
            return 0
        }, box, nil)
    }
}

/// chrome.notifications, through the desktop's notification service.
enum LinuxNotify {
    static func show(title: String, body: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/gdbus")
        p.arguments = ["call", "--session", "--dest", "org.freedesktop.Notifications",
                       "--object-path", "/org/freedesktop/Notifications",
                       "--method", "org.freedesktop.Notifications.Notify",
                       "Search", "0", "", title, body, "[]", "{}", "-1"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }
}
