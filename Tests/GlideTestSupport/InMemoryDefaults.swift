import Foundation

/// `UserDefaults` for tests, kept in this process. A real `UserDefaults(suiteName:)` makes the system's preferences
/// service (cfprefsd) write a file in ~/Library/Preferences, which `removePersistentDomain` doesn't delete and a
/// changed HOME doesn't redirect; thousands of them stop the service for every app on the Mac.
///
/// Use it as the real one: objects with the same suite name share their values, any of them can read or remove
/// another domain by name, and values convert between types the same way. Unlike the real one, it sees only its own
/// domain and what was registered, never the Mac's global preferences, and nothing observes changes (the app doesn't).
public final class InMemoryDefaults: UserDefaults, @unchecked Sendable {
    private static let lock = NSLock()
    private static var domains: [String: [String: Any]] = [:]
    private static var registered: [String: Any] = [:]

    private let domain: String

    /// A domain of its own, shared with nothing.
    public convenience init() { self.init(suiteName: nil)! }

    /// Never nil; optional because the overridden initializer is.
    override public init?(suiteName: String?) {
        domain = suiteName ?? UUID().uuidString
        // No suite name for the real class: every method that reads or writes values is overridden below.
        super.init(suiteName: nil)
    }

    // MARK: Values

    override public func object(forKey key: String) -> Any? {
        Self.lock.withLock { Self.domains[domain]?[key] ?? Self.registered[key] }
    }

    override public func set(_ value: Any?, forKey key: String) {
        let saved = value.map { Self.saved($0, forKey: key) }
        Self.lock.withLock { Self.domains[domain, default: [:]][key] = saved }
    }

    override public func set(_ value: Bool, forKey key: String) { set(value as Any?, forKey: key) }
    override public func set(_ value: Int, forKey key: String) { set(value as Any?, forKey: key) }
    override public func set(_ value: Float, forKey key: String) { set(value as Any?, forKey: key) }
    override public func set(_ value: Double, forKey key: String) { set(value as Any?, forKey: key) }

    /// A file's address is saved as its path, any other as an archive.
    override public func set(_ url: URL?, forKey key: String) {
        guard let url else { return removeObject(forKey: key) }
        if url.isFileURL {
            set((url.path as NSString).abbreviatingWithTildeInPath as Any?, forKey: key)
        } else {
            set(try? NSKeyedArchiver.archivedData(withRootObject: url as NSURL, requiringSecureCoding: true) as Any?, forKey: key)
        }
    }

    override public func setValue(_ value: Any?, forKey key: String) { set(value, forKey: key) }
    override public func value(forKey key: String) -> Any? { object(forKey: key) }
    override public func removeObject(forKey key: String) { set(nil as Any?, forKey: key) }

    // MARK: Typed reads

    override public func string(forKey key: String) -> String? {
        let value = object(forKey: key)
        return value as? String ?? (value as? NSNumber)?.stringValue
    }

    override public func bool(forKey key: String) -> Bool {
        let value = object(forKey: key)
        if let text = value as? String { return ["yes", "true", "1"].contains(text.lowercased()) }
        return (value as? NSNumber)?.boolValue ?? false
    }

    override public func integer(forKey key: String) -> Int {
        let value = object(forKey: key)
        if let text = value as? String { return Int(text.trimmingCharacters(in: .whitespaces)) ?? 0 }
        return (value as? NSNumber)?.intValue ?? 0
    }

    override public func double(forKey key: String) -> Double {
        let value = object(forKey: key)
        return (value as? NSString)?.doubleValue ?? (value as? NSNumber)?.doubleValue ?? 0
    }

    override public func float(forKey key: String) -> Float {
        let value = object(forKey: key)
        return (value as? NSString)?.floatValue ?? (value as? NSNumber)?.floatValue ?? 0
    }

    override public func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override public func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    override public func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    override public func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }

    override public func url(forKey key: String) -> URL? {
        let value = object(forKey: key)
        if let path = value as? String { return URL(fileURLWithPath: (path as NSString).expandingTildeInPath) }
        return (value as? Data).flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSURL.self, from: $0) } as URL?
    }

    // MARK: Domains

    override public func register(defaults: [String: Any]) {
        let saved = defaults.reduce(into: [String: Any]()) { $0[$1.key] = Self.saved($1.value, forKey: $1.key) }
        Self.lock.withLock { Self.registered.merge(saved) { $1 } }
    }

    override public func dictionaryRepresentation() -> [String: Any] {
        Self.lock.withLock { Self.registered.merging(Self.domains[domain] ?? [:]) { $1 } }
    }

    /// nil when nothing is saved in it.
    override public func persistentDomain(forName name: String) -> [String: Any]? {
        Self.lock.withLock { Self.domains[name].flatMap { $0.isEmpty ? nil : $0 } }
    }

    override public func setPersistentDomain(_ values: [String: Any], forName name: String) {
        let saved = values.reduce(into: [String: Any]()) { $0[$1.key] = Self.saved($1.value, forKey: $1.key) }
        Self.lock.withLock { Self.domains[name] = saved }
    }

    override public func removePersistentDomain(forName name: String) {
        Self.lock.withLock { Self.domains[name] = nil }
    }

    override public func synchronize() -> Bool { true }

    override public func addSuite(named name: String) { preconditionFailure("\(name) would be a real domain") }
    override public func removeSuite(named name: String) { preconditionFailure("\(name) would be a real domain") }

    /// What a later launch would read back: a copy, through the format preferences are saved in. Like the real one,
    /// it stops on a value preferences can't hold.
    private static func saved(_ value: Any, forKey key: String) -> Any {
        do {
            let data = try PropertyListSerialization.data(fromPropertyList: [value], format: .binary, options: 0)
            let copy = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            return (copy as! [Any])[0]
        } catch {
            preconditionFailure("Preferences can't hold the value for \(key): \(error)")
        }
    }
}
