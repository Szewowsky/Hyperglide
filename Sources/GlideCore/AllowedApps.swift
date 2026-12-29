import Foundation

/// Where the list is kept. `write` is true only when the new value is certainly there. `block` is for a list that can be neither
/// replaced nor deleted.
public struct AllowedAppsStorage: Sendable {
    let read: @Sendable () -> MCPStored
    let write: @Sendable (Data) -> Bool
    let delete: @Sendable () -> Bool
    /// What is saved doesn't count. Asked only at start.
    let isBlocked: @Sendable () -> Bool
    let block: @Sendable () -> Void
    /// True when nothing of `block` is left.
    let unblock: @Sendable () -> Bool

    public init(read: @escaping @Sendable () -> MCPStored, write: @escaping @Sendable (Data) -> Bool, delete: @escaping @Sendable () -> Bool,
                isBlocked: @escaping @Sendable () -> Bool, block: @escaping @Sendable () -> Void, unblock: @escaping @Sendable () -> Bool) {
        self.read = read
        self.write = write
        self.delete = delete
        self.isBlocked = isBlocked
        self.block = block
        self.unblock = unblock
    }
}

/// The apps the user lets tasks from agents work in. Empty until the user adds one, and also when the saved list can't be read
/// for certain.
///
/// Whether a task may really start in one is decided anew every time (`App.State`): an app may be removed from the Mac or
/// updated, and Hyperglide may have closed it since.
public final class AllowedApps: @unchecked Sendable {
    public typealias Installation = (app: InstalledApp, path: String)

    public struct App: Equatable, Identifiable, Sendable {
        public enum State: Equatable, Sendable {
            case ready
            /// macOS hasn't confirmed yet that Hyperglide may control it.
            case unchecked
            case closed(ClosedApps.Reason)
            /// Not on this Mac.
            case missing
        }

        public let id: String
        public let name: String
        public let state: State
    }

    public enum Added: Equatable, Sendable {
        case added
        case closed(ClosedApps.Reason)
        case notSaved
    }

    private struct Entry: Codable, Equatable {
        let id: String
        /// Only for showing an app that is gone.
        let name: String
        var checkedPath: String?

        func `is`(_ other: String) -> Bool { id.lowercased() == other.lowercased() }
    }

    private struct Saved: Codable {
        static let version = 1
        let version: Int
        let apps: [Entry]
    }

    /// From macOS 27.3 the user may allow Hyperglide only some apps, so each has to be checked. Before that one consent covers all.
    public let needsCheck: Bool
    /// Something changed. On the thread that changed it.
    public var onChange: (@Sendable () -> Void)?

    private let storage: AllowedAppsStorage
    private let installed: @Sendable (String) -> Installation?
    /// One change at a time, with its saving.
    private let changing = NSLock()
    /// Guards `entries`, only for a moment.
    private let lock = NSLock()
    private var entries: [Entry]
    private var unsaved = false

    /// - Parameter installed: the app macOS would open for this identifier, read from its bundle now and not remembered.
    public init(storage: AllowedAppsStorage, needsCheck: Bool, installed: @escaping @Sendable (String) -> Installation?) {
        self.storage = storage
        self.needsCheck = needsCheck
        self.installed = installed
        guard storage.isBlocked() else {
            entries = Self.load(storage)
            return
        }
        // Something was taken away and couldn't be saved. What the file says is from before that.
        entries = []
        unsaved = true
        saveAgain()
    }

    private static func load(_ storage: AllowedAppsStorage) -> [Entry] {
        guard case .data(let data) = storage.read(), let saved = try? JSONDecoder().decode(Saved.self, from: data), saved.version == Saved.version,
              saved.apps.allSatisfy({ !$0.id.isEmpty }), Set(saved.apps.map { $0.id.lowercased() }).count == saved.apps.count else { return [] }
        return saved.apps
    }

    // MARK: Asking

    /// In the order they were added.
    public var apps: [App] { lock.withLock { entries }.map { judge($0).app } }

    /// Reads from the disk, so it may take a while.
    private func judge(_ entry: Entry) -> (app: App, installation: Installation?) {
        guard let copy = installed(entry.id) else { return (App(id: entry.id, name: entry.name, state: .missing), nil) }
        let closed = ClosedApps.reason(for: copy.app, installed: { installed($0)?.app }).map(App.State.closed)
        let state = closed ?? (needsCheck && entry.checkedPath != copy.path ? .unchecked : .ready)
        return (App(id: copy.app.id, name: copy.app.name, state: state), copy)
    }

    enum Match: Equatable {
        case app(InstalledApp, path: String)
        /// With every app that would be accepted.
        case refused([App])
    }

    /// The one app `text` names: by its identifier, its name in the language of the system or the file name of the program. Whole
    /// and without regard to case. Two apps with the same name are none, also when one of them isn't ready.
    ///
    /// The list was the same before and after reading the apps. It may change right after the answer.
    func match(_ text: String) -> Match {
        for _ in 0..<Self.matchTries {
            let before = lock.withLock { entries }
            let match = match(text, in: before)
            if lock.withLock({ entries == before }) { return match }
        }
        return .refused([])
    }

    private static let matchTries = 5

    private func match(_ text: String, in entries: [Entry]) -> Match {
        let wanted = text.lowercased()
        func matches(_ copy: Installation?) -> Bool {
            guard let app = copy?.app else { return false }
            return [app.id, app.name, app.fileName].contains { $0.lowercased() == wanted }
        }
        var known = entries.map(judge)
        let matching = known.indices.filter { matches(known[$0].installation) }
        if matching.count == 1, let index = matching.first {
            // The chosen bundle may have moved or changed while we read the others.
            known[index] = judge(entries[index])
            if let copy = known[index].installation, known[index].app.state == .ready, matches(copy) {
                return .app(copy.app, path: copy.path)
            }
        }
        return .refused(known.map { $0.app }.filter { $0.state == .ready })
    }

    // MARK: Changing

    /// A removal or refusal took effect in memory but the list could not be saved.
    public var isUnsaved: Bool { lock.withLock { unsaved } }

    /// After `isUnsaved`. False when it still can't be saved.
    @discardableResult
    public func saveAgain() -> Bool {
        changing.withLock {
            guard isUnsaved else { return true }
            return write(lock.withLock { entries })
        }
    }

    /// Not checked yet. An app already on the list stays as it is.
    public func add(_ app: InstalledApp) -> Added {
        if let reason = ClosedApps.reason(for: app, installed: { installed($0)?.app }) { return .closed(reason) }
        let saved = change(keepingOnFailure: true) { entries in
            guard !entries.contains(where: { $0.is(app.id) }) else { return }
            entries.append(Entry(id: app.id, name: app.name))
        }
        return saved ? .added : .notSaved
    }

    /// Works at once. False when it couldn't be saved.
    @discardableResult
    public func remove(_ id: String) -> Bool {
        change(keepingOnFailure: false) { entries in entries.removeAll { $0.is(id) } }
    }

    /// What macOS says about controlling the app: after a check, and whenever it refuses later. An app not on the list stays off
    /// it. False when it couldn't be saved. Then the app isn't checked.
    @discardableResult
    public func setChecked(_ isChecked: Bool, for id: String, at path: String? = nil) -> Bool {
        guard !isChecked || path != nil else { return false }
        return change(keepingOnFailure: isChecked) { entries in
            guard let index = entries.firstIndex(where: { $0.is(id) }) else { return }
            entries[index].checkedPath = isChecked ? path : nil
        }
    }

    /// What gives something counts only once it is saved. What takes something away counts at once, and a restart must not bring it
    /// back: when it can't be saved, the saved list has to go, and when it can't go either, it is blocked.
    private func change(keepingOnFailure: Bool, _ body: (inout [Entry]) -> Void) -> Bool {
        changing.lock()
        let old = lock.withLock { entries }
        var new = old
        body(&new)
        guard new != old else {
            changing.unlock()
            return true
        }
        if !keepingOnFailure { lock.withLock { entries = new } }
        let isSaved = write(new)
        if isSaved {
            lock.withLock { entries = new }
        } else if !keepingOnFailure || (Self.load(storage) != old && !storage.write(Self.data(old))) {
            // The file is from before, or nobody knows what is in it.
            lock.withLock { unsaved = true }
            if !storage.delete() { storage.block() }
        }
        changing.unlock()
        onChange?()
        return isSaved
    }

    /// True when these will be the entries after a restart.
    private func write(_ entries: [Entry]) -> Bool {
        guard storage.write(Self.data(entries)), !isUnsaved || storage.unblock() else { return false }
        lock.withLock { unsaved = false }
        return true
    }

    private static func data(_ entries: [Entry]) -> Data { MCPJSON.line(Saved(version: Saved.version, apps: entries)) }
}
