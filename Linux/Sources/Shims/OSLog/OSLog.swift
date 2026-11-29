// os.Logger on Linux: the same calls, written to standard error, which the
// journal keeps when Search runs from its .desktop file.
import Foundation

public struct Logger: Sendable {
    let subsystem: String
    let category: String

    public init(subsystem: String, category: String) {
        self.subsystem = subsystem
        self.category = category
    }

    public init() { self.init(subsystem: "search", category: "default") }

    private func write(_ level: String, _ message: String) {
        let line = "[\(category)] \(level): \(message)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }

    public func debug(_ message: String) {
        if ProcessInfo.processInfo.environment["SEARCH_DEBUG"] != nil { write("debug", message) }
    }
    public func info(_ message: String) { write("info", message) }
    public func notice(_ message: String) { write("notice", message) }
    public func log(_ message: String) { write("log", message) }
    public func warning(_ message: String) { write("warning", message) }
    public func error(_ message: String) { write("error", message) }
    public func fault(_ message: String) { write("fault", message) }
}
