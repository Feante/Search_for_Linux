import Foundation

/// What Settings holds, kept as one small JSON file in Search's data folder
/// (`~/.local/share/search-linux/settings.json`). A file that's missing,
/// unreadable or from another version just gives the defaults; a key it
/// doesn't know is dropped; a value out of range is put back in range.
struct SettingsValues: Codable, Equatable {
    /// How Chromium draws: 0 software, 1 GPU with shared frames, 2 GPU with
    /// frames read back. Read once at launch, so a change waits for a restart.
    var gpuMode: Int32 = 2
    /// The most often a page may draw. Lower saves battery on a page that animates.
    var frameRate = 60
    /// "system", "light" or "dark".
    var theme = "system"
    var glass = true
    var grain = 0.5
    /// The search engine's `Engine` raw value, and its template when "custom".
    var engine = "google"
    var customEngine = ""
    /// Where a new tab starts: empty is the blank tab, otherwise an address.
    var homepage = ""
    /// Zoom a new page starts at, in Chromium's steps (0.5 a notch, 0 is 100%).
    var zoom = 0.0
    /// Keep the column folded away until it's asked for.
    var foldColumn = false

    static let frameRates = [30, 60, 90, 120, 144]

    init() {}

    init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: Keys.self)
        var d = SettingsValues()
        func get<T: Decodable>(_ key: Keys, _ fallback: T) -> T {
            (try? c?.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        d.gpuMode = get(.gpuMode, d.gpuMode)
        d.frameRate = get(.frameRate, d.frameRate)
        d.theme = get(.theme, d.theme)
        d.glass = get(.glass, d.glass)
        d.grain = get(.grain, d.grain)
        d.engine = get(.engine, d.engine)
        d.customEngine = get(.customEngine, d.customEngine)
        d.homepage = get(.homepage, d.homepage)
        d.zoom = get(.zoom, d.zoom)
        d.foldColumn = get(.foldColumn, d.foldColumn)
        self = d.clamped()
    }

    private enum Keys: String, CodingKey {
        case gpuMode, frameRate, theme, glass, grain, engine, customEngine, homepage, zoom, foldColumn
    }

    func clamped() -> SettingsValues {
        var s = self
        if !(0...2).contains(s.gpuMode) { s.gpuMode = 2 }
        s.frameRate = min(240, max(15, s.frameRate))
        if !["system", "light", "dark"].contains(s.theme) { s.theme = "system" }
        s.grain = min(1, max(0, s.grain))
        if Engine(rawValue: s.engine) == nil { s.engine = Engine.standard.rawValue }
        s.zoom = min(5, max(-3, s.zoom))
        return s
    }
}

final class SearchSettings {
    static let shared = SearchSettings()

    private(set) var values: SettingsValues
    private let file: URL
    /// What the running Chromium was started with, so Settings can say a
    /// restart is needed when the saved choice differs.
    let launchedGPUMode: Int32

    var gpuMode: Int32 { values.gpuMode }

    private init() {
        let base = ProcessInfo.processInfo.environment["XDG_DATA_HOME"]
            ?? NSHomeDirectory() + "/.local/share"
        let folder = URL(fileURLWithPath: base).appendingPathComponent("search-linux")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = folder.appendingPathComponent("settings.json")
        let loaded = (try? Data(contentsOf: file))
            .flatMap { try? JSONDecoder().decode(SettingsValues.self, from: $0) } ?? SettingsValues()
        values = loaded
        launchedGPUMode = loaded.gpuMode
    }

    /// Changes one or more values, then writes the file if anything changed.
    @discardableResult
    func update(_ change: (inout SettingsValues) -> Void) -> Bool {
        var next = values
        change(&next)
        next = next.clamped()
        guard next != values else { return false }
        values = next
        save()
        return true
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(values) else { return }
        // Atomic: written to a side file and moved over, so a crash never
        // leaves half a file.
        do {
            try data.write(to: file, options: .atomic)
        } catch {
            FileHandle.standardError.write(Data("settings: not saved: \(error)\n".utf8))
        }
    }

    /// The search template a typed query goes to.
    var searchTemplate: String {
        (Engine(rawValue: values.engine) ?? .standard).template(custom: values.customEngine)
    }
}
