import AppKit
import GlideCore
import os

/// The folder for downloaded packages and their mounted images, open only to this user. Nothing in it outlives a launch.
struct UpdateFiles: Sendable {
    static let folderName = "Hyperglide-update"

    let folder: URL
    var mounts: URL { folder.appendingPathComponent("mounts", isDirectory: true) }

    /// - Parameter parent: this user's temporary folder.
    init(in parent: URL = FileManager.default.temporaryDirectory) {
        folder = parent.appendingPathComponent(Self.folderName, isDirectory: true)
    }

    func prepare() throws {
        for folder in [folder, mounts] {
            if mkdir(folder.path, 0o700) != 0, errno != EEXIST { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            // It may have been there already: insist on a real folder of ours, closed to others.
            guard Self.isRealDirectory(folder, ownedByUser: true), chmod(folder.path, 0o700) == 0 else {
                throw POSIXError(.EPERM)
            }
        }
    }

    func newPackage(build: Int) -> URL {
        folder.appendingPathComponent("Hyperglide-\(build)-\(UUID().uuidString).dmg")
    }

    /// Only a file directly in the folder.
    func discard(_ package: URL) {
        guard package.deletingLastPathComponent().path == folder.path else { return }
        unlink(package.path)
    }

    /// Blocks. Unmounts what a crash left mounted, then removes the folder.
    func cleanUp() {
        guard Self.isRealDirectory(folder, ownedByUser: true) else { return }
        if Self.isRealDirectory(mounts, ownedByUser: true) {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: mounts.path)) ?? [] {
                DiskImage.detach(mounts.appendingPathComponent(name).path)
            }
        }
        try? FileManager.default.removeItem(at: folder)
    }

    /// A folder itself, not a link to one.
    static func isRealDirectory(_ url: URL, ownedByUser: Bool = false) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
        return !ownedByUser || info.st_uid == getuid()
    }
}

/// The updater's real network, files and relaunch.
@MainActor
final class SystemUpdateEnvironment: UpdateEnvironment {
    /// What differs between the app and its tests.
    struct Dependencies {
        var app: URL
        var installed: UpdateVersion
        /// nil for a build without a Developer ID signature: it can check for updates but not install them.
        var signer: PackageSigner?
        var system: [Int]
        var files = UpdateFiles()
        var defaults: UserDefaults = .standard
        var protocolClasses: [AnyClass] = []
        var installer = AppInstaller()
        var isAnotherCopyRunning: () -> Bool
        /// How long a new version has to run before the old one is removed: one that quits at once can still be undone by hand.
        var keepsOldApp: Duration = .seconds(60)
        var relaunch: (URL) throws -> Void = { try AppRelauncher.start($0) }
        /// Has to end the process. A refused quit would leave the old version running over the new files.
        var quit: @MainActor () -> Void = { NSApp.terminate(nil) }
        var open: (URL) -> Void = { NSWorkspace.shared.open($0) }
    }

    static let snoozeKey = "updateSnoozedUntil"

    private let use: Dependencies
    private var cleaning: Task<Void, Never>?
    private var sweeping: Task<Void, Never>?
    /// The rule the staged copy passed, asked again after the swap.
    private var stagedRule: PackageExpectation?
    private let log = Logger(subsystem: "app.hyperglide", category: "update")

    init(_ dependencies: Dependencies) {
        use = dependencies
    }

    /// The running app's updater, or nil when it wasn't started from an app bundle (`swift run`).
    static func makeUpdater() -> Updater? {
        guard let bundleID = Bundle.main.bundleIdentifier,
              let installed = UpdateVersion(infoPlist: Bundle.main.infoDictionary ?? [:]) else { return nil }
        let macOS = ProcessInfo.processInfo.operatingSystemVersion
        let system = [macOS.majorVersion, macOS.minorVersion, macOS.patchVersion]
        let environment = SystemUpdateEnvironment(Dependencies(
            app: Bundle.main.bundleURL.resolvingSymlinksInPath(),
            installed: installed,
            signer: .running(),
            system: system,
            isAnotherCopyRunning: {
                NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                    .contains { $0.processIdentifier != getpid() && !$0.isTerminated }
            }))
        environment.cleanUp()
        return Updater(environment: environment, current: installed, system: system)
    }

    /// Removes downloads of earlier runs now and the old app later, in the background. Not while another copy runs: they
    /// could be in use there.
    func cleanUp() {
        guard cleaning == nil, !use.isAnotherCopyRunning() else { return }
        let files = use.files, app = use.app, wait = use.keepsOldApp
        cleaning = Task { try? await Self.offMain { files.cleanUp() } }
        // Only what is there now: an update that starts meanwhile has a folder of its own.
        let old = AppInstaller.leftovers(nextTo: app)
        guard !old.isEmpty else { return }
        sweeping = Task {
            try? await Task.sleep(for: wait)
            try? await Self.offMain { AppInstaller.sweep(old) }
        }
    }

    func finishCleanUp() async { await cleaning?.value }
    func finishSweep() async { await sweeping?.value }

    // MARK: UpdateEnvironment

    var now: Date { Date() }

    var snoozedUntil: Date? {
        get { use.defaults.object(forKey: Self.snoozeKey) as? Date }
        set { use.defaults.set(newValue, forKey: Self.snoozeKey) }
    }

    func fetchManifest() async throws -> UpdateManifest {
        try await logged("check") { try await UpdateTransfer.manifest(options: options(idle: 20, total: 30)) }
    }

    func installBlocker(for manifest: UpdateManifest) -> InstallBlocker? {
        // The image, and the app in it at about three times the size.
        let blocker = location(freeSpace: manifest.size * 5)
        if let blocker { log.notice("can't replace this copy: \(String(describing: blocker), privacy: .public)") }
        return blocker
    }

    private func location(freeSpace: Int64) -> InstallBlocker? {
        guard let signer = use.signer else { return .notReleaseBuild }
        if let blocker = InstallLocation.blocker(for: use.app, bundleID: signer.bundleID, installed: use.installed,
                                                 freeSpace: freeSpace) { return blocker }
        return use.isAnotherCopyRunning() ? .anotherCopyRunning : nil
    }

    func download(_ manifest: UpdateManifest, progress: @escaping @MainActor @Sendable (Double) -> Void) async throws -> URL {
        // The clean-up removes the whole folder this file goes into.
        await finishCleanUp()
        return try await logged("download") {
            try use.files.prepare()
            let file = use.files.newPackage(build: manifest.version.build)
            try await UpdateTransfer.package(manifest, to: file, options: options(idle: 60, total: 30 * 60)) { value in
                Task { @MainActor in progress(value) }
            }
            return file
        }
    }

    func verify(_ package: URL, _ manifest: UpdateManifest) async throws {
        try await logged("verify") {
            let expectation = try expectation(manifest), mounts = use.files.mounts
            try await Self.offMain {
                try PackageVerifier.withVerifiedApp(in: package, manifest: manifest, expectation: expectation, mounts: mounts) { _ in }
            }
        }
    }

    func stage(_ package: URL, _ manifest: UpdateManifest) async throws -> URL {
        try await logged("stage") {
            let expectation = try expectation(manifest), mounts = use.files.mounts, app = use.app
            stagedRule = expectation
            return try await Self.offMain {
                try AppInstaller.stage(package: package, manifest: manifest, expectation: expectation, mounts: mounts, nextTo: app)
            }
        }
    }

    func replaceAndRelaunch(with staged: URL) throws {
        // Asked again: copying took seconds, and someone may have opened or moved a copy meanwhile.
        if let blocker = location(freeSpace: 0) {
            AppInstaller.discard(staged: staged)
            throw blocker
        }
        do {
            guard let stagedRule else { throw POSIXError(.EPERM) }
            try use.installer.replace(use.app, with: staged, check: { try PackageVerifier.check($0, stagedRule) },
                                      relaunch: { try use.relaunch(use.app) })
        } catch {
            log.error("replace failed: \(String(describing: error), privacy: .public)")
            throw error
        }
        use.quit()
    }

    func discard(package: URL) { use.files.discard(package) }
    func discard(staged: URL) { AppInstaller.discard(staged: staged) }

    func openInBrowser(_ url: URL) {
        // `open` also starts apps and other schemes.
        guard UpdateSource.isTrusted(url) else { return }
        use.open(url)
    }

    // MARK: Helpers

    private func expectation(_ manifest: UpdateManifest) throws -> PackageExpectation {
        guard let signer = use.signer else { throw InstallBlocker.notReleaseBuild }
        return PackageExpectation(signer: signer, announced: manifest.version, installed: use.installed, system: use.system)
    }

    private func options(idle: TimeInterval, total: TimeInterval) -> UpdateTransfer.Options {
        UpdateTransfer.Options(userAgent: "Hyperglide/\(use.installed)", timeouts: (idle, total), protocolClasses: use.protocolClasses)
    }

    private func logged<T>(_ step: String, _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch {
            log.error("\(step, privacy: .public) failed: \(String(describing: error))")
            throw error
        }
    }

    /// Hashing and `hdiutil` block for seconds, too long for the main thread or Swift's own small pool.
    private static func offMain<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result(catching: body)) }
        }
    }
}
