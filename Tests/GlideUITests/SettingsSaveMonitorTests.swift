import Foundation
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// Deterministic clock with zero real sleeping: timers run only when `advance(by:)` moves virtual time forward.
@MainActor
final class FakeSettingsSaveClock: SettingsSaveClock {
    private final class Entry: SettingsSaveTimerToken {
        let id: UInt64
        let fireAt: TimeInterval
        var action: (@MainActor () -> Void)?
        var cancelled = false

        init(id: UInt64, fireAt: TimeInterval, action: @escaping @MainActor () -> Void) {
            self.id = id
            self.fireAt = fireAt
            self.action = action
        }

        func cancel() {
            cancelled = true
            action = nil
        }
    }

    private(set) var now: TimeInterval = 1_000
    private var nextID: UInt64 = 1
    private var entries: [Entry] = []
    /// Called after each timer fires so async verification tasks complete deterministically before checking next timers.
    var onAfterFire: (@MainActor () async -> Void)?

    var activeTimerCount: Int {
        entries.filter { !$0.cancelled && $0.action != nil }.count
    }

    func schedule(after delay: TimeInterval, action: @escaping @MainActor () -> Void) -> SettingsSaveTimerToken {
        let entry = Entry(id: nextID, fireAt: now + max(0, delay), action: action)
        nextID += 1
        entries.append(entry)
        return entry
    }

    /// Advances virtual time by `seconds`, firing due timers in chronological order and letting spawned tasks settle.
    func advance(by seconds: TimeInterval) async {
        let target = now + max(0, seconds)
        while true {
            entries.removeAll { $0.cancelled || $0.action == nil }
            guard let next = entries
                .filter({ $0.fireAt <= target })
                .min(by: { $0.fireAt == $1.fireAt ? $0.id < $1.id : $0.fireAt < $1.fireAt })
            else {
                break
            }
            now = next.fireAt
            let action = next.action
            next.action = nil
            next.cancelled = true
            action?()
            await onAfterFire?()
            await settle()
        }
        now = target
        await onAfterFire?()
        await settle()
    }

    func settle() async {
        for _ in 0..<25 { await Task.yield() }
    }
}

/// A `UserDefaults` wrapper that drops all writes when `rejectsWrites` is true (simulates macOS refusing writes
/// immediately while the app keeps the new value in memory).
final class RejectingDefaults: UserDefaults, @unchecked Sendable {
    let backing: InMemoryDefaults
    var rejectsWrites = false

    init(backing: InMemoryDefaults) {
        self.backing = backing
        super.init(suiteName: nil)!
    }

    override func set(_ value: Any?, forKey defaultName: String) { if !rejectsWrites { backing.set(value, forKey: defaultName) } }
    override func set(_ value: Bool, forKey defaultName: String) { if !rejectsWrites { backing.set(value, forKey: defaultName) } }
    override func set(_ value: Int, forKey defaultName: String) { if !rejectsWrites { backing.set(value, forKey: defaultName) } }
    override func set(_ value: Float, forKey defaultName: String) { if !rejectsWrites { backing.set(value, forKey: defaultName) } }
    override func set(_ value: Double, forKey defaultName: String) { if !rejectsWrites { backing.set(value, forKey: defaultName) } }
    override func set(_ url: URL?, forKey defaultName: String) { if !rejectsWrites { backing.set(url, forKey: defaultName) } }
    override func setValue(_ value: Any?, forKey key: String) { if !rejectsWrites { backing.setValue(value, forKey: key) } }
    override func removeObject(forKey defaultName: String) { if !rejectsWrites { backing.removeObject(forKey: defaultName) } }

    override func object(forKey defaultName: String) -> Any? { backing.object(forKey: defaultName) }
    override func value(forKey key: String) -> Any? { backing.value(forKey: key) }
    override func string(forKey defaultName: String) -> String? { backing.string(forKey: defaultName) }
    override func bool(forKey defaultName: String) -> Bool { backing.bool(forKey: defaultName) }
    override func integer(forKey defaultName: String) -> Int { backing.integer(forKey: defaultName) }
    override func double(forKey defaultName: String) -> Double { backing.double(forKey: defaultName) }
    override func float(forKey defaultName: String) -> Float { backing.float(forKey: defaultName) }
    override func data(forKey defaultName: String) -> Data? { backing.data(forKey: defaultName) }
    override func array(forKey defaultName: String) -> [Any]? { backing.array(forKey: defaultName) }
    override func stringArray(forKey defaultName: String) -> [String]? { backing.stringArray(forKey: defaultName) }
    override func dictionary(forKey defaultName: String) -> [String: Any]? { backing.dictionary(forKey: defaultName) }
    override func url(forKey defaultName: String) -> URL? { backing.url(forKey: defaultName) }
    override func dictionaryRepresentation() -> [String: Any] { backing.dictionaryRepresentation() }
    override func persistentDomain(forName domainName: String) -> [String: Any]? { backing.persistentDomain(forName: domainName) }
    override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) { backing.setPersistentDomain(domain, forName: domainName) }
    override func removePersistentDomain(forName domainName: String) { backing.removePersistentDomain(forName: domainName) }
    override func synchronize() -> Bool { true }
}

/// Fake disk and macOS preferences store: accepts changes in memory (`InMemoryDefaults`), writes to a temporary `.plist`
/// file ONLY when `flushToDisk()` is explicitly called, and never touches `~/Library/Preferences`.
final class FakeSettingsDisk: SettingsStore {
    let root: URL
    let domain: String
    let defaults: InMemoryDefaults
    let rejectingDefaults: RejectingDefaults
    let trackedDefaults: TrackedSettingsDefaults
    var refusesMemoryWrites: Bool {
        get { rejectingDefaults.rejectsWrites }
        set { rejectingDefaults.rejectsWrites = newValue }
    }
    private(set) var setCalls: [String] = []
    private(set) var removeAllCalls: [String] = []
    private(set) var synchronizeCalls = 0
    private(set) var fileReadCount = 0
    var onBeforeSet: ((String) -> Void)?

    init() throws {
        domain = "app.hyperglide.mac.save-test-\(UUID().uuidString)"
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hg-save-test-\(UUID().uuidString)", isDirectory: true)
        defaults = InMemoryDefaults(suiteName: domain)!
        rejectingDefaults = RejectingDefaults(backing: defaults)
        trackedDefaults = TrackedSettingsDefaults(backing: rejectingDefaults)
        try FileManager.default.createDirectory(at: preferences, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        cleanup()
    }

    func cleanup() {
        trackedDefaults.setWriteHandler(nil)
        InMemoryDefaults().removePersistentDomain(forName: domain)
        try? FileManager.default.removeItem(at: root)
    }

    var preferences: URL { root.appendingPathComponent("Preferences", isDirectory: true) }
    var folder: URL { root.appendingPathComponent("Application Support/Hyperglide", isDirectory: true) }
    var plistURL: URL { preferences.appendingPathComponent("\(domain).plist") }

    func flushToDisk() throws {
        let values = defaults.persistentDomain(forName: domain) ?? [:]
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        try data.write(to: plistURL, options: .atomic)
    }

    func writeDiskValues(_ values: [String: Any]) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        try data.write(to: plistURL, options: .atomic)
    }

    func resetFileReadCount() { fileReadCount = 0 }

    func readPlistCounting(_ url: URL) -> SettingsFile {
        fileReadCount += 1
        return SettingsFile.read(url)
    }

    // MARK: SettingsStore

    func values(of domain: String) -> [String: Any] {
        defaults.persistentDomain(forName: domain) ?? [:]
    }

    func removeAll(from domain: String) {
        removeAllCalls.append(domain)
        if !refusesMemoryWrites { defaults.removePersistentDomain(forName: domain) }
    }

    func set(_ value: Any, forKey key: String) {
        onBeforeSet?(key)
        setCalls.append(key)
        if !refusesMemoryWrites { defaults.set(value, forKey: key) }
    }

    func synchronize() {
        synchronizeCalls += 1
    }
}

@MainActor
final class SettingsSaveMonitorTests: XCTestCase {
    private var disk: FakeSettingsDisk!
    private var clock: FakeSettingsSaveClock!
    private var status: SettingsSaveStatus!
    private var logs: [String] = []

    override func setUpWithError() throws {
        usePolishInterface()
        disk = try FakeSettingsDisk()
        clock = FakeSettingsSaveClock()
        status = SettingsSaveStatus()
        logs = []
    }

    override func tearDown() {
        disk.cleanup()
    }

    private func makeMonitor(
        disk overrideDisk: FakeSettingsDisk? = nil,
        clock overrideClock: FakeSettingsSaveClock? = nil,
        status overrideStatus: SettingsSaveStatus? = nil,
        markerStore: PrivacyMarkerStore? = nil,
        launchResult: PrivacyMarkersLaunchResult = .clean,
        isAnotherCopyRunning: @escaping @MainActor () -> Bool = { false }
    ) -> SettingsSaveMonitor {
        let d = overrideDisk ?? disk!
        let c = overrideClock ?? clock!
        let s = overrideStatus ?? status!
        let monitor = SettingsSaveMonitor(
            domain: d.domain,
            plistURL: d.plistURL,
            store: d,
            markerStore: markerStore ?? PrivacyMarkerStore(folder: d.folder, now: { Date(timeIntervalSince1970: 1_800_000_000) }),
            status: s,
            launchResult: launchResult,
            trackedDefaults: d.trackedDefaults,
            clock: c,
            readFile: { url in d.readPlistCounting(url) },
            isAnotherCopyRunning: isAnotherCopyRunning,
            logSink: { [weak self] line in self?.logs.append(line) }
        )
        d.trackedDefaults.setWriteHandler { [weak monitor] key, value in
            MainActor.assumeIsolated { monitor?.recordIntent(key: key, value: value) }
        }
        c.onAfterFire = { [weak monitor] in await monitor?.drainChecksForTesting() }
        return monitor
    }

    // MARK: Failed saves (empty read, immediate rejection, revert, all 4 writers)

    /// MacOS stops returning everything mid-session while the file is healthy.
    /// Monitor must do ZERO writes and ZERO removals, leaving the healthy file untouched.
    func testEmptyReadDuringSessionDoesNotWriteOrDeleteAnything() async throws {
        let full: [String: Any] = [
            "model": "opus",
            "customInstructions": "moje",
            "hotKey": "x",
            "providerImageModes": ["codex": "never"],
        ]
        disk.defaults.setPersistentDomain(full, forName: disk.domain)
        try disk.flushToDisk()
        let beforeBytes = try Data(contentsOf: disk.plistURL)
        let monitor = makeMonitor()

        // Complete healthy startup check first -> idle, zero timers.
        await clock.advance(by: 15)
        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertEqual(clock.activeTimerCount, 0)

        // macOS suddenly stops returning anything, and an uncontrolled setting (window frame) is written.
        disk.defaults.removePersistentDomain(forName: disk.domain)
        disk.trackedDefaults.set("0 0 860 660", forKey: "NSWindow Frame GlideSettingsWindow")
        await clock.advance(by: 120)

        XCTAssertEqual(disk.setCalls, [], "monitor must write nothing when app had no controlled intent")
        XCTAssertEqual(disk.removeAllCalls, [], "monitor must never remove settings")
        XCTAssertEqual(try Data(contentsOf: disk.plistURL), beforeBytes, "healthy disk file untouched")
        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertEqual(clock.activeTimerCount, 0)

        // Even if macOS drops memory BEFORE the 15 s startup check: still zero writes and zero removals.
        let d2 = try FakeSettingsDisk()
        defer { d2.cleanup() }
        d2.defaults.setPersistentDomain(full, forName: d2.domain)
        try d2.flushToDisk()
        let c2 = FakeSettingsSaveClock()
        let s2 = SettingsSaveStatus()
        let m2 = makeMonitor(disk: d2, clock: c2, status: s2)
        d2.defaults.removePersistentDomain(forName: d2.domain)
        await c2.advance(by: 60)
        XCTAssertEqual(d2.setCalls, [])
        XCTAssertEqual(d2.removeAllCalls, [])
        XCTAssertEqual(m2.phase, .idle)
    }

    /// If the app had an active controlled-key intent and macOS drops memory, monitor ONLY retries setting
    /// the intended value — NEVER removes any key.
    func testControlledKeyMissingFromMemoryWithActiveIntentIsOnlySetNeverRemoved() async throws {
        disk.defaults.set("sonnet", forKey: "model")
        try disk.flushToDisk()
        let monitor = makeMonitor()
        await clock.advance(by: 15)

        let settings = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        settings.model = "opus"

        // macOS drops everything from memory before disk flush.
        disk.defaults.removePersistentDomain(forName: disk.domain)
        await clock.advance(by: 15)

        XCTAssertTrue(disk.setCalls.contains("model"), "retries setting the app's intended value: \(disk.setCalls)")
        XCTAssertEqual(disk.removeAllCalls, [], "never removes")
        XCTAssertEqual(disk.defaults.string(forKey: "model"), "opus")
        XCTAssertEqual(monitor.phase, .waitingRetry)
    }

    /// MacOS immediately rejects an ordinary AppSettings write.
    /// App shows "opus", macOS still returns "sonnet" -> monitor guards intent, retries at 15 s, fails at 30 s.
    func testRejectedOrdinarySettingChangeTriggersRetryAndFailure() async throws {
        disk.defaults.set("sonnet", forKey: "model")
        try disk.flushToDisk()
        let monitor = makeMonitor()
        await clock.advance(by: 15)

        let settings = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        disk.refusesMemoryWrites = true
        settings.model = "opus"

        XCTAssertEqual(settings.model, "opus")
        XCTAssertEqual(disk.values(of: disk.domain)["model"] as? String, "sonnet", "macOS rejected the write")
        XCTAssertTrue(monitor.pendingKeysForTesting.contains("model"), "\(monitor.pendingKeysForTesting)")

        await clock.advance(by: 15)
        XCTAssertTrue(disk.setCalls.contains("model"), "\(disk.setCalls)")
        XCTAssertEqual(monitor.phase, .waitingRetry)
        XCTAssertNil(status.issue)

        await clock.advance(by: 15)
        XCTAssertEqual(monitor.phase, .failed)
        XCTAssertEqual(status.issue, .saveFailed)
    }

    /// MacOS accepts an ordinary change in memory and silently reverts to the old value after 5 s.
    /// Monitor MUST NOT treat the revert as a user change or a match — it retries and fails at 30 s.
    func testAcceptedThenRevertedOrdinaryChangeTriggersRetryAndFailure() async throws {
        disk.defaults.set("sonnet", forKey: "model")
        try disk.flushToDisk()
        let monitor = makeMonitor()
        await clock.advance(by: 15)

        let settings = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        settings.model = "opus"
        await clock.advance(by: 5)

        // cfprefsd silently reverts memory back to the disk value "sonnet".
        disk.defaults.set("sonnet", forKey: "model")
        await clock.advance(by: 10)
        XCTAssertTrue(disk.setCalls.contains("model"), "at 15 s monitor retries the app's intended 'opus': \(disk.setCalls)")
        XCTAssertEqual(disk.defaults.string(forKey: "model"), "opus")
        XCTAssertEqual(monitor.phase, .waitingRetry)

        // Reverts again and never reaches disk -> fails at 30 s.
        disk.defaults.set("sonnet", forKey: "model")
        await clock.advance(by: 15)
        XCTAssertEqual(monitor.phase, .failed)
        XCTAssertEqual(status.issue, .saveFailed)
    }

    /// All four controlled-key writers (`AppSettings`, `GlideStudioMode`, `RecentModelPairs`, `APIKeyStore`)
    /// flow through `TrackedSettingsDefaults` into `SettingsSaveMonitor`.
    func testAllFourControlledKeyWritersFlowThroughTrackedDefaults() async throws {
        let monitor = makeMonitor()
        await clock.advance(by: 15)

        let appSettings = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        appSettings.model = "opus"

        let studio = GlideStudioMode(defaults: disk.trackedDefaults)
        studio.soundsEnabled = false

        let recents = RecentModelPairs(defaults: disk.trackedDefaults)
        recents.note(model: "opus", effort: "high")

        let keys = APIKeyStore(legacyDefaults: disk.trackedDefaults)
        keys.usesKeychain = false
        keys.recordLegacyAddresses(["openai": try XCTUnwrap(URL(string: "https://api.openai.com"))])

        XCTAssertTrue(monitor.pendingKeysForTesting.isSuperset(of: [
            "model",
            "glideStudioSoundsEnabled",
            RecentModelPairs.defaultsKey,
            APIKeyStore.legacyBindingsKey,
        ]))

        try disk.flushToDisk()
        await clock.advance(by: 15)
        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertNil(status.issue)
        XCTAssertEqual(clock.activeTimerCount, 0)
    }

    // MARK: Startup one-time check after 15 s

    /// App reopens while macOS memory still differs from the older `.plist` file on disk.
    /// After 15 s the monitor adopts the diff as intent, retries, and shows `.saveFailed` at 30 s.
    /// A healthy launch with matching disk schedules zero timers after 15 s.
    func testRelaunchWithOldDiskFileAndUnsavedMemoryRaisesWarningAfterStartupCheck() async throws {
        disk.defaults.set("sonnet", forKey: "model")
        try disk.flushToDisk()

        // Previous run left "opus" in macOS memory, never written to disk.
        disk.defaults.set("opus", forKey: "model")

        let relaunched = makeMonitor()
        XCTAssertNil(status.issue, "silent before 15 s")

        // At 14 s: still silent.
        await clock.advance(by: 14)
        XCTAssertNil(status.issue)
        XCTAssertEqual(disk.setCalls, [])

        // At 15 s: startup check adopts "model"="opus" and does the first retry.
        await clock.advance(by: 1)
        XCTAssertEqual(relaunched.pendingKeysForTesting, ["model"])
        XCTAssertEqual(disk.setCalls, ["model"])
        XCTAssertEqual(relaunched.phase, .waitingRetry)
        XCTAssertNil(status.issue)

        // At 30 s: still not on disk -> `.saveFailed` returns after relaunch!
        await clock.advance(by: 15)
        XCTAssertEqual(relaunched.phase, .failed)
        XCTAssertEqual(status.issue, .saveFailed)

        // Healthy start: disk matches memory -> zero retries, zero timers after 15 s.
        let healthyDisk = try FakeSettingsDisk()
        defer { healthyDisk.cleanup() }
        healthyDisk.defaults.set("opus", forKey: "model")
        try healthyDisk.flushToDisk()
        let healthyClock = FakeSettingsSaveClock()
        let healthyStatus = SettingsSaveStatus()
        let healthyMonitor = makeMonitor(disk: healthyDisk, clock: healthyClock, status: healthyStatus)
        await healthyClock.advance(by: 15)
        XCTAssertEqual(healthyMonitor.phase, .idle)
        XCTAssertNil(healthyStatus.issue)
        XCTAssertEqual(healthyDisk.setCalls, [])
        XCTAssertEqual(healthyClock.activeTimerCount, 0)
    }

    // MARK: Normal delay, late write, rejected write, 5 s stat-poll recovery, series, plist round-trip

    func testNormalTenSecondDelayRaisesNoAlarmAndHasZeroTimersAtRest() async throws {
        disk.defaults.set("sonnet", forKey: "model")
        try disk.flushToDisk()
        let monitor = makeMonitor()
        await clock.advance(by: 15)
        XCTAssertFalse(monitor.hasScheduledTimerForTesting, "idle after healthy startup check")
        XCTAssertEqual(clock.activeTimerCount, 0)

        disk.trackedDefaults.set("opus", forKey: "model")
        XCTAssertEqual(monitor.phase, .waitingInitial)
        XCTAssertNil(status.issue)

        // Typical macOS flush after 10 s.
        await clock.advance(by: 10)
        try disk.flushToDisk()
        XCTAssertNil(status.issue)
        XCTAssertEqual(disk.setCalls, [], "no retry needed")

        // Check runs at 15 s -> matches disk -> idle, zero timers.
        await clock.advance(by: 5)
        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertNil(status.issue)
        XCTAssertEqual(disk.setCalls, [], "still no retry")
        XCTAssertFalse(monitor.hasScheduledTimerForTesting)
        XCTAssertEqual(clock.activeTimerCount, 0, "zero timers at rest")
    }

    func testLateWriteAtNineAndFourteenSecondsRaisesNoAlarm() async throws {
        for delay in [9.0, 14.0] {
            let localDisk = try FakeSettingsDisk()
            defer { localDisk.cleanup() }
            let localClock = FakeSettingsSaveClock()
            let localStatus = SettingsSaveStatus()
            localDisk.defaults.set("sonnet", forKey: "model")
            try localDisk.flushToDisk()

            let monitor = makeMonitor(disk: localDisk, clock: localClock, status: localStatus)
            await localClock.advance(by: 15)

            localDisk.trackedDefaults.set("haiku", forKey: "model")
            await localClock.advance(by: delay)
            try localDisk.flushToDisk()
            await localClock.advance(by: 15 - delay)

            XCTAssertEqual(monitor.phase, .idle, "delay \(delay) s")
            XCTAssertNil(localStatus.issue, "delay \(delay) s")
            XCTAssertEqual(localDisk.setCalls, [], "no retry for delay \(delay) s")
            XCTAssertEqual(localClock.activeTimerCount, 0)
        }
    }

    func testDiskAcceptingInMemoryButNotWritingToFileFailsAfterWaitRetryAndWait() async throws {
        disk.defaults.set("sonnet", forKey: "model")
        try disk.flushToDisk()
        let beforeBytes = try Data(contentsOf: disk.plistURL)
        let monitor = makeMonitor()
        await clock.advance(by: 15)

        disk.trackedDefaults.set("opus", forKey: "model")

        // 14 s: still waiting, silent.
        await clock.advance(by: 14)
        XCTAssertNil(status.issue)
        XCTAssertFalse(status.blocksUserQuit)
        XCTAssertEqual(disk.setCalls, [])

        // 15 s: one retry through system API, still silent.
        await clock.advance(by: 1)
        XCTAssertEqual(monitor.phase, .waitingRetry)
        XCTAssertNil(status.issue)
        XCTAssertFalse(status.blocksUserQuit)
        XCTAssertEqual(disk.setCalls, ["model"])
        XCTAssertEqual(try Data(contentsOf: disk.plistURL), beforeBytes, "app never writes to the plist directly")

        // 29 s: still waiting for retry confirmation.
        await clock.advance(by: 14)
        XCTAssertNil(status.issue)

        // 30 s: now declared failed.
        await clock.advance(by: 1)
        XCTAssertEqual(monitor.phase, .failed)
        XCTAssertEqual(status.issue, .saveFailed)
        XCTAssertTrue(status.blocksUserQuit)
        XCTAssertEqual(status.title, "Nie udało się zapisać ustawień")
        XCTAssertEqual(status.advice, "Uruchom Maca ponownie.")
        XCTAssertEqual(try Data(contentsOf: disk.plistURL), beforeBytes, "still never writes to the plist directly")
    }

    func testLateWriteAfterSingleRetryAtTwentySecondsAvoidsAlarm() async throws {
        disk.defaults.set("sonnet", forKey: "model")
        try disk.flushToDisk()
        let monitor = makeMonitor()
        await clock.advance(by: 15)

        disk.trackedDefaults.set("opus", forKey: "model")

        await clock.advance(by: 15)
        XCTAssertEqual(monitor.phase, .waitingRetry)
        XCTAssertNil(status.issue)
        XCTAssertEqual(disk.setCalls, ["model"])

        await clock.advance(by: 5)
        try disk.flushToDisk()

        await clock.advance(by: 10)
        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertNil(status.issue)
        XCTAssertEqual(clock.activeTimerCount, 0)
    }

    /// In `.failed`, monitor polls `stat` every 5 s (zero content reads when unchanged!),
    /// still retries writes every 60 s, and clears immediately within <= 5 s once the disk file matches.
    func testFailurePollsStatEveryFiveSecondsRetriesEveryMinuteAndClearsPromptly() async throws {
        disk.defaults.set("sonnet", forKey: "model")
        try disk.flushToDisk()
        let monitor = makeMonitor()
        await clock.advance(by: 15)

        disk.trackedDefaults.set("opus", forKey: "model")
        await clock.advance(by: 30)
        XCTAssertEqual(status.issue, .saveFailed)
        XCTAssertEqual(disk.setCalls, ["model"])

        // Advance 25 s with unchanged file: 5 stat polls, ZERO plist content reads, ZERO extra retries.
        disk.resetFileReadCount()
        await clock.advance(by: 25)
        XCTAssertEqual(disk.fileReadCount, 0, "must not parse file content when stat stamp didn't change")
        XCTAssertEqual(disk.setCalls, ["model"], "no API retry before 60 s")

        // Advance remaining 35 s to hit 60 s -> minute API retry runs!
        await clock.advance(by: 35)
        XCTAssertEqual(disk.setCalls, ["model", "model"], "minute retry runs at 60 s")
        XCTAssertEqual(status.issue, .saveFailed)

        // Another change while failed: keeps error visible, retries failed keys once (throttled for).
        await clock.advance(by: 6)
        disk.trackedDefaults.set("high", forKey: "effort")
        XCTAssertEqual(status.issue, .saveFailed)
        let retriesAfterChange = disk.setCalls.count
        XCTAssertGreaterThan(retriesAfterChange, 2)

        // Partial flush (only effort matches, model still old): error stays!
        try disk.writeDiskValues(["model": "sonnet", "effort": "high"])
        await clock.advance(by: 5)
        XCTAssertEqual(status.issue, .saveFailed, "stays failed until ALL intended keys match")
        XCTAssertEqual(monitor.pendingKeysForTesting, ["model"])

        // Full flush -> clears within 5 s (NOT waiting 60 s!), zero timers at rest.
        try disk.flushToDisk()
        await clock.advance(by: 5)
        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertNil(status.issue)
        XCTAssertEqual(clock.activeTimerCount, 0)
    }

    /// Rapid changes (e.g. dragging a slider) while in `.failed` do not spam synchronous retries.
    func testRapidChangesDuringFailureThrottleRetries() async throws {
        disk.defaults.set("sonnet", forKey: "model")
        try disk.flushToDisk()
        let monitor = makeMonitor()
        await clock.advance(by: 15)

        disk.trackedDefaults.set("opus", forKey: "model")
        await clock.advance(by: 30)
        XCTAssertEqual(status.issue, .saveFailed)
        let baselineRetries = disk.setCalls.count

        // 20 rapid slider steps within 1 second -> at most 1 retry burst (not 20).
        await clock.advance(by: 6)
        for step in 1...20 {
            disk.trackedDefaults.set(0.4 + Double(step) * 0.05, forKey: "voiceCommitPause")
        }
        XCTAssertEqual(disk.setCalls.count - baselineRetries, 2, "only 1 throttled retry for the 2 pending keys")
        XCTAssertEqual(monitor.phase, .failed)
    }

    func testSeriesOfChangesWaitsFifteenSecondsFromLastChange() async throws {
        disk.defaults.set("sonnet", forKey: "model")
        disk.defaults.set("low", forKey: "effort")
        try disk.flushToDisk()
        let monitor = makeMonitor()
        await clock.advance(by: 15)

        disk.trackedDefaults.set("opus", forKey: "model")
        await clock.advance(by: 5)
        disk.trackedDefaults.set("high", forKey: "effort")
        await clock.advance(by: 7)
        disk.trackedDefaults.set("haiku", forKey: "model")

        // 14 s after last change: still no retry.
        await clock.advance(by: 14)
        XCTAssertEqual(disk.setCalls, [])
        XCTAssertNil(status.issue)

        // 15 s after last change: checks both keys once and retries both.
        await clock.advance(by: 1)
        XCTAssertEqual(Set(disk.setCalls), ["effort", "model"])
        XCTAssertEqual(monitor.phase, .waitingRetry)
    }

    func testUncontrolledKeysScheduleNoTimersAndRaiseNoAlarm() async throws {
        let monitor = makeMonitor()
        await clock.advance(by: 15)
        XCTAssertEqual(clock.activeTimerCount, 0)

        disk.trackedDefaults.set("0 0 100 100", forKey: "NSWindow Frame GlideSettingsWindow")
        disk.trackedDefaults.set(Date(), forKey: "updateSnoozedUntil")
        disk.trackedDefaults.set(true, forKey: "perfLogEnabled")

        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertFalse(monitor.hasScheduledTimerForTesting)
        XCTAssertEqual(clock.activeTimerCount, 0)
        XCTAssertNil(status.issue)
    }

    /// Numbers (Double, Float, Int), Bool, Data, empty collections, unicode strings and nested
    /// dictionaries round-trip through `.plist` without false alarms.
    func testNumbersDataAndNestedDictionariesRoundTripThroughPlistWithoutFalseAlarm() async throws {
        let monitor = makeMonitor()
        await clock.advance(by: 15)

        disk.trackedDefaults.set(0.7000000000000001, forKey: "voiceCommitPause")
        disk.trackedDefaults.set(Float(0.1), forKey: "screenshotWidth")
        disk.trackedDefaults.set(Int(80), forKey: "maxStepsPerTask")
        disk.trackedDefaults.set(true, forKey: "instantCommands")
        disk.trackedDefaults.set(Data([1, 2, 3]), forKey: "appearanceStyle")
        disk.trackedDefaults.set(["zażółć": "e\u{301}", "b": "c"], forKey: "providerBaseURLs")
        disk.trackedDefaults.set([String](), forKey: "disabledBuiltinCommands")
        disk.trackedDefaults.set(["a": Data([9, 8, 7])], forKey: APIKeyStore.legacyBindingsKey)
        disk.trackedDefaults.set([String: String](), forKey: "providerImageModes")
        disk.trackedDefaults.set("e\u{301}\u{0}x", forKey: "customInstructions")

        XCTAssertEqual(monitor.pendingKeysForTesting.count, 10)
        try disk.flushToDisk()
        await clock.advance(by: 15)

        XCTAssertEqual(monitor.pendingKeysForTesting, [], "all plist types must match disk without false alarm")
        XCTAssertEqual(disk.setCalls, [], "zero retries")
        XCTAssertNil(status.issue)
        XCTAssertEqual(clock.activeTimerCount, 0)
    }

    /// A fresh change arriving near the end of an update wait NEVER triggers `.saveFailed`,
    /// never triggers the quit prompt, and confirms promptly once written.
    func testFreshChangeNearEndOfUpdateWaitDoesNotTriggerFalseFailure() async throws {
        disk.defaults.set("sonnet", forKey: "model")
        disk.defaults.set("low", forKey: "effort")
        try disk.flushToDisk()
        let monitor = makeMonitor()
        await clock.advance(by: 15)

        disk.trackedDefaults.set("opus", forKey: "model")
        let waitTask = Task { await monitor.waitForPendingSave() }
        await clock.settle()

        await clock.advance(by: 9)
        try disk.writeDiskValues(["model": "sonnet", "effort": "low"])
        await clock.advance(by: 5)

        // 14th second: fresh change to `effort`, while `model` lands on disk.
        disk.trackedDefaults.set("high", forKey: "effort")
        try disk.writeDiskValues(["model": "opus", "effort": "low"])

        // 1.5 s after fresh change: NO false alarm, quit does NOT prompt!
        await clock.advance(by: 1.5)
        XCTAssertNil(status.issue, "fresh change must not be declared failed")
        XCTAssertFalse(status.blocksUserQuit)

        // Disk flushes `effort` -> wait succeeds within 0.5 s!
        try disk.flushToDisk()
        await clock.advance(by: 0.5)
        let result = await waitTask.value
        XCTAssertEqual(result, .saved)
        XCTAssertNil(status.issue)
        XCTAssertEqual(clock.activeTimerCount, 0)

        // And if a fresh change does NOT flush within 15 s: returns `.stillSaving` without forcing `.failed`!
        disk.trackedDefaults.set("haiku", forKey: "model")
        let slowWait = Task { await monitor.waitForPendingSave() }
        await clock.settle()
        await clock.advance(by: 15)
        let slowResult = await slowWait.value
        XCTAssertEqual(slowResult, .stillSaving, "15 s timeout on first wait is stillSaving, not failure")
        XCTAssertNil(status.issue, "still in normal 30 s grace window (retry just happened at 15 s)")
    }

    // MARK: Six privacy tightenings, order (marker BEFORE setting), kill scenarios, conscious change back, failed & damaged markers

    func testMarkerIsWrittenBeforeSettingForAllSixPrivacyTightenings() throws {
        disk.defaults.set(true, forKey: "astraClipConsent")
        disk.defaults.set("granted", forKey: "appleSpeechConsent")
        disk.defaults.set("always", forKey: "screenshotPolicy")
        disk.defaults.set(["codex": "always"], forKey: "providerImageModes")
        disk.defaults.set(true, forKey: "modelInterpretsCommands")
        disk.defaults.set(false, forKey: "confirmEveryChange")
        disk.defaults.set(false, forKey: "localPushToTalk")
        disk.defaults.set("parakeetV3", forKey: "voiceAccuracy")

        var events: [String] = []
        let markerStore = PrivacyMarkerStore(
            folder: disk.folder,
            now: { Date(timeIntervalSince1970: 1_800_000_000) },
            writeAtomically: { data, url in
                events.append("marker")
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                return (try? data.write(to: url, options: .atomic)) != nil
            }
        )

        final class SpyDefaults: UserDefaults {
            let backing: InMemoryDefaults
            let onSet: (String) -> Void
            init(backing: InMemoryDefaults, onSet: @escaping (String) -> Void) {
                self.backing = backing
                self.onSet = onSet
                super.init(suiteName: nil)!
            }
            override func object(forKey defaultName: String) -> Any? { backing.object(forKey: defaultName) }
            override func string(forKey defaultName: String) -> String? { backing.string(forKey: defaultName) }
            override func bool(forKey defaultName: String) -> Bool { backing.bool(forKey: defaultName) }
            override func integer(forKey defaultName: String) -> Int { backing.integer(forKey: defaultName) }
            override func double(forKey defaultName: String) -> Double { backing.double(forKey: defaultName) }
            override func data(forKey defaultName: String) -> Data? { backing.data(forKey: defaultName) }
            override func stringArray(forKey defaultName: String) -> [String]? { backing.stringArray(forKey: defaultName) }
            override func dictionary(forKey defaultName: String) -> [String: Any]? { backing.dictionary(forKey: defaultName) }
            override func set(_ value: Any?, forKey defaultName: String) {
                onSet(defaultName)
                backing.set(value, forKey: defaultName)
            }
            override func set(_ value: Bool, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
        }

        let spyDefaults = SpyDefaults(backing: disk.defaults) { key in events.append("setting:\(key)") }
        let monitor = makeMonitor(markerStore: markerStore)
        let settings = AppSettings(defaults: spyDefaults, preferredLanguages: ["pl-PL"])
        settings.privacyMarkerHandler = monitor

        let checks: [(String, () -> Void, String)] = [
            ("astra", { settings.astraClipConsent = false }, "setting:astraClipConsent"),
            ("appleSpeech", { settings.setAppleSpeechConsent(.denied) }, "setting:appleSpeechConsent"),
            ("screenshots", { settings.screenshotPolicy = .never }, "setting:screenshotPolicy"),
            ("providerScreenshots", { settings.setImageMode(.never, for: .codex) }, "setting:providerImageModes"),
            ("interpret", { settings.modelInterpretsCommands = false }, "setting:modelInterpretsCommands"),
            ("confirmEveryChange", { settings.confirmEveryChange = true }, "setting:confirmEveryChange"),
            ("localSpeech", { settings.localPushToTalk = true }, "setting:localPushToTalk"),
            ("localSpeechEngine", { settings.voiceAccuracy = .best }, "setting:voiceAccuracy"),
        ]

        for (name, action, expectedSettingEvent) in checks {
            events.removeAll()
            action()
            XCTAssertGreaterThanOrEqual(events.count, 2, name)
            XCTAssertEqual(events.first, "marker", "\(name): marker MUST be written BEFORE setting")
            XCTAssertTrue(events.dropFirst().contains(expectedSettingEvent), "\(name): expected \(expectedSettingEvent) in \(events)")
        }

        let rawJSON = try String(contentsOf: markerStore.url, encoding: .utf8)
        XCTAssertTrue(rawJSON.contains("\"setting\""))
        XCTAssertTrue(rawJSON.contains("\"date\""))
        XCTAssertTrue(rawJSON.contains("\"provider\":\"codex\""))
        XCTAssertTrue(rawJSON.contains("\"engine\":\"best\""))
        XCTAssertFalse(rawJSON.contains("customInstructions"))
    }

    /// The marker of "without Apple" already answers reads of the engine. Asked first, the setting would look saved and
    /// reach macOS only with the retry 15 s later, and an update would wait for it.
    func testLocalSpeechSavesItsEngineAtOnce() throws {
        let monitor = makeMonitor()
        let settings = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        settings.privacyMarkerHandler = monitor
        XCTAssertNil(disk.values(of: disk.domain)["voiceAccuracy"], "never chosen")

        settings.localPushToTalk = true

        XCTAssertNotEqual(settings.voiceAccuracy, .appleOnly)
        XCTAssertEqual(disk.values(of: disk.domain)["voiceAccuracy"] as? String, settings.voiceAccuracy.rawValue)
    }

    func testSixPrivacyTighteningsSurviveKillRightAfterMarkerKillRightAfterSettingAndOldPlist() async throws {
        struct Scenario {
            let name: String
            let seedMild: (InMemoryDefaults) -> Void
            let tightening: PrivacyTightening
            let applyToSettings: (AppSettings) -> Void
            let assertStrict: (AppSettings, String) -> Void
        }

        let scenarios: [Scenario] = [
            Scenario(
                name: "astraClipConsent",
                seedMild: { $0.set(true, forKey: "astraClipConsent") },
                tightening: .astraClipConsent,
                applyToSettings: { $0.astraClipConsent = false },
                assertStrict: { XCTAssertFalse($0.astraClipConsent, $1) }
            ),
            Scenario(
                name: "appleSpeechConsent",
                seedMild: { $0.set("granted", forKey: "appleSpeechConsent") },
                tightening: .appleSpeechConsent,
                applyToSettings: { $0.setAppleSpeechConsent(.denied) },
                assertStrict: { XCTAssertEqual($0.appleSpeechConsent, .denied, $1) }
            ),
            Scenario(
                name: "screenshotPolicy",
                seedMild: { $0.set("always", forKey: "screenshotPolicy") },
                tightening: .screenshotPolicy,
                applyToSettings: { $0.screenshotPolicy = .never },
                assertStrict: { XCTAssertEqual($0.screenshotPolicy, .never, $1) }
            ),
            Scenario(
                name: "providerScreenshots",
                seedMild: { $0.set(["openai": "always"], forKey: "providerImageModes") },
                tightening: .providerScreenshots(provider: "openai"),
                applyToSettings: { $0.setImageMode(.never, for: .openai) },
                assertStrict: { XCTAssertEqual($0.imageMode(for: .openai), .never, $1) }
            ),
            Scenario(
                name: "modelInterpretsCommands",
                seedMild: { $0.set(true, forKey: "modelInterpretsCommands") },
                tightening: .modelInterpretsCommands,
                applyToSettings: { $0.modelInterpretsCommands = false },
                assertStrict: { XCTAssertFalse($0.modelInterpretsCommands, $1) }
            ),
            Scenario(
                name: "confirmEveryChange",
                seedMild: { $0.set(false, forKey: "confirmEveryChange") },
                tightening: .confirmEveryChange,
                applyToSettings: { $0.confirmEveryChange = true },
                assertStrict: { XCTAssertTrue($0.confirmEveryChange, $1) }
            ),
            Scenario(
                name: "localSpeechWithEngine",
                seedMild: {
                    $0.set(false, forKey: "localPushToTalk")
                    $0.set("appleOnly", forKey: "voiceAccuracy")
                },
                tightening: .localSpeech(engine: VoiceAccuracy.best.rawValue),
                applyToSettings: {
                    $0.voiceAccuracy = .best
                    $0.localPushToTalk = true
                },
                assertStrict: {
                    XCTAssertTrue($0.localPushToTalk && $0.localPushToTalkWasChosen, $1)
                    XCTAssertEqual($0.voiceAccuracy, .best, $1)
                }
            ),
        ]

        for scenario in scenarios {
            // 1. Killed right after marker (before setting was written at all).
            do {
                let d = try FakeSettingsDisk()
                defer { d.cleanup() }
                scenario.seedMild(d.defaults)
                try d.flushToDisk()
                let markerStore = PrivacyMarkerStore(folder: d.folder)
                XCTAssertTrue(markerStore.record(scenario.tightening), scenario.name)

                let result = PrivacyMarkers.applyAtLaunch(store: d, domain: d.domain, fileURL: d.plistURL, markerStore: markerStore)
                XCTAssertFalse(result.expectedOnDisk.isEmpty, scenario.name)
                let relaunched = AppSettings(defaults: d.defaults, preferredLanguages: ["pl-PL"])
                scenario.assertStrict(relaunched, "\(scenario.name) kill right after marker")
            }

            // 2. Killed right after setting (in memory, before macOS wrote plist).
            do {
                let d = try FakeSettingsDisk()
                defer { d.cleanup() }
                scenario.seedMild(d.defaults)
                try d.flushToDisk()
                let markerStore = PrivacyMarkerStore(folder: d.folder)
                let monitor = makeMonitor(disk: d, clock: FakeSettingsSaveClock(), status: SettingsSaveStatus(), markerStore: markerStore)
                let settings = AppSettings(defaults: d.trackedDefaults, preferredLanguages: ["pl-PL"])
                settings.privacyMarkerHandler = monitor
                scenario.applyToSettings(settings)
                let oldDisk = try XCTUnwrap(SettingsFile.read(d.plistURL).values)
                d.defaults.setPersistentDomain(oldDisk, forName: d.domain)

                _ = PrivacyMarkers.applyAtLaunch(store: d, domain: d.domain, fileURL: d.plistURL, markerStore: markerStore)
                let relaunched = AppSettings(defaults: d.defaults, preferredLanguages: ["pl-PL"])
                scenario.assertStrict(relaunched, "\(scenario.name) kill right after setting")
            }

            // 3. Relaunched with old plist AND marker disappears once confirmed on disk.
            do {
                let d = try FakeSettingsDisk()
                defer { d.cleanup() }
                scenario.seedMild(d.defaults)
                try d.flushToDisk()
                let markerStore = PrivacyMarkerStore(folder: d.folder)
                XCTAssertTrue(markerStore.record(scenario.tightening), scenario.name)

                let launch = PrivacyMarkers.applyAtLaunch(store: d, domain: d.domain, fileURL: d.plistURL, markerStore: markerStore)
                let relaunched = AppSettings(defaults: d.defaults, preferredLanguages: ["pl-PL"])
                scenario.assertStrict(relaunched, "\(scenario.name) old plist launch")
                XCTAssertTrue(FileManager.default.fileExists(atPath: markerStore.url.path), "\(scenario.name) marker stays until disk confirms")

                try d.flushToDisk()
                let c = FakeSettingsSaveClock()
                let monitor = makeMonitor(disk: d, clock: c, status: SettingsSaveStatus(), markerStore: markerStore, launchResult: launch)
                await c.advance(by: 15)
                XCTAssertEqual(monitor.phase, .idle)
                XCTAssertFalse(FileManager.default.fileExists(atPath: markerStore.url.path), "\(scenario.name) marker cleared after disk confirmation")
            }
        }
    }

    // MARK: The apps without screenshots, one marker each

    private static let messages = "com.apple.mobilesms", notes = "com.apple.notes", screenshotApps = "appsWithoutScreenshots"

    /// Hyperglide starts on `d`, as at a launch: markers first, then the settings, then the monitor.
    private func launch(_ d: FakeSettingsDisk, _ markers: PrivacyMarkerStore, clock: FakeSettingsSaveClock? = nil) -> (settings: AppSettings, monitor: SettingsSaveMonitor) {
        let result = PrivacyMarkers.applyAtLaunch(store: d, domain: d.domain, fileURL: d.plistURL, markerStore: markers)
        d.trackedDefaults.setPrivacyOverlays(result.activeMarkers)
        let settings = AppSettings(defaults: d.trackedDefaults, preferredLanguages: ["pl-PL"])
        let monitor = makeMonitor(disk: d, clock: clock ?? FakeSettingsSaveClock(), status: SettingsSaveStatus(), markerStore: markers, launchResult: result)
        settings.privacyMarkerHandler = monitor
        return (settings, monitor)
    }

    /// Hyperglide or the Mac goes down before macOS wrote anything: what is on disk is all there is.
    private func crash(_ d: FakeSettingsDisk, _ monitor: SettingsSaveMonitor) throws {
        monitor.stop()
        d.defaults.setPersistentDomain(try XCTUnwrap(SettingsFile.read(d.plistURL).values), forName: d.domain)
    }

    func testAnAppWithoutScreenshotsSurvivesACrashAndItsMarkerGoesOnceItIsOnDisk() async throws {
        disk.defaults.set([Self.notes: "Notatki"], forKey: Self.screenshotApps)
        try disk.flushToDisk()
        var wasFirst = true
        let markers = PrivacyMarkerStore(folder: disk.folder, writeAtomically: { [disk] data, url in
            let saved = disk!.defaults.dictionary(forKey: "appsWithoutScreenshots") ?? [:]
            if saved["com.apple.mobilesms"] != nil { wasFirst = false }
            return PrivacyMarkerStore.writeVerified(data, to: url)
        })
        var (settings, monitor) = launch(disk, markers)
        settings.appsWithoutScreenshots.set(true, "com.apple.MobileSMS", name: "Wiadomości")
        XCTAssertTrue(FileManager.default.fileExists(atPath: markers.url.path))
        XCTAssertTrue(wasFirst, "the marker is written before the setting")
        XCTAssertEqual(disk.defaults.dictionary(forKey: Self.screenshotApps) as? [String: String], [Self.notes: "Notatki", Self.messages: "Wiadomości"])

        try crash(disk, monitor)
        let later = FakeSettingsSaveClock()
        (settings, monitor) = launch(disk, markers, clock: later)
        XCTAssertEqual(settings.appsWithoutScreenshots.names.keys.sorted(), [Self.messages, Self.notes], "nothing else was lost either")
        XCTAssertEqual(settings.appsWithoutScreenshots.names[Self.notes], "Notatki")
        XCTAssertFalse(settings.appsWithoutScreenshots.isUnreadable)

        try disk.flushToDisk()
        await later.advance(by: 15)
        XCTAssertEqual(markers.load(), .missing)
        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertFalse(logs.contains { $0.contains(Self.messages) || $0.contains("Wiadomo") }, "\(logs)")
    }

    /// Going back while macOS hasn't written the switch yet: build 42 doesn't know the marker and takes the whole file for damaged.
    /// Once the setting is on disk there is no marker, and 42 reads what it always did.
    func testBuild42CannotReadTheMarkerOfAnAppWithoutScreenshots() async throws {
        try disk.flushToDisk()
        let markers = PrivacyMarkerStore(folder: disk.folder), clock = FakeSettingsSaveClock()
        XCTAssertTrue(markers.record(.screenshotPolicy))
        XCTAssertEqual(Build42Markers.isDamaged(markers.url), false, "a marker of its own")
        markers.removeFile()
        // Something that can't be read stands there: for 42, as for this build, that isn't the same as no file.
        try FileManager.default.createDirectory(at: markers.url, withIntermediateDirectories: false)
        XCTAssertEqual(Build42Markers.isDamaged(markers.url), true)
        XCTAssertEqual(markers.load(), .damaged)
        try FileManager.default.removeItem(at: markers.url)
        XCTAssertNil(Build42Markers.isDamaged(markers.url))
        let (settings, monitor) = launch(disk, markers, clock: clock)
        settings.appsWithoutScreenshots.set(true, Self.messages, name: "Wiadomości")
        XCTAssertEqual(Build42Markers.isDamaged(markers.url), true)
        try disk.flushToDisk()
        await clock.advance(by: 15)
        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertNil(Build42Markers.isDamaged(markers.url), "nothing is left for 42 to stumble over")
        XCTAssertEqual(SettingsFile.read(disk.plistURL).values?[Self.screenshotApps] as? [String: String], [Self.messages: "Wiadomości"])
    }

    /// The file, macOS and the marker may each know something else. Whatever one of them protects is protected, also when macOS takes no writes.
    func testProtectionAtLaunchIsTheSumOfWhatIsKnown() async throws {
        for known in 0..<8 {
            for refuses in [false, true] {
                let d = try FakeSettingsDisk()
                defer { d.cleanup() }
                let name = "\(known), refuses \(refuses)"
                var expected: [String] = []
                if known & 1 != 0 { expected.append("com.apple.mail") }
                try d.writeDiskValues(["model": "sonnet", Self.screenshotApps: known & 1 != 0 ? ["com.apple.mail": "Mail"] : [:]])
                if known & 2 != 0 { expected.append(Self.notes) }
                d.defaults.setPersistentDomain(["model": "sonnet", Self.screenshotApps: known & 2 != 0 ? [Self.notes: "Notatki"] : [:]], forName: d.domain)
                let markers = PrivacyMarkerStore(folder: d.folder)
                if known & 4 != 0 {
                    expected.append(Self.messages)
                    XCTAssertTrue(markers.record(.appWithoutScreenshots(id: Self.messages)))
                }
                d.refusesMemoryWrites = refuses
                let (settings, monitor) = launch(d, markers)
                XCTAssertEqual(settings.appsWithoutScreenshots.names.keys.sorted(), expected.sorted(), name)
                XCTAssertFalse(settings.appsWithoutScreenshots.isUnreadable, name)
                XCTAssertEqual(settings.model, "sonnet")
                monitor.stop()
            }
        }
        // The same for a list the file says can't be read.
        try disk.writeDiskValues([Self.screenshotApps: ["": ""]])
        disk.defaults.setPersistentDomain([Self.screenshotApps: [Self.notes: "Notatki"]], forName: disk.domain)
        let (settings, monitor) = launch(disk, PrivacyMarkerStore(folder: disk.folder))
        XCTAssertTrue(settings.appsWithoutScreenshots.isUnreadable)
        XCTAssertTrue(settings.appsWithoutScreenshots.contains(Self.notes))
        monitor.stop()
    }

    /// Only the file has the app. macOS returns an older list, takes no writes, and at last puts that list into the file.
    func testAMarkerStaysUntilMacOSReturnsTheAppToo() async throws {
        for hasMarker in [true, false] {
            let d = try FakeSettingsDisk()
            defer { d.cleanup() }
            try d.writeDiskValues([Self.screenshotApps: [Self.messages: "Wiadomości"]])
            d.defaults.setPersistentDomain([Self.screenshotApps: [String: String]()], forName: d.domain)
            let markers = PrivacyMarkerStore(folder: d.folder)
            if hasMarker { XCTAssertTrue(markers.record(.appWithoutScreenshots(id: Self.messages))) }
            d.refusesMemoryWrites = true
            var later = FakeSettingsSaveClock()
            var (settings, monitor) = launch(d, markers, clock: later)
            XCTAssertTrue(settings.appsWithoutScreenshots.contains(Self.messages))
            await later.advance(by: 60)
            XCTAssertNotEqual(markers.load(), .missing, "the file has it, macOS doesn't: \(hasMarker)")
            monitor.stop()

            try d.flushToDisk()
            later = FakeSettingsSaveClock()
            (settings, monitor) = launch(d, markers, clock: later)
            XCTAssertTrue(settings.appsWithoutScreenshots.contains(Self.messages), "\(hasMarker)")
            monitor.stop()

            d.refusesMemoryWrites = false
            later = FakeSettingsSaveClock()
            (settings, monitor) = launch(d, markers, clock: later)
            try d.flushToDisk()
            await later.advance(by: 15)
            XCTAssertTrue(settings.appsWithoutScreenshots.contains(Self.messages))
            XCTAssertEqual(markers.load(), .missing, "both have it")
            XCTAssertEqual(monitor.phase, .idle)
            monitor.stop()
        }
    }

    func testAnAppTurnedOffAgainDoesNotComeBack() throws {
        disk.defaults.set([Self.notes: "Notatki"], forKey: Self.screenshotApps)
        try disk.flushToDisk()
        let markers = PrivacyMarkerStore(folder: disk.folder)
        var (settings, monitor) = launch(disk, markers)
        for id in [Self.messages, "com.apple.mail"] { settings.appsWithoutScreenshots.set(true, id, name: id) }
        settings.appsWithoutScreenshots.set(false, Self.messages, name: "")
        try crash(disk, monitor)
        (settings, monitor) = launch(disk, markers)
        XCTAssertEqual(settings.appsWithoutScreenshots.names.keys.sorted(), ["com.apple.mail", Self.notes], "only the one that is still on")
        settings.appsWithoutScreenshots.set(false, "com.apple.mail", name: "")
        XCTAssertEqual(markers.load(), .missing)
        try crash(disk, monitor)
        XCTAssertEqual(launch(disk, markers).settings.appsWithoutScreenshots.names, [Self.notes: "Notatki"])
    }

    func testAnAppWithoutScreenshotsSurvivesWhenMacOSTakesNoWrites() throws {
        disk.defaults.set(["com.apple.mail": "Mail"], forKey: Self.screenshotApps)
        try disk.flushToDisk()
        let markers = PrivacyMarkerStore(folder: disk.folder)
        disk.refusesMemoryWrites = true
        var (settings, monitor) = launch(disk, markers)
        settings.appsWithoutScreenshots.set(true, Self.messages, name: "Wiadomości")
        for _ in 0..<3 {
            monitor.stop()
            (settings, monitor) = launch(disk, markers)
            XCTAssertEqual(settings.appsWithoutScreenshots.names.keys.sorted(), ["com.apple.mail", Self.messages])
            XCTAssertEqual((disk.trackedDefaults.dictionaryRepresentation()[Self.screenshotApps] as? [String: String])?.keys.sorted(), ["com.apple.mail", Self.messages])
        }
    }

    /// Which apps the damaged file named is unknown, so there are no pictures until the user confirms the list. Those that were saved stay on it.
    func testADamagedMarkerFileStopsPicturesAndKeepsTheSavedApps() async throws {
        for payload in ["{\"entries\":[{\"setting\":\"appsWithoutScreenshots\",\"app\":\"  \",\"date\":\"2026-12-28T10:00:00Z\"}]}",
                        "{\"entries\":[{\"setting\":\"appsWithoutScreenshots\",\"app\":\"com.apple mail\",\"date\":\"2026-12-28T10:00:00Z\"}]}",
                        "{not json", "{\"entries\":[{\"setting\":\"appsWithoutScreenshots\",\"date\":\"2026-12-28T10:00:00Z\"}]}",
                        "{\"entries\":[{\"setting\":\"screenshotPolicy\",\"app\":\"com.apple.mail\",\"date\":\"2026-12-28T10:00:00Z\"}]}"] {
            let d = try FakeSettingsDisk()
            defer { d.cleanup() }
            d.defaults.set([Self.notes: "Notatki"], forKey: Self.screenshotApps)
            try d.flushToDisk()
            let markers = PrivacyMarkerStore(folder: d.folder)
            try Data(payload.utf8).write(to: markers.url)
            let later = FakeSettingsSaveClock()
            var (settings, monitor) = launch(d, markers, clock: later)
            XCTAssertTrue(settings.appsWithoutScreenshots.isUnreadable, payload)
            XCTAssertEqual(settings.appsWithoutScreenshots.names, [Self.notes: "Notatki"], payload)
            try d.flushToDisk()
            await later.advance(by: 15)
            XCTAssertFalse(FileManager.default.fileExists(atPath: markers.url.path), payload)

            settings.appsWithoutScreenshots.set(true, Self.messages, name: "Wiadomości")
            settings.appsWithoutScreenshots.confirm()
            try d.flushToDisk()
            try crash(d, monitor)
            (settings, monitor) = launch(d, markers)
            XCTAssertFalse(settings.appsWithoutScreenshots.isUnreadable, "the user's word stays")
            XCTAssertEqual(settings.appsWithoutScreenshots.names.keys.sorted(), [Self.messages, Self.notes])
            monitor.stop()
        }
    }

    /// A marker adds its app and never makes a list that can't be read look whole.
    func testAMarkerDoesNotRepairAnUnreadableList() throws {
        disk.defaults.set(5, forKey: Self.screenshotApps)
        try disk.flushToDisk()
        let markers = PrivacyMarkerStore(folder: disk.folder)
        var (settings, monitor) = launch(disk, markers)
        settings.appsWithoutScreenshots.set(true, Self.messages, name: "Wiadomości")
        try crash(disk, monitor)
        (settings, monitor) = launch(disk, markers)
        XCTAssertTrue(settings.appsWithoutScreenshots.isUnreadable)
        XCTAssertTrue(settings.appsWithoutScreenshots.contains(Self.messages))
        settings.appsWithoutScreenshots.confirm()
        try crash(disk, monitor)
        XCTAssertTrue(launch(disk, markers).settings.appsWithoutScreenshots.contains(Self.messages), "confirming takes no app off")
    }

    func testARetryNeverTakesAnAppOffTheList() async throws {
        for (name, saved, change, isRetried) in [
            ("off", [Self.notes: "Notatki", Self.messages: "Wiadomości"], { $0.appsWithoutScreenshots.set(false, Self.messages, name: "") }, false),
            ("on", [Self.notes: "Notatki"], { $0.appsWithoutScreenshots.set(true, Self.messages, name: "Wiadomości") }, true),
            ("confirmed", ["": "", Self.notes: "Notatki"], { $0.appsWithoutScreenshots.confirm() }, false),
        ] as [(String, [String: String], (AppSettings) -> Void, Bool)] {
            let d = try FakeSettingsDisk()
            defer { d.cleanup() }
            d.defaults.set(saved, forKey: Self.screenshotApps)
            try d.flushToDisk()
            let later = FakeSettingsSaveClock()
            let (settings, monitor) = launch(d, PrivacyMarkerStore(folder: d.folder), clock: later)
            await later.advance(by: 15)
            change(settings)
            await later.advance(by: 100) // macOS never writes the file.
            XCTAssertEqual(d.setCalls.contains(Self.screenshotApps), isRetried, name)
            XCTAssertEqual(monitor.phase, .failed, name)
            monitor.stop()
        }
    }

    func testConsciousChangeBackClearsMarkerForAllSix() throws {
        disk.defaults.set(true, forKey: "astraClipConsent")
        disk.defaults.set("granted", forKey: "appleSpeechConsent")
        disk.defaults.set("auto", forKey: "screenshotPolicy")
        disk.defaults.set(["codex": "always"], forKey: "providerImageModes")
        disk.defaults.set(true, forKey: "modelInterpretsCommands")
        disk.defaults.set(false, forKey: "confirmEveryChange")
        disk.defaults.set(false, forKey: "localPushToTalk")
        disk.defaults.set("parakeetV3", forKey: "voiceAccuracy")
        try disk.flushToDisk()

        let markerStore = PrivacyMarkerStore(folder: disk.folder)
        let monitor = makeMonitor(markerStore: markerStore)
        let settings = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        settings.privacyMarkerHandler = monitor

        settings.astraClipConsent = false
        settings.setAppleSpeechConsent(.denied)
        settings.screenshotPolicy = .never
        settings.setImageMode(.never, for: .codex)
        settings.modelInterpretsCommands = false
        settings.confirmEveryChange = true
        settings.localPushToTalk = true
        guard case let .readable(entries) = markerStore.load() else { return XCTFail("expected readable markers") }
        XCTAssertEqual(entries.count, 7)

        settings.astraClipConsent = true
        settings.setAppleSpeechConsent(.granted)
        settings.screenshotPolicy = .auto
        settings.setImageMode(.automatic, for: .codex)
        settings.modelInterpretsCommands = true
        settings.confirmEveryChange = false
        settings.localPushToTalk = false

        XCTAssertEqual(markerStore.load(), .missing, "all markers removed after conscious relaxation")
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerStore.url.path))
    }

    /// Switching from Apple Speech to a local engine WITHOUT touching the "bez Apple"
    /// toggle (`localPushToTalkWasChosen == false`) is NOT treated as a privacy tightening.
    func testSwitchingFromAppleToLocalModelWithoutTogglingLocalPTTIsNotTightening() throws {
        disk.defaults.set("appleOnly", forKey: "voiceAccuracy")
        disk.defaults.set("granted", forKey: "appleSpeechConsent")
        try disk.flushToDisk()

        let markerStore = PrivacyMarkerStore(folder: disk.folder)
        let monitor = makeMonitor(markerStore: markerStore)
        let settings = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        settings.privacyMarkerHandler = monitor
        XCTAssertFalse(settings.localPushToTalkWasChosen)

        settings.voiceAccuracy = .best
        XCTAssertEqual(markerStore.load(), .missing, "must not write a marker when localPushToTalk was not chosen")
    }

    func testFailedMarkerWriteReportsImmediatelyWhileSettingStillWorks() async throws {
        disk.defaults.set(true, forKey: "astraClipConsent")
        try disk.flushToDisk()

        let failingMarkers = PrivacyMarkerStore(folder: disk.folder, writeAtomically: { _, _ in false })
        let monitor = makeMonitor(markerStore: failingMarkers)
        let settings = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        settings.privacyMarkerHandler = monitor

        settings.astraClipConsent = false

        XCTAssertFalse(settings.astraClipConsent)
        XCTAssertEqual(status.issue, .markerSaveFailed)
        XCTAssertEqual(status.title, "Nie udało się tego zapisać na stałe")
        XCTAssertEqual(status.advice, "Uruchom Maca ponownie.")
        XCTAssertTrue(status.blocksUserQuit)

        AppLocalization.shared.setSelection(.english)
        XCTAssertEqual(status.title, "Couldn't save this permanently")
        XCTAssertEqual(status.advice, "Restart your Mac.")

        try disk.flushToDisk()
        await clock.advance(by: 15)
        XCTAssertNil(status.issue)
        XCTAssertEqual(clock.activeTimerCount, 0)
    }

    /// Conscious relaxation when the marker cannot be removed reports `.markerSaveFailed`.
    func testFailedMarkerClearReportsMarkerSaveFailed() async throws {
        disk.defaults.set(true, forKey: "astraClipConsent")
        try disk.flushToDisk()

        let monitor = makeMonitor()
        let settings = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        settings.privacyMarkerHandler = monitor

        settings.astraClipConsent = false
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: disk.folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: disk.folder.path) }

        settings.astraClipConsent = true
        XCTAssertEqual(status.issue, .markerSaveFailed, "unremovable marker must report failure immediately")
    }

    /// Damaged markers file with `voiceAccuracy == .best` keeps `.best` when another setting is relaxed.
    func testDamagedMarkersPreservesBestVoiceEngineWhenRelaxingAnotherSetting() throws {
        disk.defaults.set("best", forKey: "voiceAccuracy")
        disk.defaults.set(true, forKey: "localPushToTalk")
        try disk.flushToDisk()

        let ms = PrivacyMarkerStore(folder: disk.folder)
        try Data("x".utf8).write(to: ms.url)
        let launch = PrivacyMarkers.applyAtLaunch(store: disk, domain: disk.domain, fileURL: disk.plistURL, markerStore: ms)
        let monitor = makeMonitor(markerStore: ms, launchResult: launch)
        let settings = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        settings.privacyMarkerHandler = monitor
        XCTAssertEqual(settings.voiceAccuracy, .best)

        settings.modelInterpretsCommands = true
        try disk.flushToDisk()
        monitor.stop()

        _ = PrivacyMarkers.applyAtLaunch(store: disk, domain: disk.domain, fileURL: disk.plistURL, markerStore: ms)
        let after = AppSettings(defaults: disk.defaults, preferredLanguages: ["pl-PL"])
        XCTAssertEqual(after.voiceAccuracy, .best, "must not downgrade Cohere ('best') to parakeetV3")
    }

    func testDamagedMarkerFileEnforcesAllSixStrictAndReportsInSaveStatus() async throws {
        let corruptedPayloads: [Data] = [
            Data(),
            Data("{not valid json".utf8),
            Data("{\"entries\":[{\"setting\":\"unknownKey\",\"date\":\"2026-12-23T10:00:00Z\"}]}".utf8),
            Data("{\"entries\":[{\"setting\":\"localPushToTalk\",\"engine\":\"appleOnly\",\"date\":\"2026-12-23T10:00:00Z\"}]}".utf8),
            Data("{\"entries\":[{\"setting\":\"providerImageModes\",\"provider\":\"\",\"date\":\"2026-12-23T10:00:00Z\"}]}".utf8),
        ]

        for (index, payload) in corruptedPayloads.enumerated() {
            let d = try FakeSettingsDisk()
            defer { d.cleanup() }
            d.defaults.set(true, forKey: "astraClipConsent")
            d.defaults.set("granted", forKey: "appleSpeechConsent")
            d.defaults.set("always", forKey: "screenshotPolicy")
            d.defaults.set(true, forKey: "modelInterpretsCommands")
            d.defaults.set(false, forKey: "confirmEveryChange")
            d.defaults.set(false, forKey: "localPushToTalk")
            d.defaults.set("appleOnly", forKey: "voiceAccuracy")
            try d.flushToDisk()

            let markerStore = PrivacyMarkerStore(folder: d.folder)
            try payload.write(to: markerStore.url)

            let launch = PrivacyMarkers.applyAtLaunch(store: d, domain: d.domain, fileURL: d.plistURL, markerStore: markerStore)
            XCTAssertTrue(launch.damagedMarkersFile, "case \(index)")

            let appSettings = AppSettings(defaults: d.defaults, preferredLanguages: ["pl-PL"])
            XCTAssertFalse(appSettings.astraClipConsent, "case \(index)")
            XCTAssertEqual(appSettings.appleSpeechConsent, .denied, "case \(index)")
            XCTAssertEqual(appSettings.screenshotPolicy, .never, "case \(index)")
            XCTAssertFalse(appSettings.modelInterpretsCommands, "case \(index)")
            XCTAssertTrue(appSettings.confirmEveryChange, "case \(index)")
            XCTAssertTrue(appSettings.localPushToTalk && appSettings.localPushToTalkWasChosen, "case \(index)")
            XCTAssertEqual(appSettings.voiceAccuracy, .parakeetV3, "case \(index)")

            let localStatus = SettingsSaveStatus()
            let localClock = FakeSettingsSaveClock()
            let monitor = makeMonitor(disk: d, clock: localClock, status: localStatus, markerStore: markerStore, launchResult: launch)
            XCTAssertEqual(localStatus.issue, .damagedPrivacyMarkers, "case \(index)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: markerStore.url.path), "damaged file stays until all six reach disk")

            try d.flushToDisk()
            await localClock.advance(by: 15)
            XCTAssertFalse(FileManager.default.fileExists(atPath: markerStore.url.path), "case \(index) cleaned up after disk confirmation")
            XCTAssertEqual(monitor.phase, .idle)
            XCTAssertEqual(localStatus.issue, .damagedPrivacyMarkers, "user still informed during this session")
        }
    }

    // MARK: Logs contain only key names, never values

    func testLogsContainOnlyKeyNamesAndNeverSettingValues() async throws {
        let secretInstructions = "SUPER_SECRET_INSTRUCTION_VALUE_98765"
        let secretURL = "https://private.internal.example/secret-path-4321"
        disk.defaults.set("old", forKey: "customInstructions")
        try disk.flushToDisk()

        let failingMarkers = PrivacyMarkerStore(folder: disk.folder, writeAtomically: { _, _ in false })
        let monitor = makeMonitor(markerStore: failingMarkers)
        await clock.advance(by: 15)

        disk.trackedDefaults.set(secretInstructions, forKey: "customInstructions")
        disk.trackedDefaults.set(["custom": secretURL], forKey: "providerBaseURLs")
        monitor.recordPrivacyTightening(.astraClipConsent)

        await clock.advance(by: 30)

        XCTAssertFalse(logs.isEmpty)
        let joined = logs.joined(separator: "\n")
        XCTAssertTrue(joined.contains("customInstructions"))
        XCTAssertTrue(joined.contains("providerBaseURLs"))
        XCTAssertTrue(joined.contains("astraClipConsent"))
        XCTAssertFalse(joined.contains(secretInstructions), "setting value leaked into log: \(joined)")
        XCTAssertFalse(joined.contains(secretURL), "base URL value leaked into log: \(joined)")
        XCTAssertFalse(joined.contains("secret-path"), "partial value leaked into log: \(joined)")
    }

    // MARK: Read overlay, and never retrying milder privacy

    /// All six privacy tightenings survive kill and 3 consecutive launches when macOS rejects EVERY write.
    /// Not once may a mild value appear in `AppSettings`. Single-provider marker only modifies its own provider entry.
    func testAllSixPrivacyTighteningsSurviveThreeLaunchesWhenMacOSRejectsEveryWrite() async throws {
        let mild: [String: Any] = [
            "model": "codex/gpt-6.3-astra",
            "astraClipConsent": true,
            "appleSpeechConsent": "granted",
            "screenshotPolicy": "always",
            "providerImageModes": ["codex": "always", "openai": "always"],
            "modelInterpretsCommands": true,
            "confirmEveryChange": false,
            "localPushToTalk": false,
            "voiceAccuracy": "appleOnly",
        ]
        disk.defaults.setPersistentDomain(mild, forName: disk.domain)
        try disk.flushToDisk()

        let markerStore = PrivacyMarkerStore(folder: disk.folder)
        let session1Clock = FakeSettingsSaveClock()
        let session1Status = SettingsSaveStatus()
        let session1Monitor = makeMonitor(clock: session1Clock, status: session1Status, markerStore: markerStore)
        await session1Clock.advance(by: 20)

        // macOS rejects EVERY write from now on.
        disk.refusesMemoryWrites = true

        let session1Settings = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        session1Settings.privacyMarkerHandler = session1Monitor
        session1Settings.astraClipConsent = false
        session1Settings.setAppleSpeechConsent(.denied)
        session1Settings.screenshotPolicy = .never
        session1Settings.setImageMode(.never, for: .codex)
        session1Settings.modelInterpretsCommands = false
        session1Settings.confirmEveryChange = true
        session1Settings.voiceAccuracy = .best
        session1Settings.localPushToTalk = true

        // Kill process immediately without flushing plist.
        session1Monitor.stop()
        disk.trackedDefaults.setWriteHandler(nil)

        // Three consecutive launches while macOS keeps rejecting every write: mild value must NEVER appear.
        for launchNumber in 1...3 {
            let launch = PrivacyMarkers.applyAtLaunch(
                store: disk,
                domain: disk.domain,
                fileURL: disk.plistURL,
                markerStore: markerStore
            )
            // Mirror live launch order: overlay applied to TrackedSettingsDefaults BEFORE AppSettings is created.
            let tracked = TrackedSettingsDefaults(backing: disk.rejectingDefaults, privacyMarkers: launch.activeMarkers)
            let settings = AppSettings(defaults: tracked, preferredLanguages: ["pl-PL"])

            XCTAssertFalse(settings.astraClipConsent, "launch \(launchNumber): astraClipConsent must stay strict")
            XCTAssertEqual(settings.appleSpeechConsent, .denied, "launch \(launchNumber): appleSpeechConsent must stay denied")
            XCTAssertEqual(settings.screenshotPolicy, .never, "launch \(launchNumber): screenshotPolicy must stay never")
            XCTAssertEqual(settings.imageMode(for: .codex), .never, "launch \(launchNumber): codex imageMode must stay never")
            XCTAssertEqual(settings.imageMode(for: .openai), .always, "launch \(launchNumber): other provider untouched")
            XCTAssertFalse(settings.modelInterpretsCommands, "launch \(launchNumber): modelInterpretsCommands must stay false")
            XCTAssertTrue(settings.confirmEveryChange, "launch \(launchNumber): confirmEveryChange must stay true")
            XCTAssertTrue(settings.localPushToTalk && settings.localPushToTalkWasChosen, "launch \(launchNumber): localPushToTalk must stay true")
            XCTAssertEqual(settings.voiceAccuracy, .best, "launch \(launchNumber): voiceAccuracy must stay best")

            let launchClock = FakeSettingsSaveClock()
            let launchStatus = SettingsSaveStatus()
            let monitor = SettingsSaveMonitor(
                domain: disk.domain,
                plistURL: disk.plistURL,
                store: disk,
                markerStore: markerStore,
                status: launchStatus,
                launchResult: launch,
                trackedDefaults: tracked,
                clock: launchClock,
                readFile: { [disk] url in disk!.readPlistCounting(url) }
            )
            tracked.setWriteHandler { [weak monitor] key, value in
                MainActor.assumeIsolated { monitor?.recordIntent(key: key, value: value) }
            }
            launchClock.onAfterFire = { [weak monitor] in await monitor?.drainChecksForTesting() }
            settings.privacyMarkerHandler = monitor

            if launchNumber == 3 {
                await launchClock.advance(by: 31)
                XCTAssertEqual(launchStatus.issue, .saveFailed)
                // macOS recovers: minute retry writes strict values, disk flushes, error, markers & overlays clear.
                disk.refusesMemoryWrites = false
                await launchClock.advance(by: 61)
                try disk.flushToDisk()
                await launchClock.advance(by: 6)
                XCTAssertNil(launchStatus.issue)
                XCTAssertEqual(markerStore.load(), .missing)
                XCTAssertEqual(tracked.activePrivacyOverlayCountForTesting, 0)
                XCTAssertEqual(launchClock.activeTimerCount, 0)
            }
            monitor.stop()
            tracked.setWriteHandler(nil)
        }
    }

    /// Read overlay covers EVERY `UserDefaults` read method (`object`, `value`, `bool`, `string`, `integer`,
    /// `double`, `float`, `data`, `dictionary`, `array`, `stringArray`, `dictionaryRepresentation`), merges single-provider
    /// entries without disturbing other providers, and clears both on conscious relaxation and on disk confirmation.
    func testPrivacyMarkerReadOverlayCoversAllUserDefaultsReadMethodsAndClearsOnRelaxationAndDiskConfirm() async throws {
        let mild: [String: Any] = [
            "astraClipConsent": true,
            "appleSpeechConsent": "granted",
            "screenshotPolicy": "always",
            "providerImageModes": ["codex": "always", "openai": "always"],
            "modelInterpretsCommands": true,
            "confirmEveryChange": false,
            "localPushToTalk": false,
            "voiceAccuracy": "appleOnly",
            "maxStepsPerTask": 42,
            "voiceCommitPause": 1.25,
            "appearanceStyle": Data([7, 8, 9]),
            "disabledBuiltinCommands": ["cmdA", "cmdB"],
        ]
        disk.defaults.setPersistentDomain(mild, forName: disk.domain)
        try disk.flushToDisk()

        let markerStore = PrivacyMarkerStore(folder: disk.folder)
        let monitor = makeMonitor(markerStore: markerStore)
        await clock.advance(by: 15)

        // macOS rejects writes so backing still holds all mild values.
        disk.refusesMemoryWrites = true
        let settings = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        settings.privacyMarkerHandler = monitor
        settings.astraClipConsent = false
        settings.setAppleSpeechConsent(.denied)
        settings.screenshotPolicy = .never
        settings.setImageMode(.never, for: .codex)
        settings.modelInterpretsCommands = false
        settings.confirmEveryChange = true
        settings.voiceAccuracy = .best
        settings.localPushToTalk = true

        let t = disk.trackedDefaults
        // Every read method returns the stricter overlaid value regardless of backing.
        XCTAssertEqual(t.object(forKey: "astraClipConsent") as? Bool, false)
        XCTAssertEqual(t.value(forKey: "astraClipConsent") as? Bool, false)
        XCTAssertFalse(t.bool(forKey: "astraClipConsent"))
        XCTAssertEqual(t.integer(forKey: "astraClipConsent"), 0)
        XCTAssertEqual(t.double(forKey: "astraClipConsent"), 0.0)
        XCTAssertEqual(t.float(forKey: "astraClipConsent"), 0.0)
        XCTAssertEqual(t.string(forKey: "astraClipConsent"), "0")
        XCTAssertNil(t.data(forKey: "astraClipConsent"))
        XCTAssertNil(t.array(forKey: "astraClipConsent"))
        XCTAssertNil(t.stringArray(forKey: "astraClipConsent"))

        XCTAssertTrue(t.bool(forKey: "confirmEveryChange"))
        XCTAssertEqual(t.integer(forKey: "confirmEveryChange"), 1)
        XCTAssertEqual(t.double(forKey: "confirmEveryChange"), 1.0)
        XCTAssertEqual(t.string(forKey: "appleSpeechConsent"), "denied")
        XCTAssertEqual(t.string(forKey: "screenshotPolicy"), "never")
        XCTAssertEqual(t.string(forKey: "voiceAccuracy"), "best")
        XCTAssertTrue(t.bool(forKey: "localPushToTalk"))

        // Single-provider screenshot marker modifies ONLY codex and leaves openai intact.
        let modes = try XCTUnwrap(t.dictionary(forKey: "providerImageModes") as? [String: String])
        XCTAssertEqual(modes, ["codex": "never", "openai": "always"])
        let modesObj = try XCTUnwrap(t.object(forKey: "providerImageModes") as? [String: String])
        XCTAssertEqual(modesObj, ["codex": "never", "openai": "always"])

        // `dictionaryRepresentation()` reflects every overlaid key and merged provider dict.
        let rep = t.dictionaryRepresentation()
        XCTAssertEqual(rep["astraClipConsent"] as? Bool, false)
        XCTAssertEqual(rep["appleSpeechConsent"] as? String, "denied")
        XCTAssertEqual(rep["screenshotPolicy"] as? String, "never")
        XCTAssertEqual(rep["providerImageModes"] as? [String: String], ["codex": "never", "openai": "always"])
        XCTAssertEqual(rep["modelInterpretsCommands"] as? Bool, false)
        XCTAssertEqual(rep["confirmEveryChange"] as? Bool, true)
        XCTAssertEqual(rep["localPushToTalk"] as? Bool, true)
        XCTAssertEqual(rep["voiceAccuracy"] as? String, "best")

        // Unrelated keys still pass straight through backing for every type.
        XCTAssertEqual(t.integer(forKey: "maxStepsPerTask"), 42)
        XCTAssertEqual(t.double(forKey: "voiceCommitPause"), 1.25)
        XCTAssertEqual(t.data(forKey: "appearanceStyle"), Data([7, 8, 9]))
        XCTAssertEqual(t.array(forKey: "disabledBuiltinCommands") as? [String], ["cmdA", "cmdB"])
        XCTAssertEqual(t.stringArray(forKey: "disabledBuiltinCommands"), ["cmdA", "cmdB"])

        // Conscious relaxation removes BOTH marker AND overlay immediately.
        settings.astraClipConsent = true
        XCTAssertTrue(t.bool(forKey: "astraClipConsent"), "overlay removed together with marker on conscious relaxation")
        if case let .readable(entries) = markerStore.load() {
            XCTAssertFalse(entries.contains { $0.setting == "astraClipConsent" })
        } else {
            XCTFail("other markers should still exist")
        }

        // Disk confirmation removes remaining markers AND overlays together.
        disk.refusesMemoryWrites = false
        var strictDisk = mild
        strictDisk["appleSpeechConsent"] = "denied"
        strictDisk["screenshotPolicy"] = "never"
        strictDisk["providerImageModes"] = ["codex": "never", "openai": "always"]
        strictDisk["modelInterpretsCommands"] = false
        strictDisk["confirmEveryChange"] = true
        strictDisk["localPushToTalk"] = true
        strictDisk["voiceAccuracy"] = "best"
        disk.defaults.setPersistentDomain(strictDisk, forName: disk.domain)
        try disk.flushToDisk()
        await clock.advance(by: 15)

        XCTAssertEqual(markerStore.load(), .missing)
        XCTAssertEqual(t.activePrivacyOverlayCountForTesting, 0, "disk confirmation clears all overlays")
        XCTAssertEqual(clock.activeTimerCount, 0)

        // Damaged markers file also wins on read even when macOS rejects every write at launch.
        let damagedDisk = try FakeSettingsDisk()
        defer { damagedDisk.cleanup() }
        damagedDisk.defaults.setPersistentDomain(mild, forName: damagedDisk.domain)
        try damagedDisk.flushToDisk()
        damagedDisk.refusesMemoryWrites = true
        let damagedStore = PrivacyMarkerStore(folder: damagedDisk.folder)
        try Data("{corrupt".utf8).write(to: damagedStore.url)
        let damagedLaunch = PrivacyMarkers.applyAtLaunch(
            store: damagedDisk, domain: damagedDisk.domain, fileURL: damagedDisk.plistURL, markerStore: damagedStore
        )
        XCTAssertTrue(damagedLaunch.damagedMarkersFile)
        let damagedTracked = TrackedSettingsDefaults(backing: damagedDisk.rejectingDefaults, privacyMarkers: damagedLaunch.activeMarkers)
        let damagedSettings = AppSettings(defaults: damagedTracked, preferredLanguages: ["pl-PL"])
        XCTAssertFalse(damagedSettings.astraClipConsent)
        XCTAssertEqual(damagedSettings.appleSpeechConsent, .denied)
        XCTAssertEqual(damagedSettings.screenshotPolicy, .never)
        XCTAssertFalse(damagedSettings.modelInterpretsCommands)
        XCTAssertTrue(damagedSettings.confirmEveryChange)
        XCTAssertTrue(damagedSettings.localPushToTalk && damagedSettings.localPushToTalkWasChosen)
        XCTAssertEqual(damagedSettings.voiceAccuracy, .parakeetV3)
    }

    /// When another copy of Hyperglide is running, retries do not overwrite the other copy's value.
    func testAnotherRunningCopySkipsRetriesWithoutOverwritingNewerValue() async throws {
        disk.defaults.set("sonnet", forKey: "model")
        try disk.flushToDisk()

        let monitor = makeMonitor(isAnotherCopyRunning: { true })
        await clock.advance(by: 15)

        let settings = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        settings.model = "opus"

        // Other copy writes "haiku" and flushes it to disk.
        disk.defaults.set("haiku", forKey: "model")
        try disk.flushToDisk()

        await clock.advance(by: 35)
        XCTAssertEqual(disk.setCalls, [], "must not retry writes while another copy is running")
        XCTAssertEqual(disk.defaults.string(forKey: "model"), "haiku", "newer value from other copy preserved")
        XCTAssertEqual(monitor.phase, .failed)
    }

    /// Retry NEVER writes a milder value for any of the six privacy settings, including in a two-copy
    /// consent race where copy A grants consent and copy B revokes it 5 s later.
    func testRetryNeverWritesMilderPrivacyValuesIncludingTwoCopyConsentRace() async throws {
        // Part A: Two-copy consent race.
        do {
            let d = try FakeSettingsDisk()
            defer { d.cleanup() }
            d.defaults.set(false, forKey: "astraClipConsent")
            try d.flushToDisk()

            let sharedClock = FakeSettingsSaveClock()
            let ms = PrivacyMarkerStore(folder: d.folder)

            let trackedA = TrackedSettingsDefaults(backing: d.rejectingDefaults)
            let statusA = SettingsSaveStatus()
            let monitorA = SettingsSaveMonitor(
                domain: d.domain, plistURL: d.plistURL, store: d, markerStore: ms,
                status: statusA, clock: sharedClock, readFile: { SettingsFile.read($0) }
            )
            trackedA.setWriteHandler { [weak monitorA] k, v in MainActor.assumeIsolated { monitorA?.recordIntent(key: k, value: v) } }
            let settingsA = AppSettings(defaults: trackedA, preferredLanguages: ["pl-PL"])
            settingsA.privacyMarkerHandler = monitorA

            let trackedB = TrackedSettingsDefaults(backing: d.rejectingDefaults)
            let statusB = SettingsSaveStatus()
            let monitorB = SettingsSaveMonitor(
                domain: d.domain, plistURL: d.plistURL, store: d, markerStore: ms,
                status: statusB, clock: sharedClock, readFile: { SettingsFile.read($0) }
            )
            trackedB.setWriteHandler { [weak monitorB] k, v in MainActor.assumeIsolated { monitorB?.recordIntent(key: k, value: v) } }
            let settingsB = AppSettings(defaults: trackedB, preferredLanguages: ["pl-PL"])
            settingsB.privacyMarkerHandler = monitorB

            sharedClock.onAfterFire = { [weak monitorA, weak monitorB] in
                await monitorA?.drainChecksForTesting()
                await monitorB?.drainChecksForTesting()
            }

            await sharedClock.advance(by: 20)
            // Copy A grants consent, 5 s later Copy B revokes it.
            settingsA.astraClipConsent = true
            await sharedClock.advance(by: 5)
            settingsB.astraClipConsent = false
            await sharedClock.advance(by: 3)

            for _ in 0..<12 {
                try d.flushToDisk()
                await sharedClock.advance(by: 10)
            }

            XCTAssertEqual(d.values(of: d.domain)["astraClipConsent"] as? Bool, false, "copy A retry must NOT restore consent")
            XCTAssertEqual(SettingsFile.read(d.plistURL).values?["astraClipConsent"] as? Bool, false)
            XCTAssertEqual(monitorA.phase, .failed, "copy A only warns that its change wasn't saved")
            XCTAssertEqual(monitorB.phase, .idle)
            monitorA.stop(); trackedA.setWriteHandler(nil)
            monitorB.stop(); trackedB.setWriteHandler(nil)
        }

        // Part B: Single-copy relaxation of all six privacy settings while disk refuses to flush.
        do {
            let strict: [String: Any] = [
                "astraClipConsent": false,
                "appleSpeechConsent": "denied",
                "screenshotPolicy": "never",
                "providerImageModes": ["codex": "never", "openai": "always"],
                "modelInterpretsCommands": false,
                "confirmEveryChange": true,
                "localPushToTalk": true,
                "voiceAccuracy": "best",
            ]
            disk.defaults.setPersistentDomain(strict, forName: disk.domain)
            try disk.flushToDisk()

            let monitor = makeMonitor()
            await clock.advance(by: 15)

            let settings = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
            settings.privacyMarkerHandler = monitor
            settings.astraClipConsent = true
            settings.setAppleSpeechConsent(.granted)
            settings.screenshotPolicy = .always
            settings.setImageMode(.automatic, for: .codex)
            settings.modelInterpretsCommands = true
            settings.confirmEveryChange = false
            settings.localPushToTalk = false
            settings.voiceAccuracy = .appleOnly

            // Advance past 15 s retry, 30 s failure, and 60 s minute retry — ZERO retries may write milder privacy values!
            await clock.advance(by: 100)
            XCTAssertEqual(disk.setCalls, [], "retry must NEVER write milder values for any of the six privacy settings: \(disk.setCalls)")
            XCTAssertEqual(monitor.phase, .failed)
            XCTAssertEqual(status.issue, .saveFailed)
        }
    }

    /// When clearing a privacy marker fails because the folder is read-only, the monitor retries
    /// clearing once the folder becomes writable again and returns cleanly to idle with zero timers.
    func testFailedMarkerClearRecoversAutomaticallyWhenFolderBecomesWritable() async throws {
        disk.defaults.set(true, forKey: "astraClipConsent")
        try disk.flushToDisk()

        let markerStore = PrivacyMarkerStore(folder: disk.folder)
        let monitor = makeMonitor(markerStore: markerStore)
        await clock.advance(by: 20)

        let settings = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        settings.privacyMarkerHandler = monitor

        settings.astraClipConsent = false
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: disk.folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: disk.folder.path) }

        settings.astraClipConsent = true
        XCTAssertEqual(status.issue, .markerSaveFailed)

        // Folder recovers and disk flushes.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: disk.folder.path)
        try disk.flushToDisk()
        await clock.advance(by: 20)

        XCTAssertNil(status.issue, "failed marker clear must recover automatically once folder is writable")
        XCTAssertFalse(status.blocksUpdate)
        XCTAssertEqual(markerStore.load(), .missing)
        XCTAssertEqual(clock.activeTimerCount, 0)
    }

    /// The 15 s startup check does not adopt external Terminal changes made after launch.
    func testStartupCheckDoesNotAdoptExternalTerminalChange() async throws {
        disk.defaults.set("sonnet", forKey: "model")
        try disk.flushToDisk()

        let monitor = makeMonitor()
        await clock.advance(by: 12)
        // Simulate external `defaults write` in Terminal at 12 s (bypassing TrackedSettingsDefaults).
        disk.defaults.set("opus", forKey: "model")
        await clock.advance(by: 4)

        XCTAssertEqual(monitor.pendingKeysForTesting, [], "must not adopt post-launch external changes")
        XCTAssertEqual(disk.setCalls, [])
        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertEqual(clock.activeTimerCount, 0)
    }

    /// Writing `nil` or calling `removeObject` on `TrackedSettingsDefaults` clears stale pending intent.
    func testNilAndRemoveObjectClearPendingIntentInTrackedDefaults() async throws {
        disk.defaults.set("sonnet", forKey: "model")
        disk.defaults.set("low", forKey: "effort")
        try disk.flushToDisk()

        let monitor = makeMonitor()
        await clock.advance(by: 15)

        disk.trackedDefaults.set("opus", forKey: "model")
        disk.trackedDefaults.set("high", forKey: "effort")
        XCTAssertEqual(monitor.pendingKeysForTesting, ["model", "effort"])

        disk.trackedDefaults.set(nil as Any?, forKey: "model")
        disk.trackedDefaults.removeObject(forKey: "effort")

        await clock.advance(by: 35)
        XCTAssertEqual(monitor.pendingKeysForTesting, [])
        XCTAssertEqual(disk.setCalls, [])
        XCTAssertNil(status.issue)
        XCTAssertEqual(clock.activeTimerCount, 0)
    }
}

/// `privacy-markers.json` as build 42 reads it: `PrivacyMarkerStore.load` and `PrivacyMarkerEntry.isValid` of 750bdc8b.
private struct Build42Markers: Decodable {
    struct Entry: Decodable {
        let setting: String
        var provider: String?
        var engine: String?
        var handoverMode: String?
        let date: Date

        var isValid: Bool {
            switch setting {
            case "astraClipConsent", "appleSpeechConsent", "screenshotPolicy", "modelInterpretsCommands", "confirmEveryChange", "mcpAccessBlocked":
                return provider == nil && engine == nil && handoverMode == nil
            case "providerImageModes":
                return provider?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false && engine == nil && handoverMode == nil
            case "localPushToTalk":
                return provider == nil && handoverMode == nil && (engine == nil || PrivacyMarkerEntry.validatedLocalEngine(engine) != nil)
            case "handoverMode":
                return provider == nil && engine == nil && ["ask", "stop"].contains(handoverMode)
            default: return false
            }
        }
    }
    let entries: [Entry]

    /// nil: there is no file. One that is there and can't be read is damaged for 42 as well.
    static func isDamaged(_ url: URL) -> Bool? {
        guard let data = try? Data(contentsOf: url) else {
            var info = stat()
            return lstat(url.path, &info) == 0 || (errno != ENOENT && errno != ENOTDIR) ? true : nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(Self.self, from: data))?.entries.allSatisfy(\.isValid) != true
    }
}
