import Foundation

/// A small activity log: kept in memory for the app's Activity window and appended to a file
/// so a failed backup can be diagnosed afterwards. It never records cookies, tokens or passwords.
public final class Log: @unchecked Sendable {
    public enum Level: String, Sendable, Codable {
        case debug, info, warning, error
    }

    public struct Line: Sendable, Identifiable, Equatable {
        public let id: Int
        public let date: Date
        public let level: Level
        public let message: String
    }

    private let lock = NSLock()
    private var lines: [Line] = []
    private var nextID = 1
    private let capacity: Int
    private let fileURL: URL?
    private var handle: FileHandle?
    private var listeners: [Int: @Sendable (Line) -> Void] = [:]
    private var nextListenerID = 1
    private let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    public init(fileURL: URL? = nil, capacity: Int = 2000) {
        self.fileURL = fileURL
        self.capacity = capacity
        if let fileURL {
            let fm = FileManager.default
            try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Keep one previous log; start a new file once the current one passes 4 MB.
            if let size = (try? fm.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value, size > 4_000_000 {
                let old = fileURL.deletingPathExtension().appendingPathExtension("previous.log")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: fileURL, to: old)
            }
            if !fm.fileExists(atPath: fileURL.path) {
                fm.createFile(atPath: fileURL.path, contents: nil)
            }
            handle = try? FileHandle(forWritingTo: fileURL)
            _ = try? handle?.seekToEnd()
        }
    }

    deinit {
        try? handle?.close()
    }

    /// The default log file: ~/Library/Logs/Savebox/savebox.log
    public static func defaultFileURL() -> URL {
        let logs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library")
        return logs.appendingPathComponent("Logs/Savebox/savebox.log")
    }

    public var logFileURL: URL? { fileURL }

    public func debug(_ message: String) { write(.debug, message) }
    public func info(_ message: String) { write(.info, message) }
    public func warning(_ message: String) { write(.warning, message) }
    public func error(_ message: String) { write(.error, message) }

    public func recent(limit: Int = 500) -> [Line] {
        lock.lock(); defer { lock.unlock() }
        return Array(lines.suffix(limit))
    }

    /// Calls `listener` for every new line. Returns a token for `removeListener`.
    @discardableResult
    public func addListener(_ listener: @escaping @Sendable (Line) -> Void) -> Int {
        lock.lock(); defer { lock.unlock() }
        let id = nextListenerID
        nextListenerID += 1
        listeners[id] = listener
        return id
    }

    public func removeListener(_ token: Int) {
        lock.lock(); defer { lock.unlock() }
        listeners[token] = nil
    }

    private func write(_ level: Level, _ message: String) {
        lock.lock()
        let line = Line(id: nextID, date: Date(), level: level, message: message)
        nextID += 1
        lines.append(line)
        if lines.count > capacity { lines.removeFirst(lines.count - capacity) }
        if let handle {
            let text = "\(formatter.string(from: line.date)) [\(level.rawValue)] \(message)\n"
            try? handle.write(contentsOf: Data(text.utf8))
        }
        let current = Array(listeners.values)
        lock.unlock()
        for listener in current { listener(line) }
    }
}

/// Abstracts waiting so tests run instantly.
public protocol Sleeper: Sendable {
    func sleep(seconds: Double) async throws
}

public struct RealSleeper: Sleeper {
    public init() {}
    public func sleep(seconds: Double) async throws {
        guard seconds > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}
