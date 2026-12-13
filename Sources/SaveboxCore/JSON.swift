import Foundation

/// A forgiving view over parsed JSON.
///
/// Instagram's responses are large, loosely typed and change shape between releases: ids arrive
/// as numbers or strings, optional objects are `null` or missing. Reading through this wrapper
/// never traps; absent or mistyped values simply come back as nil.
public struct JSON: @unchecked Sendable {
    public let raw: Any?

    public init(_ raw: Any?) {
        self.raw = raw is NSNull ? nil : raw
    }

    public init(data: Data) throws {
        self.init(try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
    }

    public var exists: Bool { raw != nil }

    public subscript(key: String) -> JSON {
        JSON((raw as? [String: Any])?[key])
    }

    public subscript(index: Int) -> JSON {
        guard let array = raw as? [Any], array.indices.contains(index) else { return JSON(nil) }
        return JSON(array[index])
    }

    public var array: [JSON] {
        (raw as? [Any])?.map(JSON.init) ?? []
    }

    public var dictionary: [String: Any]? {
        raw as? [String: Any]
    }

    /// A string, or a number rendered as one (ids). Booleans are not strings.
    public var string: String? {
        if let s = raw as? String { return s }
        if let n = raw as? NSNumber, !Self.isBool(n) { return n.stringValue }
        return nil
    }

    public var int: Int? {
        if let n = raw as? NSNumber, !Self.isBool(n) { return n.intValue }
        if let s = raw as? String { return Int(s) ?? Double(s).map { Int($0) } }
        return nil
    }

    public var double: Double? {
        if let n = raw as? NSNumber, !Self.isBool(n) { return n.doubleValue }
        if let s = raw as? String { return Double(s) }
        return nil
    }

    public var bool: Bool? {
        if let n = raw as? NSNumber {
            if Self.isBool(n) { return n.boolValue }
            return n.intValue != 0
        }
        if let s = raw as? String {
            switch s.lowercased() {
            case "true", "1": return true
            case "false", "0": return false
            default: return nil
            }
        }
        return nil
    }

    public var url: URL? {
        guard let s = raw as? String, !s.isEmpty, let u = URL(string: s), u.scheme != nil else { return nil }
        return u
    }

    /// Re-serialises this value (objects and arrays only).
    public func data(pretty: Bool = false) -> Data? {
        guard let raw, JSONSerialization.isValidJSONObject(raw) else { return nil }
        var options: JSONSerialization.WritingOptions = [.withoutEscapingSlashes]
        if pretty { options.insert(.prettyPrinted); options.insert(.sortedKeys) }
        return try? JSONSerialization.data(withJSONObject: raw, options: options)
    }

    private static func isBool(_ n: NSNumber) -> Bool {
        CFGetTypeID(n) == CFBooleanGetTypeID()
    }
}
