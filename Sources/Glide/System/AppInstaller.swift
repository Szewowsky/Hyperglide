import AppKit
import Foundation
import GlideCore

/// Whether the app at a place can be replaced there without an administrator's password.
enum InstallLocation {
    /// - Parameters:
    ///   - installed: the running version; the app on disk must still be that one.
    ///   - freeSpace: bytes needed next to the app.
    static func blocker(for app: URL, bundleID: String, installed: UpdateVersion, freeSpace: Int64) -> InstallBlocker? {
        // No public API tells a translocated app, but the path always has this part.
        if app.path.contains("/AppTranslocation/") { return .translocated }
        guard app.pathExtension == "app", UpdateFiles.isRealDirectory(app) else { return .notAnApp }
        // A new URL each time: URL caches the values it has read.
        let volume = try? URL(fileURLWithPath: app.path).resourceValues(forKeys: [
            .volumeIsReadOnlyKey, .volumeSupportsSwapRenamingKey, .volumeAvailableCapacityKey,
        ])
        if volume?.volumeIsReadOnly == true { return .readOnlyVolume }
        guard volume?.volumeSupportsSwapRenaming == true else { return .unsupportedVolume }
        // Moving a folder also writes to the folder itself: its ".." entry changes.
        guard access(app.deletingLastPathComponent().path, W_OK) == 0, access(app.path, W_OK) == 0 else { return .notWritable }
        let plist = (try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] } ?? [:]
        guard plist["CFBundleIdentifier"] as? String == bundleID, UpdateVersion(infoPlist: plist) == installed else {
            return .changedOnDisk
        }
        if let free = volume?.volumeAvailableCapacity, Int64(free) < freeSpace { return .notEnoughSpace }
        return nil
    }
}

/// Puts a new app in the place of the installed one.
///
/// 1. `stage`: a copy next to the installed app (same volume), in a folder only this user can open, checked again
///    after copying.
/// 2. `swap`: one atomic rename that exchanges the two, so there is never a moment without an app. Swapping again
///    undoes it.
///
/// 3. The new app is checked once more in its place, before anything starts it: until the swap another process of this
///    user could still change the copy. After that it is as safe as any installed app, no more.
///
/// The old app then lies in the staging folder until the new one has been running for a while and removes it.
struct AppInstaller: Sendable {
    /// Staging folders are named this plus a UUID.
    static let stagingPrefix = ".Hyperglide-update-"

    /// Replaced in tests to fail halfway.
    var exchange: @Sendable (URL, URL) throws -> Void = { a, b in
        guard renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// The checked copy of the package's app. Nothing is left behind after an error.
    static func stage(package: URL, manifest: UpdateManifest, expectation: PackageExpectation, mounts: URL,
                      nextTo target: URL) throws -> URL {
        let folder = target.deletingLastPathComponent()
            .appendingPathComponent(stagingPrefix + UUID().uuidString, isDirectory: true)
        guard mkdir(folder.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let copy = folder.appendingPathComponent(target.lastPathComponent, isDirectory: true)
        do {
            try PackageVerifier.withVerifiedApp(in: package, manifest: manifest, expectation: expectation, mounts: mounts) { app in
                _ = try SystemTool.run("/usr/bin/ditto", [app.path, copy.path])
            }
            try PackageVerifier.check(copy, expectation)
            return copy
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Swaps `staged` in, runs `check` on it there and then `relaunch`. If anything fails, the old app is back at `target` and
    /// the staged one is gone.
    func replace(_ target: URL, with staged: URL, check: (URL) throws -> Void, relaunch: () throws -> Void) throws {
        do {
            try exchange(staged, target)
        } catch {
            Self.discard(staged: staged)
            throw error
        }
        do {
            try check(target)
            try relaunch()
        } catch {
            // If even this fails, the new app stays installed and the old one lies in the staging folder.
            try exchange(staged, target)
            Self.discard(staged: staged)
            throw error
        }
    }

    static func discard(staged: URL) {
        let folder = staged.deletingLastPathComponent()
        guard isStagingFolder(folder) else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Staging folders next to `app`: the old app after an update, or a copy from an interrupted one.
    static func leftovers(nextTo app: URL) -> [URL] {
        let parent = app.deletingLastPathComponent()
        return ((try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? [])
            .map { parent.appendingPathComponent($0, isDirectory: true) }.filter(isStagingFolder)
    }

    static func sweep(_ folders: [URL]) {
        for folder in folders where isStagingFolder(folder) { try? FileManager.default.removeItem(at: folder) }
    }

    /// Exactly our name, a real folder of this user, and nothing in it but one app.
    private static func isStagingFolder(_ folder: URL) -> Bool {
        let name = folder.lastPathComponent
        guard name.hasPrefix(stagingPrefix), UUID(uuidString: String(name.dropFirst(stagingPrefix.count))) != nil,
              UpdateFiles.isRealDirectory(folder, ownedByUser: true),
              let items = try? FileManager.default.contentsOfDirectory(atPath: folder.path).filter({ $0 != ".DS_Store" }) else { return false }
        return items.count <= 1 && items.allSatisfy { $0.hasSuffix(".app") }
    }
}

/// Opens the app again after this process has quit, from a small shell that outlives it.
enum AppRelauncher {
    /// Returns true when macOS would refuse `NSApp.terminate` because a modal window or an attached sheet
    /// (for example a Shelf caption editor, settings sheet, or alert) is open.
    /// Single shared check used by both `UpdateQuiet` and `PermissionsManager`.
    @MainActor
    static func hasOpenModalOrSheet(
        modalWindow: NSWindow? = nil,
        useLiveModalWindow: Bool = true,
        windows: [NSWindow]? = nil
    ) -> Bool {
        let activeModal = useLiveModalWindow ? (modalWindow ?? NSApp?.modalWindow) : modalWindow
        let activeWindows = windows ?? NSApp?.windows ?? []
        return activeModal != nil || activeWindows.contains(where: { $0.attachedSheet != nil })
    }

    /// Process id, app and opener are arguments, so no path is ever read as shell code.
    static let script = """
        i=0
        while /bin/kill -0 "$1" 2>/dev/null; do
          i=$((i + 1))
          [ "$i" -gt 600 ] && exit 1
          /bin/sleep 0.1
        done
        "$3" -n "$2" && exit 0
        /bin/sleep 2
        exec "$3" -n "$2"
        """

    static func arguments(waitingFor process: Int32, app: URL, opener: String = "/usr/bin/open") -> [String] {
        ["-c", script, "hyperglide-relaunch", String(process), app.path, opener]
    }

    /// Throws when the shell doesn't start; the app then has to keep running.
    @discardableResult
    static func start(_ app: URL) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = arguments(waitingFor: getpid(), app: app)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }
}
