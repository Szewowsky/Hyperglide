import AppKit
import GlideCore

/// What macOS and the apps on this Mac say about themselves. Reading never starts any of them.
enum InstalledApps {
    /// From the bundle now: `Bundle` would keep what it read before an update. nil also when it isn't clear which addresses it opens.
    static func read(_ url: URL) -> InstalledApp? {
        guard let (id, info) = info(url), let schemes = schemes(info["CFBundleURLTypes"]) else { return nil }
        return InstalledApp(id: id, name: name(url), fileName: url.deletingPathExtension().lastPathComponent,
                            schemes: schemes, isWebApp: isWebApp(info))
    }

    private static func info(_ url: URL) -> (id: String, info: [String: Any])? {
        // An app for iPhone or iPad has its real bundle inside.
        let plist = ["Contents/Info.plist", "WrappedBundle/Info.plist"].lazy.compactMap { try? Data(contentsOf: url.appending(path: $0)) }.first
        guard let plist, let info = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              let id = info["CFBundleIdentifier"] as? String, !id.isEmpty else { return nil }
        return (id, info)
    }

    private static func name(_ url: URL) -> String {
        var name = FileManager.default.displayName(atPath: url.path)
        // With extensions shown in Finder.
        if name.lowercased().hasSuffix(".app") { name.removeLast(4) }
        return name.isEmpty ? url.deletingPathExtension().lastPathComponent : name
    }

    /// An app to choose from a list.
    struct Listed: Equatable, Sendable {
        let id: String
        let name: String
        let url: URL
    }

    static let folders = ["/Applications", "/System/Applications", "/System/Cryptexes/App/System/Applications",
                          NSHomeDirectory() + "/Applications"].map { URL(fileURLWithPath: $0, isDirectory: true) }

    /// The apps in `folders` and up to two folders deeper, and `others`: the running ones, wherever they are. One for each
    /// identifier. Slow: away from the main thread.
    static func all(in folders: [URL] = folders, and others: [URL] = []) -> [Listed] {
        var found: [String: Listed] = [:]
        func add(_ url: URL) {
            guard let (id, _) = info(url), found[id.lowercased()] == nil else { return }
            found[id.lowercased()] = Listed(id: id, name: name(url), url: url)
        }
        for folder in folders {
            let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants])
            while let url = files?.nextObject() as? URL {
                if url.pathExtension.lowercased() == "app" {
                    files?.skipDescendants()
                    add(url)
                } else if let files, files.level >= 3 {
                    files.skipDescendants()
                }
            }
        }
        others.forEach(add)
        return Array(found.values)
    }

    /// Nothing declared is no scheme. nil when any part of the declaration is something else than it should be: what can't be read
    /// may be a web address.
    private static func schemes(_ declared: Any?) -> Set<String>? {
        guard let declared else { return [] }
        guard let types = declared as? [[String: Any]] else { return nil }
        var schemes: Set<String> = []
        for type in types {
            guard let own = type["CFBundleURLSchemes"] else { continue }
            guard let own = own as? [String] else { return nil }
            schemes.formUnion(own)
        }
        return schemes
    }

    /// Keys a browser writes only into a page it saves. Chromium: chrome/common/mac/app_mode_common.mm. Safari: the app is made from
    /// the template Web App.app, whose identifier it names.
    private static func isWebApp(_ info: [String: Any]) -> Bool {
        let template = info["LSTemplateApplicationParameters"] as? [String: Any]
        return info["CrAppModeShortcutID"] != nil || info["CrBundleIdentifier"] != nil
            || (template?["CFBundleIdentifier"] as? String)?.lowercased() == "com.apple.safari.webapp"
    }

    /// The one macOS would open for this identifier.
    @Sendable static func installed(_ id: String) -> AllowedApps.Installation? {
        guard let url = location(id)?.resolvingSymlinksInPath(), let app = read(url), app.id.lowercased() == id.lowercased() else { return nil }
        return (app, url.path)
    }

    /// Where it is.
    static func location(_ id: String) -> URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) }

    /// One running copy of an app.
    struct Copy: Equatable, Sendable {
        let process: pid_t
        /// Where it was started from.
        let bundle: URL?

        func isFrom(_ url: URL) -> Bool { bundle.map { InstalledApps.isSame($0, url) } == true }
    }

    static func isSame(_ one: URL, _ other: URL) -> Bool { one.resolvingSymlinksInPath().path == other.resolvingSymlinksInPath().path }

    /// Without those macOS gives no process of.
    static func running(_ id: String) -> [Copy] {
        NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { !$0.isTerminated }.compactMap(copy)
    }

    private static func copy(_ app: NSRunningApplication) -> Copy? {
        app.processIdentifier > 0 ? Copy(process: app.processIdentifier, bundle: app.bundleURL) : nil
    }

    /// A check stays in the background. A task also asks macOS to bring back the window. Verify the returned copy in either case.
    @MainActor
    static func open(_ url: URL, activates: Bool = false, limit: Duration = .seconds(20)) async -> Copy? {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activates
        let (answers, answer) = AsyncStream.makeStream(of: Copy?.self)
        guard !Task.isCancelled else { return nil }
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, _ in
            answer.yield(app.flatMap(copy))
            answer.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            answer.finish()
        }
        defer { timer.cancel() }
        for await copy in answers { return copy }
        return nil
    }

    enum Control: Equatable, Sendable {
        case allowed, denied
        /// The app didn't answer, for example because it is still starting.
        case unclear
    }

    /// Whether macOS lets Hyperglide control this process. Away from the main thread: the app may be slow to answer.
    static func control(_ process: pid_t) async -> Control {
        await Task.detached(priority: .userInitiated) {
            let app = AXUIElementCreateApplication(process)
            AXUIElementSetMessagingTimeout(app, ActuationAX.retryTimeout)
            var value: CFTypeRef?
            return control(AXUIElementCopyAttributeValue(app, kAXRoleAttribute as CFString, &value))
        }.value
    }

    /// Only a clear answer counts as an allowance.
    static func control(_ answer: AXError) -> Control {
        switch answer {
        case .success: .allowed
        case .apiDisabled: .denied
        default: .unclear
        }
    }
}

extension AllowedAppsStorage {
    static let fileName = "mcp-task-apps.json"

    /// A folder or link in place of the list is neither read, replaced nor deleted.
    static func file(in folder: URL, defaults: TrackedSettingsDefaults) -> AllowedAppsStorage {
        let url = folder.appending(path: fileName), key = AppSettings.taskAppsBlockedKey
        return AllowedAppsStorage(
            read: {
                switch kind(of: url) {
                case .nothing: .none
                case .file: (try? Data(contentsOf: url)).map(MCPStored.data) ?? .failed
                case .other: .failed
                }
            },
            write: { kind(of: url) != .other && PrivacyMarkerStore.writeVerified($0, to: url) },
            delete: {
                if kind(of: url) == .file { try? FileManager.default.removeItem(at: url) }
                return kind(of: url) == .nothing
            },
            isBlocked: { defaults.bool(forKey: key) },
            block: {
                defaults.set(true, forKey: key)
                _ = defaults.synchronize()
            },
            unblock: {
                defaults.removeObject(forKey: key)
                return defaults.synchronize() && !defaults.bool(forKey: key)
            })
    }

    private enum Kind { case nothing, file, other }

    private static func kind(of url: URL) -> Kind {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return errno == ENOENT || errno == ENOTDIR ? .nothing : .other }
        return info.st_mode & S_IFMT == S_IFREG ? .file : .other
    }
}
