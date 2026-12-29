import Combine
import Foundation
import GlideCore
import os

/// Property-list normalization and equality that distinguishes booleans from integers and compares nested structures.
enum PlistComparison {
    /// Round-trips a value through binary plist serialization so floats, ints, Data, Dates and nested containers have
    /// the exact Foundation representation that `SettingsFile.read` produces from disk.
    static func normalize(_ value: Any) -> Any {
        guard let data = try? PropertyListSerialization.data(fromPropertyList: [value], format: .binary, options: 0),
              let copy = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [Any],
              let first = copy.first else {
            return value
        }
        return first
    }

    static func equals(_ lhs: Any?, _ rhs: Any?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case (nil, _), (_, nil):
            return false
        case let (l as NSNumber, r as NSNumber):
            let lBool = CFGetTypeID(l) == CFBooleanGetTypeID()
            let rBool = CFGetTypeID(r) == CFBooleanGetTypeID()
            return lBool == rBool && l.isEqual(to: r)
        case let (l as [Any], r as [Any]):
            guard l.count == r.count else { return false }
            return zip(l, r).allSatisfy { equals($0, $1) }
        case let (l as [String: Any], r as [String: Any]):
            guard l.count == r.count else { return false }
            for (key, value) in l {
                guard let other = r[key], equals(value, other) else { return false }
            }
            return true
        case let (l as NSObject, r as NSObject):
            return l.isEqual(r)
        default:
            return false
        }
    }
}

/// Lightweight file metadata (`stat` only, never reads file bytes) used to detect changes in the preferences file
/// before parsing it.
struct SettingsFileStamp: Equatable, Sendable {
    let exists: Bool
    let inode: UInt64
    let mtimeSeconds: Int
    let mtimeNanoseconds: Int
    let size: Int64

    static func read(_ url: URL) -> SettingsFileStamp {
        var info = stat()
        guard stat(url.path, &info) == 0 else {
            return SettingsFileStamp(exists: false, inode: 0, mtimeSeconds: 0, mtimeNanoseconds: 0, size: 0)
        }
        return SettingsFileStamp(
            exists: true,
            inode: info.st_ino,
            mtimeSeconds: info.st_mtimespec.tv_sec,
            mtimeNanoseconds: info.st_mtimespec.tv_nsec,
            size: info.st_size
        )
    }
}

/// A cancellable timer handle for `SettingsSaveClock`.
@MainActor
protocol SettingsSaveTimerToken: AnyObject {
    func cancel()
}

/// Injectable clock and one-shot timer so tests advance time deterministically without waiting.
@MainActor
protocol SettingsSaveClock: AnyObject {
    var now: TimeInterval { get }
    func schedule(after delay: TimeInterval, action: @escaping @MainActor () -> Void) -> SettingsSaveTimerToken
}

@MainActor
final class LiveSettingsSaveClock: SettingsSaveClock {
    private final class Token: SettingsSaveTimerToken {
        private var timer: Timer?
        init(_ timer: Timer) { self.timer = timer }
        func cancel() {
            timer?.invalidate()
            timer = nil
        }
    }

    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func schedule(after delay: TimeInterval, action: @escaping @MainActor () -> Void) -> SettingsSaveTimerToken {
        let timer = Timer(timeInterval: max(0, delay), repeats: false) { _ in
            MainActor.assumeIsolated { action() }
        }
        timer.tolerance = min(1, max(0.05, delay * 0.05))
        RunLoop.main.add(timer, forMode: .common)
        return Token(timer)
    }
}

/// User-visible problem with saving settings or privacy markers.
enum SettingsSaveIssue: Equatable, Sendable {
    /// macOS hasn't written changed controlled keys to the preferences file after wait, retry, and wait.
    case saveFailed
    /// Writing or clearing a privacy-tightening marker in the app folder failed immediately.
    case markerSaveFailed
    /// The privacy markers file was damaged at launch; all nine privacy settings were forced stricter.
    case damagedPrivacyMarkers
}

/// Outcome of waiting for pending settings to reach disk before an update replaces app files.
enum SettingsSaveWaitResult: Equatable, Sendable {
    /// All intended settings are confirmed in the `.plist` file.
    case saved
    /// Settings are already in the confirmed failed state (advise restarting the Mac).
    case failed
    /// A recent change hasn't reached disk within the wait window yet (NOT a failure).
    case stillSaving
    /// The wait was cancelled (e.g. user clicked "Later").
    case cancelled
}

/// One shared observable state for Settings footer, status item menu, onboarding/wizard, quit guard, and updater.
@MainActor
final class SettingsSaveStatus: ObservableObject {
    static let clean = SettingsSaveStatus()

    @Published private(set) var isSaveFailed: Bool = false
    @Published private(set) var isMarkerSaveFailed: Bool = false
    @Published private(set) var hasDamagedPrivacyMarkers: Bool = false

    var issue: SettingsSaveIssue? {
        if isMarkerSaveFailed { return .markerSaveFailed }
        if isSaveFailed { return .saveFailed }
        if hasDamagedPrivacyMarkers { return .damagedPrivacyMarkers }
        return nil
    }

    /// True only when settings failed to save (never during normal 15 s waiting).
    var blocksUserQuit: Bool { isSaveFailed || isMarkerSaveFailed }

    /// True when the updater should wait like an unsaved draft and advise restarting the Mac.
    var blocksUpdate: Bool { isSaveFailed || isMarkerSaveFailed }

    var symbolName: String { "exclamationmark.triangle.fill" }

    var title: String? {
        switch issue {
        case nil: return nil
        case .saveFailed: return L10n.tr("settings_save.failed.title")
        case .markerSaveFailed: return L10n.tr("settings_save.marker_failed.title")
        case .damagedPrivacyMarkers: return L10n.tr("settings_save.damaged_markers.title")
        }
    }

    var advice: String? {
        switch issue {
        case nil: return nil
        case .saveFailed, .markerSaveFailed: return L10n.tr("settings_save.restart_advice")
        case .damagedPrivacyMarkers: return L10n.tr("settings_save.damaged_markers.detail")
        }
    }

    func update(saveFailed: Bool, markerSaveFailed: Bool, damagedPrivacyMarkers: Bool) {
        if isSaveFailed != saveFailed { isSaveFailed = saveFailed }
        if isMarkerSaveFailed != markerSaveFailed { isMarkerSaveFailed = markerSaveFailed }
        if hasDamagedPrivacyMarkers != damagedPrivacyMarkers { hasDamagedPrivacyMarkers = damagedPrivacyMarkers }
    }
}

/// Guards the app's INTENT for controlled settings against the macOS `.plist` file on disk.
///
/// - Intent = the last value the app itself wrote under a controlled key (via `TrackedSettingsDefaults`, launch
///   privacy markers, or the one-time 15 s startup diff between macOS memory and disk).
/// - Proof = the `.plist` file contains that exact value. macOS dropping keys or reverting to an old value in memory
///   is NEVER treated as a user removal or a match.
/// - Retry sets ONLY intended keys missing from the file with their newest intended value; the monitor NEVER removes
///   any key and NEVER writes to the `.plist` file directly.
/// - Schedules zero timers at rest once the startup check and all intended writes match disk.
@MainActor
final class SettingsSaveMonitor: PrivacyMarkerHandling {
    /// Wait after the LAST change before checking the disk file (macOS writes every 10 s).
    nonisolated static let initialWait: TimeInterval = 15
    /// Wait after the single retry before declaring save failure.
    nonisolated static let retryWait: TimeInterval = 15
    /// Lightweight `stat` poll interval while in `.failed` so recovery clears within ~5 s.
    nonisolated static let failurePollInterval: TimeInterval = 5
    /// API retry cadence while in `.failed`.
    nonisolated static let failureRetryInterval: TimeInterval = 60
    /// Minimum spacing between immediate retries triggered by new changes in `.failed` (prevents slider-drag jank).
    nonisolated static let failureChangeRetryThrottle: TimeInterval = 5
    /// Maximum time the updater waits from the last change for pending settings to reach disk.
    nonisolated static let updateConfirmTimeout: TimeInterval = 15
    /// Polling step while the updater waits for a pending disk flush.
    nonisolated static let updatePollStep: TimeInterval = 0.5

    enum Phase: Equatable {
        case idle
        case waitingInitial
        case waitingRetry
        case failed
    }

    private static let log = Logger(subsystem: "app.hyperglide", category: "settings")

    let domain: String
    let plistURL: URL
    let status: SettingsSaveStatus

    private let store: SettingsStore
    private let markerStore: PrivacyMarkerStore
    private weak var trackedDefaults: TrackedSettingsDefaults?
    private let clock: SettingsSaveClock
    private let readFile: @Sendable (URL) async -> SettingsFile
    private let readFileStamp: @Sendable (URL) -> SettingsFileStamp
    private let isAnotherCopyRunning: @MainActor () -> Bool
    private let logSink: ((String) -> Void)?

    /// Controlled keys observed in macOS memory at launch (`t = 0`) so the one-time 15 s startup check adopts only
    /// unsaved values left over from launch/migrations and never post-launch external Terminal changes.
    private let startupMemorySnapshot: [String: Any]
    /// Most recent readable `.plist` contents, used so retries never relax a stricter value already on disk.
    private var lastKnownDiskValues: [String: Any]?
    /// The app's intended values for controlled keys awaiting disk confirmation.
    private var intended: [String: Any] = [:]
    private var retriedKeys: Set<String> = []
    private var failedMarkerKeys: Set<String> = []
    /// Conscious relaxations whose marker file could not be removed yet; retried automatically until writable.
    private var pendingMarkerClears: [PrivacyTightening] = []
    private var failedMarkerClearKeys: Set<String> = []
    private var hasDamagedPrivacyMarkers: Bool
    private var hasPendingDamagedMarkersCleanup: Bool
    private var startupCheckCompleted: Bool = false
    private let startupCheckTime: TimeInterval
    private var lastChangeAt: TimeInterval
    private var lastFailureStamp: SettingsFileStamp?
    private var nextFailureRetryAt: TimeInterval = 0
    private var lastRetryAt: TimeInterval = -.infinity

    private(set) var phase: Phase = .idle
    private var activeTimer: SettingsSaveTimerToken?
    private var checkTask: Task<Void, Never>?
    private var checkGeneration: UInt64 = 0
    private var activeWaitWake: (@MainActor () -> Void)?

    var hasScheduledTimerForTesting: Bool { activeTimer != nil }
    var pendingKeysForTesting: Set<String> { Set(intended.keys) }
    var hasPendingChanges: Bool { !intended.isEmpty }

    /// Awaits any in-flight verification task triggered by a timer so tests never race the scheduler.
    func drainChecksForTesting() async {
        while let task = checkTask {
            await task.value
            if checkTask == task {
                checkTask = nil
                break
            }
        }
    }

    init(
        domain: String,
        plistURL: URL,
        store: SettingsStore,
        markerStore: PrivacyMarkerStore,
        status: SettingsSaveStatus,
        launchResult: PrivacyMarkersLaunchResult = .clean,
        trackedDefaults: TrackedSettingsDefaults? = nil,
        clock: SettingsSaveClock? = nil,
        readFile: @escaping @Sendable (URL) async -> SettingsFile = { url in
            await Task.detached(priority: .utility) { SettingsFile.read(url) }.value
        },
        readFileStamp: @escaping @Sendable (URL) -> SettingsFileStamp = { url in
            SettingsFileStamp.read(url)
        },
        isAnotherCopyRunning: @escaping @MainActor () -> Bool = { false },
        logSink: ((String) -> Void)? = nil
    ) {
        self.domain = domain
        self.plistURL = plistURL
        self.store = store
        self.markerStore = markerStore
        self.trackedDefaults = trackedDefaults
        self.status = status
        let resolvedClock = clock ?? LiveSettingsSaveClock()
        self.clock = resolvedClock
        self.readFile = readFile
        self.readFileStamp = readFileStamp
        self.isAnotherCopyRunning = isAnotherCopyRunning
        self.logSink = logSink
        self.startupMemorySnapshot = store.values(of: domain)
            .filter { ControlledSettings.keys.contains($0.key) }
            .mapValues(PlistComparison.normalize)
        self.hasDamagedPrivacyMarkers = launchResult.damagedMarkersFile
        self.hasPendingDamagedMarkersCleanup = launchResult.damagedMarkersFile
        self.lastChangeAt = resolvedClock.now
        self.startupCheckTime = resolvedClock.now + Self.initialWait

        trackedDefaults?.setPrivacyOverlays(launchResult.activeMarkers)

        for (key, value) in launchResult.expectedOnDisk where ControlledSettings.keys.contains(key) {
            intended[key] = PlistComparison.normalize(value)
        }
        publishStatus()
        // One-time startup check after 15 s: detects unsaved memory surviving from a previous launch (or launch
        // migrations) and verifies any launch-enforced privacy markers. Healthy launches finish idle with zero timers.
        phase = .waitingInitial
        scheduleTimer(after: Self.initialWait)
    }

    func stop() {
        checkGeneration &+= 1
        activeTimer?.cancel()
        activeTimer = nil
        checkTask?.cancel()
        checkTask = nil
        cancelPendingWait()
    }

    /// Wakes an active `waitForPendingSave` immediately (e.g. when the user clicks "Later" in the update window).
    func cancelPendingWait() {
        activeWaitWake?()
    }

    // MARK: Recording intent

    /// Records the app's intended value for a controlled key (called by `TrackedSettingsDefaults` on every write).
    /// Passing `nil` clears any stale pending intent after an explicit `set(nil, forKey:)` or `removeObject(forKey:)`.
    func recordIntent(key: String, value: Any?) {
        guard ControlledSettings.keys.contains(key) else { return }
        guard let value else {
            intended.removeValue(forKey: key)
            retriedKeys.remove(key)
            if intended.isEmpty {
                if pendingMarkerClears.isEmpty && startupCheckCompleted {
                    finishIdle()
                } else if phase == .failed {
                    phase = .idle
                    lastFailureStamp = nil
                    publishStatus()
                    if !pendingMarkerClears.isEmpty {
                        scheduleTimer(after: Self.failurePollInterval)
                    }
                }
            }
            return
        }

        intended[key] = PlistComparison.normalize(value)
        lastChangeAt = clock.now

        if phase == .failed {
            // Stay in `.failed`; throttle immediate retry so dragging a slider never spams `synchronize()`.
            lastFailureStamp = nil
            if clock.now - lastRetryAt >= Self.failureChangeRetryThrottle {
                retryKeys(Set(intended.keys), diskValues: lastKnownDiskValues)
                nextFailureRetryAt = clock.now + Self.failureRetryInterval
            }
            scheduleFailurePoll()
        } else {
            phase = .waitingInitial
            scheduleTimer(after: Self.initialWait)
        }
    }

    // MARK: PrivacyMarkerHandling

    func recordPrivacyTightening(_ tightening: PrivacyTightening) {
        let existing = store.values(of: domain)
        let preferredEngine = existing["voiceAccuracy"] as? String
        let preferredHandoverMode = existing["handoverMode"] as? String
        let saved = markerStore.record(tightening, preferredEngine: preferredEngine,
                                       preferredHandoverMode: preferredHandoverMode)
        let current = store.values(of: domain)
        let entry = PrivacyMarkerEntry.make(tightening, date: Date())
        if saved {
            trackedDefaults?.applyPrivacyOverlay(entry)
        }
        for (key, value) in entry.strictValues(merging: current) where ControlledSettings.keys.contains(key) {
            intended[key] = PlistComparison.normalize(value)
        }
        lastChangeAt = clock.now
        pendingMarkerClears.removeAll { $0.matchesIdentity(of: tightening) }
        failedMarkerClearKeys = Set(pendingMarkerClears.flatMap(\.affectedKeys))
        if !saved {
            failedMarkerKeys.formUnion(tightening.affectedKeys)
            let keysText = tightening.affectedKeys.sorted().joined(separator: ", ")
            logError("Couldn't save privacy marker for keys: \(keysText)")
        }
        publishStatus()
        if phase == .failed {
            lastFailureStamp = nil
            scheduleFailurePoll()
        } else {
            phase = .waitingInitial
            scheduleTimer(after: Self.initialWait)
        }
    }

    func clearPrivacyTightening(_ tightening: PrivacyTightening) {
        let existing = store.values(of: domain)
        let preferredEngine = existing["voiceAccuracy"] as? String
        let preferredHandoverMode = existing["handoverMode"] as? String
        let cleared = markerStore.clear(tightening, preferredEngine: preferredEngine,
                                        preferredHandoverMode: preferredHandoverMode)
        trackedDefaults?.removePrivacyOverlay(matching: tightening)
        failedMarkerKeys.subtract(tightening.affectedKeys)
        pendingMarkerClears.removeAll { $0.matchesIdentity(of: tightening) }
        if !cleared {
            pendingMarkerClears.append(tightening)
            let keysText = tightening.affectedKeys.sorted().joined(separator: ", ")
            logError("Couldn't clear privacy marker for keys: \(keysText)")
        }
        failedMarkerClearKeys = Set(pendingMarkerClears.flatMap(\.affectedKeys))
        publishStatus()
        if !cleared {
            if phase == .failed {
                scheduleFailurePoll()
            } else {
                scheduleTimer(after: Self.failurePollInterval)
            }
        }
    }

    // MARK: Verification & Retry

    /// Runs one verification cycle against the disk file (called by timer or directly in tests).
    func verifyNow() async {
        let generation = checkGeneration
        retryPendingMarkerClears()
        if phase == .failed {
            await pollWhileFailed(generation: generation)
            return
        }

        let file = await readFile(plistURL)
        guard checkGeneration == generation else { return }
        if case let .readable(_, diskValues) = file {
            lastKnownDiskValues = diskValues
        }

        if !startupCheckCompleted, clock.now >= startupCheckTime {
            adoptStartupDifferences(against: file)
        }

        guard !intended.isEmpty else {
            finishOrContinuePolling()
            return
        }

        let mismatched = resolveConfirmedKeys(against: file)
        if mismatched.isEmpty {
            finishOrContinuePolling()
            return
        }

        let sortedMismatched = mismatched.sorted()
        logNotice("Settings not yet matching disk for keys: \(sortedMismatched.joined(separator: ", "))")

        switch phase {
        case .idle, .waitingInitial:
            if !retriedKeys.isDisjoint(with: mismatched) {
                enterFailed(mismatched: sortedMismatched)
            } else {
                retryKeys(mismatched, diskValues: file.values)
                retriedKeys.formUnion(mismatched)
                phase = .waitingRetry
                scheduleTimer(after: Self.retryWait)
            }

        case .waitingRetry:
            enterFailed(mismatched: sortedMismatched)

        case .failed:
            scheduleFailurePoll()
        }
    }

    /// Used by the updater before swapping files: waits at most `timeout` (15 s) from the last change, checking the
    /// file every ~0.5 s, and returns immediately once confirmed. Never turns a fresh change into `.failed`.
    func waitForPendingSave(
        timeout: TimeInterval = SettingsSaveMonitor.updateConfirmTimeout,
        isCancelled: @escaping @MainActor () -> Bool = { false }
    ) async -> SettingsSaveWaitResult {
        if isCancelled() { return .cancelled }
        retryPendingMarkerClears()

        if !startupCheckCompleted {
            let file = await readFile(plistURL)
            if isCancelled() { return .cancelled }
            if case let .readable(_, diskValues) = file { lastKnownDiskValues = diskValues }
            adoptStartupDifferences(against: file)
            _ = resolveConfirmedKeys(against: file)
        }

        if intended.isEmpty {
            if status.blocksUpdate { return .failed }
            finishOrContinuePolling()
            return .saved
        }

        let initialStamp = readFileStamp(plistURL)
        let initialFile = await readFile(plistURL)
        if isCancelled() { return .cancelled }
        if case let .readable(_, diskValues) = initialFile { lastKnownDiskValues = diskValues }
        if resolveConfirmedKeys(against: initialFile).isEmpty {
            retryPendingMarkerClears()
            finishOrContinuePolling()
            return status.blocksUpdate ? .failed : .saved
        }
        if phase == .failed || status.isMarkerSaveFailed {
            return .failed
        }

        var lastSeenStamp = initialStamp
        let waitStartedAt = clock.now
        let effectiveDeadline: () -> TimeInterval = {
            let fromLastChange = self.lastChangeAt + max(0, timeout)
            return fromLastChange > waitStartedAt ? fromLastChange : waitStartedAt + max(0, timeout)
        }

        while clock.now < effectiveDeadline() {
            if isCancelled() { return .cancelled }
            let remaining = effectiveDeadline() - clock.now
            let step = min(Self.updatePollStep, remaining)
            guard step > 0 else { break }
            await sleep(step)
            if isCancelled() { return .cancelled }
            retryPendingMarkerClears()

            if intended.isEmpty {
                return status.blocksUpdate ? .failed : .saved
            }
            let stamp = readFileStamp(plistURL)
            if stamp != lastSeenStamp {
                lastSeenStamp = stamp
                let file = await readFile(plistURL)
                if isCancelled() { return .cancelled }
                if case let .readable(_, diskValues) = file { lastKnownDiskValues = diskValues }
                if resolveConfirmedKeys(against: file).isEmpty {
                    finishOrContinuePolling()
                    return status.blocksUpdate ? .failed : .saved
                }
            }
            if phase == .failed || status.isMarkerSaveFailed {
                return .failed
            }
        }

        if isCancelled() { return .cancelled }
        retryPendingMarkerClears()
        let finalFile = await readFile(plistURL)
        if isCancelled() { return .cancelled }
        if case let .readable(_, diskValues) = finalFile { lastKnownDiskValues = diskValues }
        if resolveConfirmedKeys(against: finalFile).isEmpty {
            finishOrContinuePolling()
            return status.blocksUpdate ? .failed : .saved
        }
        if phase == .failed || status.isMarkerSaveFailed {
            return .failed
        }
        // Fresh change hasn't reached disk yet within the wait window: do NOT mark `.failed`.
        return .stillSaving
    }

    // MARK: Internals

    private func retryPendingMarkerClears() {
        guard !pendingMarkerClears.isEmpty else { return }
        let existing = store.values(of: domain)
        let preferredEngine = existing["voiceAccuracy"] as? String
        let preferredHandoverMode = existing["handoverMode"] as? String
        pendingMarkerClears.removeAll {
            markerStore.clear($0, preferredEngine: preferredEngine, preferredHandoverMode: preferredHandoverMode)
        }
        failedMarkerClearKeys = Set(pendingMarkerClears.flatMap(\.affectedKeys))
        publishStatus()
    }

    private func finishOrContinuePolling() {
        if !pendingMarkerClears.isEmpty {
            retriedKeys.removeAll()
            failedMarkerKeys.removeAll()
            lastFailureStamp = nil
            phase = .idle
            publishStatus()
            scheduleTimer(after: Self.failurePollInterval)
        } else if startupCheckCompleted {
            finishIdle()
        } else {
            phase = .waitingInitial
            scheduleTimer(after: max(0.05, startupCheckTime - clock.now))
        }
    }

    private func adoptStartupDifferences(against file: SettingsFile) {
        startupCheckCompleted = true
        guard !startupMemorySnapshot.isEmpty else { return }

        let currentMemory = store.values(of: domain)
        let diskValues: [String: Any]? = switch file {
        case .missing: [:]
        case .damaged: nil
        case let .readable(_, values): values
        }

        var adopted: [String] = []
        for (key, snapshotValue) in startupMemorySnapshot where intended[key] == nil {
            guard let liveValue = currentMemory[key],
                  PlistComparison.equals(PlistComparison.normalize(liveValue), snapshotValue) else {
                continue
            }
            let matchesDisk = diskValues.map { PlistComparison.equals($0[key], snapshotValue) } ?? false
            if !matchesDisk {
                intended[key] = snapshotValue
                adopted.append(key)
            }
        }
        if !adopted.isEmpty {
            logNotice("Adopted unsaved startup settings for keys: \(adopted.sorted().joined(separator: ", "))")
        }
    }

    private func enterFailed(mismatched: [String]) {
        phase = .failed
        lastFailureStamp = readFileStamp(plistURL)
        nextFailureRetryAt = clock.now + Self.failureRetryInterval
        publishStatus()
        logError("Settings failed to save to disk for keys: \(mismatched.joined(separator: ", "))")
        scheduleFailurePoll()
    }

    /// In `.failed`, checks file metadata (`stat`) every ~5 s and parses content only when the file changed;
    /// still retries writes through the system API every 60 s.
    private func pollWhileFailed(generation: UInt64) async {
        guard !intended.isEmpty else {
            finishOrContinuePolling()
            return
        }
        let stamp = readFileStamp(plistURL)
        var parsedFile = false
        var parsedValues = lastKnownDiskValues
        if stamp != lastFailureStamp {
            let file = await readFile(plistURL)
            guard checkGeneration == generation else { return }
            lastFailureStamp = stamp
            parsedFile = true
            if case let .readable(_, diskValues) = file {
                lastKnownDiskValues = diskValues
                parsedValues = diskValues
            }
            if resolveConfirmedKeys(against: file).isEmpty {
                finishOrContinuePolling()
                return
            }
        }

        if clock.now >= nextFailureRetryAt {
            if !parsedFile {
                let file = await readFile(plistURL)
                guard checkGeneration == generation else { return }
                lastFailureStamp = stamp
                if case let .readable(_, diskValues) = file {
                    lastKnownDiskValues = diskValues
                    parsedValues = diskValues
                }
                if resolveConfirmedKeys(against: file).isEmpty {
                    finishOrContinuePolling()
                    return
                }
            }
            retryKeys(Set(intended.keys), diskValues: parsedValues)
            nextFailureRetryAt = clock.now + Self.failureRetryInterval
            lastFailureStamp = readFileStamp(plistURL)
        }

        scheduleFailurePoll()
    }

    private func scheduleFailurePoll() {
        let timeToRetry = max(0.05, nextFailureRetryAt - clock.now)
        let delay = min(Self.failurePollInterval, timeToRetry)
        scheduleTimer(after: delay)
    }

    private func resolveConfirmedKeys(against file: SettingsFile) -> Set<String> {
        guard case let .readable(_, diskValues) = file else {
            return Set(intended.keys)
        }

        var confirmed: [String] = []
        for (key, expected) in intended {
            if PlistComparison.equals(diskValues[key], expected) {
                confirmed.append(key)
            }
        }
        for key in confirmed {
            intended.removeValue(forKey: key)
            retriedKeys.remove(key)
            failedMarkerKeys.remove(key)
        }

        let returned = store.values(of: domain)
        markerStore.pruneConfirmed(file: diskValues, returned: returned)
        trackedDefaults?.prunePrivacyOverlays(file: diskValues, returned: returned)
        if intended.isEmpty && hasPendingDamagedMarkersCleanup,
           PrivacyMarkers.appsOnlyInFile(diskValues, returned: returned).isEmpty {
            markerStore.removeFile()
            trackedDefaults?.clearAllPrivacyOverlays()
            hasPendingDamagedMarkersCleanup = false
        }
        publishStatus()
        return Set(intended.keys)
    }

    private func finishIdle() {
        checkGeneration &+= 1
        activeTimer?.cancel()
        activeTimer = nil
        retriedKeys.removeAll()
        failedMarkerKeys.removeAll()
        lastFailureStamp = nil
        phase = .idle
        publishStatus()
    }

    /// Retries ONLY keys with an app intent that are missing from disk. NEVER removes any key, NEVER writes while
    /// another copy of Hyperglide is running, and NEVER writes a milder value for any of the nine privacy settings.
    private func retryKeys(_ keys: Set<String>, diskValues: [String: Any]?) {
        let sorted = keys.sorted()
        guard !sorted.isEmpty else { return }
        if isAnotherCopyRunning() {
            logNotice("Skipped retry while another copy is running for keys: \(sorted.joined(separator: ", "))")
            return
        }
        let memoryValues = store.values(of: domain)
        let effectiveDiskValues = diskValues ?? lastKnownDiskValues
        var allowed: [String] = []
        var skippedMilder: [String] = []
        for key in sorted {
            guard let value = intended[key] else { continue }
            if PrivacyMarkers.isMilderPrivacyValue(
                key: key,
                value: value,
                diskValues: effectiveDiskValues,
                memoryValues: memoryValues
            ) {
                skippedMilder.append(key)
                continue
            }
            store.set(value, forKey: key)
            allowed.append(key)
        }
        if !skippedMilder.isEmpty {
            logNotice("Skipped retry for milder privacy keys: \(skippedMilder.joined(separator: ", "))")
        }
        guard !allowed.isEmpty else { return }
        store.synchronize()
        lastRetryAt = clock.now
        logNotice("Retried saving settings for keys: \(allowed.joined(separator: ", "))")
    }

    private func scheduleTimer(after delay: TimeInterval) {
        checkGeneration &+= 1
        activeTimer?.cancel()
        let generation = checkGeneration
        activeTimer = clock.schedule(after: delay) { [weak self] in
            guard let self, self.checkGeneration == generation else { return }
            self.activeTimer = nil
            self.checkTask = Task { @MainActor [weak self] in
                await self?.verifyNow()
            }
        }
    }

    private func sleep(_ delay: TimeInterval) async {
        await withCheckedContinuation { continuation in
            var resumed = false
            var token: SettingsSaveTimerToken?
            let finish: @MainActor () -> Void = { [weak self] in
                guard !resumed else { return }
                resumed = true
                token?.cancel()
                token = nil
                self?.activeWaitWake = nil
                continuation.resume()
            }
            activeWaitWake = finish
            token = clock.schedule(after: delay, action: finish)
        }
    }

    private func publishStatus() {
        status.update(
            saveFailed: phase == .failed,
            markerSaveFailed: !failedMarkerKeys.isEmpty || !failedMarkerClearKeys.isEmpty,
            damagedPrivacyMarkers: hasDamagedPrivacyMarkers
        )
    }

    private func logNotice(_ line: String) {
        Self.log.notice("\(line, privacy: .public)")
        logSink?(line)
    }

    private func logError(_ line: String) {
        Self.log.error("\(line, privacy: .public)")
        logSink?(line)
    }
}

/// Prepared at launch after `SettingsGuard` and `LegacyDataMigration`, before `AppSettings.shared` is created.
struct SettingsPersistenceLaunch {
    let domain: String
    let plistURL: URL
    let folder: URL
    let store: SettingsStore
    let trackedDefaults: TrackedSettingsDefaults
    let markerStore: PrivacyMarkerStore
    let launchResult: PrivacyMarkersLaunchResult

    private static let pendingLock = NSLock()
    private static var pendingLive: SettingsPersistenceLaunch?

    /// Runs `prepareLive()` and stores it for `AppDelegate()` to take at launch.
    static func prepareAndStoreLive() {
        let prepared = prepareLive()
        pendingLock.lock()
        pendingLive = prepared
        pendingLock.unlock()
    }

    static func takePendingLive() -> SettingsPersistenceLaunch? {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        let value = pendingLive
        pendingLive = nil
        return value
    }

    /// nil in `swift run` (no bundle id) or earlier bundle ids.
    static func prepareLive() -> SettingsPersistenceLaunch? {
        let files = FileManager.default
        guard let bundleID = Bundle.main.bundleIdentifier,
              !RenameMigration.sources.contains(where: { $0.defaultsDomain == bundleID }) else { return nil }
        let library = files.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? files.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? library.appendingPathComponent("Application Support")
        let folder = support.appendingPathComponent(RenameMigration.newSupportFolder)
        let plistURL = library.appendingPathComponent("Preferences").appendingPathComponent("\(bundleID).plist")
        let store = SystemSettingsStore(defaults: .standard)
        let markerStore = PrivacyMarkerStore(folder: folder)
        let launchResult = PrivacyMarkers.applyAtLaunch(store: store, domain: bundleID, fileURL: plistURL, markerStore: markerStore)
        // Apply read overlay before `AppDelegate()` / `AppSettings.shared` is created so markers win even if macOS
        // rejected the launch writes.
        TrackedSettingsDefaults.live.setPrivacyOverlays(launchResult.activeMarkers)
        return SettingsPersistenceLaunch(
            domain: bundleID,
            plistURL: plistURL,
            folder: folder,
            store: store,
            trackedDefaults: .live,
            markerStore: markerStore,
            launchResult: launchResult
        )
    }

    @MainActor
    func makeMonitor(
        status: SettingsSaveStatus,
        isAnotherCopyRunning: @escaping @MainActor () -> Bool = { false }
    ) -> SettingsSaveMonitor {
        let monitor = SettingsSaveMonitor(
            domain: domain,
            plistURL: plistURL,
            store: store,
            markerStore: markerStore,
            status: status,
            launchResult: launchResult,
            trackedDefaults: trackedDefaults,
            isAnotherCopyRunning: isAnotherCopyRunning
        )
        trackedDefaults.setWriteHandler { [weak monitor] key, value in
            if Thread.isMainThread {
                MainActor.assumeIsolated { monitor?.recordIntent(key: key, value: value) }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { monitor?.recordIntent(key: key, value: value) }
                }
            }
        }
        return monitor
    }
}
