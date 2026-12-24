import Foundation

/// Why this copy can't be replaced in place. Nothing has been changed; the way on is "Download in browser".
public enum InstallBlocker: Error, Equatable, Sendable {
    /// Not signed with Developer ID (built from source), so there is no publisher to compare a package with.
    case notReleaseBuild
    /// Not started from an .app bundle, or the bundle is gone.
    case notAnApp
    /// macOS runs a quarantined app from a random read-only copy until someone moves it in Finder.
    case translocated
    /// Started from the disk image.
    case readOnlyVolume
    /// The volume can't swap two folders in one step.
    case unsupportedVolume
    /// Replacing would need an administrator's password.
    case notWritable
    case notEnoughSpace
    case anotherCopyRunning
    /// The app on disk is no longer the version that is running.
    case changedOnDisk
}

public enum UpdateFailure: Equatable, Sendable {
    case cannotReplace(InstallBlocker)
    case download
    case package(PackageRejection)
    /// Copying, swapping or relaunching failed. The old app is back in its place.
    case install
}

public enum UpdateState: Equatable, Sendable {
    case none
    case available(UpdateManifest)
    /// Progress from 0 to 1, changing by whole percents. It stays at 1 while the package is checked.
    case downloading(UpdateManifest, progress: Double)
    /// Downloaded and checked.
    case ready(UpdateManifest)
    case installing(UpdateManifest)
    /// The installed app is untouched. `download()` tries again; `Updater.offersBrowser` tells whether to offer `openInBrowser()`.
    case failed(UpdateManifest, UpdateFailure)

    public var manifest: UpdateManifest? {
        switch self {
        case .none: nil
        case let .available(manifest), let .downloading(manifest, _), let .ready(manifest), let .installing(manifest),
             let .failed(manifest, _): manifest
        }
    }
}

public enum UpdateCheckResult: Equatable, Sendable {
    case upToDate
    /// Also while that update is downloading, ready or being installed; `state` tells which.
    case available(UpdateManifest)
    /// Newer, but this macOS is too old for it. Not offered.
    case needsNewerSystem(UpdateManifest)
    /// No connection, or the manifest is damaged.
    case failed
}

public enum UpdateInstallResult: Equatable, Sendable {
    /// The app is quitting and will open again.
    case restarting
    /// Something is going on that a restart would interrupt. The package stays ready.
    case busy
    /// See `Updater.state`.
    case failed
    /// There is no checked package to install, or its version was withdrawn meanwhile.
    case notReady
}

/// Everything the updater needs from the Mac: network, files, clock, relaunch.
@MainActor
public protocol UpdateEnvironment: AnyObject {
    var now: Date { get }
    /// Outlives the app, so a restart doesn't bring the window back the same day.
    var snoozedUntil: Date? { get set }

    func fetchManifest() async throws -> UpdateManifest
    func installBlocker(for manifest: UpdateManifest) -> InstallBlocker?
    func download(_ manifest: UpdateManifest, progress: @escaping @MainActor @Sendable (Double) -> Void) async throws -> URL
    func verify(_ package: URL, _ manifest: UpdateManifest) async throws
    /// Checks the package again and puts a checked copy of its app next to the installed one.
    func stage(_ package: URL, _ manifest: UpdateManifest) async throws -> URL
    /// Swaps the staged app in and quits to relaunch. After an error the old app is in its place.
    func replaceAndRelaunch(with staged: URL) throws
    func discard(package: URL)
    func discard(staged: URL)
    func openInBrowser(_ url: URL)
}

/// Finds, downloads and installs a newer Hyperglide. Downloading and installing only ever start from a click.
@MainActor
public final class Updater {
    public static let checkInterval: TimeInterval = 24 * 60 * 60

    public private(set) var state: UpdateState = .none
    public var onChange: () -> Void = {}

    private let environment: any UpdateEnvironment
    private let current: UpdateVersion
    private let system: [Int]
    private let calendar: Calendar

    private var package: URL?
    private var lastCheck: Date?
    private var checking: Task<UpdateCheckResult, Never>?
    private var downloading: Task<URL, Error>?
    /// Grows with every download and cancel, so what a cancelled download still delivers is ignored.
    private var attempt = 0
    /// What a check found during a download or an installation: another version, or that this one was withdrawn.
    private var announced: UpdateManifest?
    /// SHA-256 of the package that was refused last. Checking for updates again doesn't make it any better.
    private var refused: String?
    /// Counts "Later", so one clicked during a check is told from an earlier one.
    private var postponed = 0

    /// - Parameters:
    ///   - current: the running version.
    ///   - system: this Mac's macOS version, such as [14, 6, 1].
    public init(environment: any UpdateEnvironment, current: UpdateVersion, system: [Int], calendar: Calendar = .current) {
        self.environment = environment
        self.current = current
        self.system = system
        self.calendar = calendar
    }

    // MARK: Checking

    /// The check at launch and once a day. Call it at launch and then about every hour: a 24-hour timer would drift
    /// with sleep, and after a failed check the next call tries again.
    public func checkIfDue() async {
        if let lastCheck, (0..<Self.checkInterval).contains(environment.now.timeIntervalSince(lastCheck)) { return }
        _ = await check()
    }

    /// "Check now". Finding an update ends "Later", since the person has just asked for it.
    public func checkNow() async -> UpdateCheckResult {
        let earlier = postponed
        let result = await check()
        // A "Later" clicked while the check was running is newer than the check.
        if case .available = result, postponed == earlier { snooze(until: nil) }
        return result
    }

    private func check() async -> UpdateCheckResult {
        if let checking { return await checking.value }
        let task = Task { await fetchAndReceive() }
        checking = task
        let result = await task.value
        checking = nil
        return result
    }

    private func fetchAndReceive() async -> UpdateCheckResult {
        guard let manifest = try? await environment.fetchManifest() else { return .failed }
        lastCheck = environment.now
        return receive(manifest)
    }

    /// The manifest decides what is offered, so a withdrawn release disappears. Only work in progress stays.
    private func receive(_ manifest: UpdateManifest) -> UpdateCheckResult {
        switch state {
        case let .downloading(offered, _), let .installing(offered):
            announced = offered.version == manifest.version ? nil : manifest
            return .available(offered)
        case let .ready(offered) where offered.version == manifest.version:
            return .available(offered)
        case .none, .available, .ready, .failed:
            break
        }
        discardPackage()
        guard manifest.version > current else {
            set(.none)
            return .upToDate
        }
        guard !UpdateVersion.precedes(system, manifest.minimumSystemVersion) else {
            set(.none)
            return .needsNewerSystem(manifest)
        }
        set(.available(manifest))
        return .available(manifest)
    }

    // MARK: Prompting

    /// Whether the update window may open by itself. The menu line follows `state` alone. Whether the person is busy
    /// is for the caller to know.
    public var shouldPrompt: Bool {
        switch state {
        case .none, .downloading, .installing: return false
        case .available, .ready, .failed: break
        }
        guard let until = environment.snoozedUntil else { return true }
        let left = until.timeIntervalSince(environment.now)
        // More than two days ahead means the clock was set back.
        return left <= 0 || left > 2 * 24 * 60 * 60
    }

    /// "Later": no window until tomorrow. The state stays, and with it the line in the menu.
    public func later() {
        postponed += 1
        let today = calendar.startOfDay(for: environment.now)
        snooze(until: calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(24 * 60 * 60))
    }

    private func snooze(until date: Date?) {
        guard environment.snoozedUntil != date else { return }
        environment.snoozedUntil = date
        onChange()
    }

    // MARK: Downloading

    /// Downloads and checks the package, or fails at once where this copy can't be replaced anyway. Returns when the
    /// state is `ready`, `failed`, or back to `available` after `cancelDownload()`.
    public func download() async {
        let manifest: UpdateManifest
        switch state {
        case let .available(offered), let .failed(offered, _): manifest = offered
        case .none, .downloading, .ready, .installing: return
        }
        // The next window belongs to this click, not to an earlier "Later".
        environment.snoozedUntil = nil
        if let blocker = environment.installBlocker(for: manifest) {
            set(.failed(manifest, .cannotReplace(blocker)))
            return
        }
        attempt += 1
        let attempt = attempt
        announced = nil
        set(.downloading(manifest, progress: 0))
        let task = Task { try await fetchPackage(manifest, attempt: attempt) }
        downloading = task
        let result = await task.result
        guard attempt == self.attempt else {
            if case let .success(file) = result { environment.discard(package: file) }
            return
        }
        downloading = nil
        switch result {
        case let .success(file):
            package = file
            refused = nil
            settle(as: .ready(manifest))
        case let .failure(error):
            settle(as: .failed(manifest, Self.failure(error, otherwise: .download)))
        }
    }

    /// Not to `next` when a check has found something else meanwhile.
    private func settle(as next: UpdateState) {
        guard let announced else { return set(next) }
        self.announced = nil
        if case let .failed(manifest, .package) = next { refused = manifest.sha256 }
        state = next // `receive` replaces it and reports the change
        _ = receive(announced)
    }

    private func fetchPackage(_ manifest: UpdateManifest, attempt: Int) async throws -> URL {
        let file = try await environment.download(manifest) { [weak self] progress in
            guard let self, attempt == self.attempt, case let .downloading(_, shown) = self.state else { return }
            let progress = min(1, max(0, progress))
            guard Int(progress * 100) > Int(shown * 100) else { return }
            self.set(.downloading(manifest, progress: progress))
        }
        do {
            try Task.checkCancellation()
            try await environment.verify(file, manifest)
            try Task.checkCancellation()
            return file
        } catch {
            environment.discard(package: file)
            throw error
        }
    }

    /// "Cancel" while downloading: back to `available`, and no window until tomorrow.
    public func cancelDownload() {
        guard case let .downloading(manifest, _) = state else { return }
        attempt += 1
        downloading?.cancel()
        downloading = nil
        later()
        settle(as: .available(manifest))
    }

    // MARK: Installing

    /// "Restart now": replaces the app and relaunches it.
    ///
    /// `isIdle` answers whether quitting would lose nothing: no agent task, listening, recording, clip, open question
    /// or unsaved draft. It is asked twice, now and right before the swap, because checking and copying take seconds
    /// in which any of that can start.
    @discardableResult
    public func install(
        ifIdle isIdle: @MainActor () -> Bool,
        prepareForReplace: (@MainActor () async -> Bool)? = nil
    ) async -> UpdateInstallResult {
        guard case let .ready(manifest) = state, let package else { return .notReady }
        // As in `download()`: a failure after this click must not stay hidden behind an earlier "Later".
        environment.snoozedUntil = nil
        guard isIdle() else { return .busy }
        if let blocker = environment.installBlocker(for: manifest) {
            return fail(manifest, .cannotReplace(blocker))
        }
        announced = nil
        set(.installing(manifest))
        do {
            let staged = try await environment.stage(package, manifest)
            // Withdrawn. A still newer version is no reason to stop: it is offered after the restart.
            if let announced, announced.version < manifest.version {
                environment.discard(staged: staged)
                settle(as: .ready(manifest))
                return .notReady
            }
            guard isIdle() else {
                environment.discard(staged: staged)
                settle(as: .ready(manifest))
                return .busy
            }
            if let prepareForReplace, !(await prepareForReplace()) {
                environment.discard(staged: staged)
                settle(as: .ready(manifest))
                return .busy
            }
            if let announced, announced.version < manifest.version {
                environment.discard(staged: staged)
                settle(as: .ready(manifest))
                return .notReady
            }
            guard isIdle() else {
                environment.discard(staged: staged)
                settle(as: .ready(manifest))
                return .busy
            }
            try environment.replaceAndRelaunch(with: staged)
            return .restarting
        } catch {
            return fail(manifest, Self.failure(error, otherwise: .install))
        }
    }

    private func fail(_ manifest: UpdateManifest, _ failure: UpdateFailure) -> UpdateInstallResult {
        discardPackage()
        settle(as: .failed(manifest, failure))
        return .failed
    }

    // MARK: Browser

    /// Whether to offer the package's address in the browser. Not for a package that was refused.
    public var offersBrowser: Bool { state.manifest.map { $0.sha256 != refused } ?? false }

    /// "Download in browser". Counts as "Later" for the window.
    public func openInBrowser() {
        guard offersBrowser, let manifest = state.manifest else { return }
        environment.openInBrowser(manifest.url)
        later()
    }

    /// The full list of changes.
    public func openReleasePage() {
        guard let manifest = state.manifest else { return }
        environment.openInBrowser(manifest.releaseURL)
    }

    // MARK: Helpers

    private static func failure(_ error: Error, otherwise fallback: UpdateFailure) -> UpdateFailure {
        switch error {
        case let rejection as PackageRejection: .package(rejection)
        case let blocker as InstallBlocker: .cannotReplace(blocker)
        default: fallback
        }
    }

    private func discardPackage() {
        if let package { environment.discard(package: package) }
        package = nil
    }

    private func set(_ state: UpdateState) {
        guard state != self.state else { return }
        if case let .failed(manifest, .package) = state { refused = manifest.sha256 }
        self.state = state
        onChange()
    }
}
