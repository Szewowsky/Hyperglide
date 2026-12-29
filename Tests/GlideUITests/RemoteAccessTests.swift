import AppKit
import Combine
import GlideTestSupport
import XCTest
@testable import Glide
@testable import GlideCore

/// A Mac made up by the test: its lock, its screens, the clock, the person at it and whatever Hyperglide asks of it. Nothing
/// here locks, wakes or keeps awake the real one.
@MainActor
final class RemoteMac {
    static let notes = InstalledApp(id: "com.apple.Notes", name: "Notatki", fileName: "Notes", schemes: ["notes"])
    static let mail = InstalledApp(id: "com.apple.mail", name: "Mail", fileName: "Mail", schemes: ["mailto"])
    static let calendar = InstalledApp(id: "com.apple.iCal", name: "Kalendarz", fileName: "Calendar", schemes: ["webcal"])
    static let click = DeliberateDecisionInput(kind: .click, timestamp: 100)

    private final class Apps: @unchecked Sendable {
        private let lock = NSLock()
        private var known: [String: InstalledApp] = [:]
        private var reads = (now: 0, most: 0), isSilent = false
        private let disk = DispatchSemaphore(value: 0)
        /// Reads of the apps at the same time, at most.
        var mostReads: Int { lock.withLock { reads.most } }
        /// From now on the disk doesn't answer, or does again.
        func setSilent(_ silent: Bool) {
            lock.withLock { isSilent = silent }
            if !silent { for _ in 0..<50 { disk.signal() } }
        }
        func read(_ id: String) -> InstalledApp? {
            let waits = lock.withLock {
                reads.now += 1
                reads.most = max(reads.most, reads.now)
                return isSilent
            }
            if waits { _ = disk.wait(timeout: .now() + 3) }
            return lock.withLock {
                reads.now -= 1
                return known[id.lowercased()]
            }
        }
        subscript(id: String) -> InstalledApp? {
            get { lock.withLock { known[id.lowercased()] } }
            set { lock.withLock { known[id.lowercased()] = newValue } }
        }
    }

    var obstacle: MCPTaskObstacle?
    var mayControl = true
    var isBusy = false
    var presence = LiveSystemPresence(screenLocked: false, sessionOnConsole: true, displaysAsleep: false)
    var time: UInt64 = 1_000_000_000_000
    /// What the menu bar shows, which the user can change.
    var date = Date(timeIntervalSince1970: 1_798_466_400)
    /// Waits up to this long are real, so that a test can measure them. Longer ones end with `wake`.
    var realWaits = Duration.zero
    var canKeepScreenOn = true
    private(set) var screensKept = 0, screensLetGo = 0
    var isScreenKept: Bool { screensKept > screensLetGo }
    private(set) var watching: [Bool] = []
    /// macOS puts in what listens to the mouse and the keyboard.
    var canWatch = true
    /// What macOS says of the last key, click, drag or scroll.
    var monitor: UserActivityMonitor?
    var sinceInput: TimeInterval = 1_000_000
    var shown: [SettingsSection] = []
    /// While Hyperglide asks whether it may control apps.
    var onControl: (() -> Void)?
    private(set) var sleepers: [(time: Duration, wake: CheckedContinuation<Void, Never>)] = []

    let events = NotificationCenter()
    private let lockEvent = Notification.Name("app.hyperglide.tests.locked.\(UUID().uuidString)")
    private let unlockEvent = Notification.Name("app.hyperglide.tests.unlocked.\(UUID().uuidString)")
    private let installed = Apps()

    let settings: AppSettings
    let defaults: TrackedSettingsDefaults
    let access: MCPAccess
    let connections: MCPConnections
    let taskApps: TaskApps
    let connection: (id: UUID, secret: String)
    var remote: RemoteAccess { connections.remote! }
    var known: MCPConnection.ID { .permanent(connection.id) }

    /// Everything remote access needs is there, unless the test takes it away.
    /// - Parameter grants: what the user allowed T3 Code.
    /// - Parameter isAvailable: nil is the ordinary copy.
    init(_ directory: URL, needsCheck: Bool = false, grants: Set<MCPGrant> = [.tasks, .shelf], isAvailable: Bool? = true) throws {
        defaults = TrackedSettingsDefaults(backing: InMemoryDefaults())
        settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        AppLocalization.shared.setSelection(.polish)
        let access = MCPAccess(storage: MemoryStorage(), supportedProjects: [.all]), installed = installed
        for app in [Self.notes, Self.mail, Self.calendar] { installed[app.id] = app }
        connection = try XCTUnwrap(access.addPermanent(name: MCPAccess.t3Name, projects: .all))
        let channel = UUID()
        access.open(channel, name: "claude-code", connectionID: connection.id.uuidString, secret: connection.secret)
        XCTAssertTrue(access.approve(channel, grants: grants))
        access.close(channel)
        let list = AllowedApps(storage: AllowedAppsStorage(read: { .none }, write: { _ in true }, delete: { true }, isBlocked: { false }, block: {}, unblock: { true }),
                               needsCheck: needsCheck) { id in installed.read(id).map { ($0, "/Programy testowe/\($0.fileName).app") } }
        XCTAssertEqual(list.add(Self.notes), .added)
        XCTAssertTrue(list.setChecked(true, for: Self.notes.id, at: "/Programy testowe/Notes.app"))
        let taskApps = TaskApps(list: list, environment: .init(
            read: { installed[$0.deletingPathExtension().lastPathComponent] }, location: { _ in nil }, running: { _ in [] }, open: { _ in nil },
            control: { _ in .unclear }, icon: { _ in nil }, announce: { _ in }, sleep: { _ in }))
        self.access = access
        self.taskApps = taskApps
        connections = MCPConnections(access: access, taskApps: taskApps) {
            MCPServer(directory: directory.appending(path: "m"), access: access, trust: .controlled(requirement: nil), shelf: NoteArchive(root: directory.appending(path: "polka")),
                      skills: SkillLibraryStore(root: directory.appending(path: "skills"), keychain: FakeSkillIntegrityKeychain()), apps: list, onCard: $0)
        }
        if let isAvailable {
            connections.addRemoteAccess(settings: settings, host: host, isAvailable: isAvailable)
        } else {
            connections.addRemoteAccess(settings: settings, host: host)
        }
    }

    private var host: RemoteAccess.Host {
        RemoteAccess.Host(
            modelObstacle: { [unowned self] in obstacle },
            mayControl: { [unowned self] in
                onControl?()
                return mayControl
            },
            isBusy: { [unowned self] in isBusy },
            show: { [unowned self] in shown.append($0) },
            watchInput: { [unowned self] in
                watching.append($0)
                return $0 && canWatch
            },
            sinceInput: { [unowned self] in monitor?.secondsSinceInput ?? sinceInput },
            presence: { [unowned self] in presence },
            observeAway: { [events, lockEvent, unlockEvent] report in
                AwayObserver(workspaceCenter: events, lockEvent: lockEvent, unlockEvent: unlockEvent, onReasonChange: report, onAway: {})
            },
            keepScreenOn: { [unowned self] in
                guard canKeepScreenOn else { return nil }
                screensKept += 1
                return { self.screensLetGo += 1 }
            },
            now: { [unowned self] in time },
            date: { [unowned self] in date },
            sleep: { [unowned self] duration in
                if duration <= realWaits {
                    try? await Task.sleep(for: duration)
                    return
                }
                await withCheckedContinuation { sleepers.append((duration, $0)) }
            })
    }

    /// As macOS says it, to this test alone.
    func lockScreen() {
        DistributedNotificationCenter.default().postNotificationName(lockEvent, object: nil, userInfo: nil, deliverImmediately: true)
    }

    func install(_ app: InstalledApp) { installed[app.id] = app }
    func uninstall(_ app: InstalledApp) { installed[app.id] = nil }
    func silenceDisk(_ silent: Bool) { installed.setSilent(silent) }
    var mostReads: Int { installed.mostReads }

    func pass(seconds: Double) {
        time += UInt64(seconds * 1e9)
        date += seconds
    }

    func turnOn(_ length: RemoteAccess.Length = .hour, _ input: DeliberateDecisionInput? = click) {
        remote.turnOn(length, input: input, now: 100, voiceOver: false)
    }

    /// The waits of Hyperglide end.
    func wake() async {
        let waiting = sleepers
        sleepers = []
        waiting.forEach { $0.wake.resume() }
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(20))
    }

    func close() {
        installed.setSilent(false)
        connections.stop()
        sleepers.forEach { $0.wake.resume() }
        sleepers = []
    }
}

/// Remote access: what it needs, what ends it, and that it leaves nothing behind.
@MainActor
final class RemoteAccessTests: XCTestCase {
    private var root: URL!
    private var mac: RemoteMac!
    private var ends: [RemoteAccess.End] = []
    private var listening: AnyCancellable?
    private var remote: RemoteAccess { mac.remote }

    override func setUp() async throws {
        usePolishInterface()
        root = FileManager.default.temporaryDirectory.appending(path: "ra-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try begin()
    }

    override func tearDown() async throws {
        mac.close()
        listening = nil
        try FileManager.default.removeItem(at: root)
    }

    private func begin(needsCheck: Bool = false, grants: Set<MCPGrant> = [.tasks, .shelf], isAvailable: Bool? = true) throws {
        mac?.close()
        mac = try RemoteMac(root, needsCheck: needsCheck, grants: grants, isAvailable: isAvailable)
        ends = []
        listening = try XCTUnwrap(mac.connections.remote).ended.sink { [unowned self] in ends.append($0) }
    }

    private func turnOn(_ length: RemoteAccess.Length = .hour, file: StaticString = #filePath, line: UInt = #line) {
        mac.turnOn(length)
        XCTAssertTrue(remote.isAccessOn, file: file, line: line)
        XCTAssertTrue(mac.isScreenKept, file: file, line: line)
        XCTAssertEqual(mac.watching.last, true, file: file, line: line)
    }

    /// Over for every reason the same way: once, with the screen let go and nobody watched.
    private func assertEnded(_ reason: RemoteAccess.End, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(remote.isAccessOn, what, file: file, line: line)
        XCTAssertNil(remote.status, what, file: file, line: line)
        XCTAssertEqual(ends, [reason], what, file: file, line: line)
        XCTAssertEqual(mac.screensKept, 1, what, file: file, line: line)
        XCTAssertEqual(mac.screensLetGo, 1, what, file: file, line: line)
        XCTAssertEqual(mac.watching, [true, false], what, file: file, line: line)
    }

    // MARK: Whether the program has it

    private func assertOff(_ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(remote.isAccessOn, what, file: file, line: line)
        XCTAssertNil(remote.status, what, file: file, line: line)
        XCTAssertEqual(mac.screensKept, 0, what, file: file, line: line)
        XCTAssertEqual(mac.watching, [], what, file: file, line: line)
        XCTAssertTrue(mac.sleepers.isEmpty, what, file: file, line: line)
    }

    /// Everything is there, and still only the user's press turns it on. The next start is without it again.
    func testAnOrdinaryCopyStartsWithItOffEveryTime() async throws {
        XCTAssertTrue(RemoteAccess.isReleased)
        for start in ["first", "after turning it on", "after quitting while it was on"] {
            try begin(isAvailable: nil)
            XCTAssertTrue(remote.isAvailable)
            assertOff(start)
            remote.appear()
            remote.conditionsChanged()
            await remote.check()
            mac.pass(seconds: 3600)
            mac.events.post(name: NSWorkspace.willSleepNotification, object: nil)
            mac.events.post(name: NSWorkspace.didWakeNotification, object: nil)
            XCTAssertEqual(remote.missing, [])
            mac.turnOn(.untilOff, nil)
            mac.turnOn(.untilOff, DeliberateDecisionInput(kind: .click, timestamp: 100, isSynthetic: true))
            assertOff(start)
            turnOn(.untilOff)
        }
    }

    /// The consents of an earlier version stay as they were, and nothing is allowed on the way.
    func testAnOrdinaryCopyGivesNoConsentAndAllowsNoApp() async throws {
        try begin(grants: [.shelf, .skills], isAvailable: nil)
        mac.taskApps.remove(RemoteMac.notes.id)
        let before = mac.access.connections, saved = mac.defaults.dictionaryRepresentation() as NSDictionary
        remote.appear()
        await remote.check()
        for length in RemoteAccess.Length.allCases { mac.turnOn(length) }
        assertOff("without a consent and an app")
        XCTAssertEqual(remote.missing, [.consent, .app])
        XCTAssertEqual(mac.access.connections, before)
        XCTAssertEqual(before.map(\.grants), [[.shelf, .skills]])
        XCTAssertEqual(remote.apps, [])
        XCTAssertEqual(mac.defaults.dictionaryRepresentation() as NSDictionary, saved)
    }

    func testACopyWithoutItCannotTurnItOn() async throws {
        try begin(isAvailable: false)
        XCTAssertFalse(remote.isAvailable)
        for length in RemoteAccess.Length.allCases { mac.turnOn(length) }
        remote.appear()
        remote.conditionsChanged()
        await remote.check()
        assertOff("not available")
    }

    /// No other way in: the constant is the only thing the app reads, nothing in the app overrides it, and only the button in Settings turns it on.
    func testOnlyTheConstantDecidesAndOnlyTheButtonTurnsItOn() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path: "Sources")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        var lines: [String] = [], turningOn: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            lines += text.components(separatedBy: "\n").filter { $0.range(of: #"\b(isReleased\b|isAvailable\s*:)"#, options: .regularExpression) != nil }
                .map { file.lastPathComponent + " " + $0.trimmingCharacters(in: .whitespaces) }
            turningOn += text.components(separatedBy: "\n").filter { $0.range(of: #"\bturnOn\("#, options: .regularExpression) != nil }
                .map { file.lastPathComponent + " " + $0.trimmingCharacters(in: .whitespaces) }
            guard file.lastPathComponent == "RemoteAccess.swift" else { continue }
            for way in ["UserDefaults", "ProcessInfo", "CommandLine", "getenv", "FileManager", "defaults."] { XCTAssertFalse(text.contains(way), way) }
        }
        // Every place that gives or takes the value, whatever it is given. A new one has to be looked at here.
        XCTAssertEqual(lines.count, 5, "\(lines)")
        for (file, text) in [("RemoteAccess.swift", "nonisolated static let isReleased = true"), ("RemoteAccess.swift", "let isAvailable: Bool"),
                             ("RemoteAccess.swift", "host: Host, isAvailable: Bool = RemoteAccess.isReleased) {"),
                             ("MCPConnections.swift", "host: RemoteAccess.Host, isAvailable: Bool = RemoteAccess.isReleased) {"),
                             ("MCPConnections.swift", "host: host, isAvailable: isAvailable)")] {
            XCTAssertEqual(lines.filter { $0.hasPrefix(file + " ") && $0.hasSuffix(text) }.count, 1, "\(file): \(text) in \(lines)")
        }
        XCTAssertEqual(turningOn.count, 2, "\(turningOn)")
        for start in ["RemoteAccess.swift func turnOn(", "RemoteAccessView.swift remote.turnOn(length, input: Self.input,"] {
            XCTAssertEqual(turningOn.filter { $0.hasPrefix(start) }.count, 1, "\(start) in \(turningOn)")
        }
    }

    // MARK: Turning it on

    func testEveryConditionIsNamedAndHoldsItBack() throws {
        let ways: [(RemoteAccess.Condition, (RemoteMac) -> Void, (RemoteMac) -> Void)] = [
            (.consent, { $0.connections.set(.tasks, false, for: $0.known, input: nil, now: 100, voiceOver: false) },
             { $0.connections.set(.tasks, true, for: $0.known, input: RemoteMac.click, now: 100, voiceOver: false) }),
            (.app, { $0.taskApps.remove(RemoteMac.notes.id) }, { $0.taskApps.add(URL(fileURLWithPath: "/Programy testowe/com.apple.Notes.app")) }),
            (.model, { $0.obstacle = .modelNotReady }, { $0.obstacle = nil }),
            (.model, { $0.obstacle = .planLimit }, { $0.obstacle = nil }),
            (.control, { $0.mayControl = false }, { $0.mayControl = true }),
            (.asking, { $0.settings.confirmEveryChange = true }, { $0.settings.confirmEveryChange = false }),
        ]
        remote.appear()
        XCTAssertEqual(remote.missing, [])
        for (condition, spoil, mend) in ways {
            spoil(mac)
            mac.turnOn()
            XCTAssertFalse(remote.isAccessOn, "\(condition)")
            XCTAssertEqual(remote.missing, [condition])
            mend(mac)
            remote.appear()
            XCTAssertEqual(remote.missing, [], "\(condition)")
        }
        for (_, spoil, _) in ways { spoil(mac) }
        remote.appear()
        XCTAssertEqual(remote.missing, [.consent, .app, .model, .control, .asking])
        XCTAssertEqual(mac.screensKept, 0)
        for (_, _, mend) in ways { mend(mac) }
        turnOn()
    }

    /// From macOS 27.3 an app that hasn't been checked isn't enough.
    func testAnUncheckedAppIsNotEnough() throws {
        try begin(needsCheck: true)
        remote.appear()
        XCTAssertEqual(remote.missing, [])
        XCTAssertTrue(mac.taskApps.list.setChecked(false, for: RemoteMac.notes.id))
        mac.turnOn()
        XCTAssertFalse(remote.isAccessOn)
        XCTAssertEqual(remote.missing, [.app])
    }

    func testItTakesADeliberatePress() {
        for input in [DeliberateDecisionInput(kind: .key, timestamp: 100), DeliberateDecisionInput(kind: .click, timestamp: 100, isSynthetic: true),
                      DeliberateDecisionInput(kind: .click, timestamp: 90), nil] {
            mac.turnOn(.hour, input)
            XCTAssertFalse(remote.isAccessOn, "\(String(describing: input))")
        }
        mac.turnOn(.hour, DeliberateDecisionInput(kind: .space, timestamp: 100))
        XCTAssertTrue(remote.isAccessOn)
    }

    func testWithoutTheScreenThereIsNoAccess() {
        mac.canKeepScreenOn = false
        mac.turnOn()
        XCTAssertFalse(remote.isAccessOn)
        XCTAssertEqual(remote.problem, .screenNotKept)
        XCTAssertEqual(mac.watching, [])
        mac.canKeepScreenOn = true
        turnOn()
        XCTAssertNil(remote.problem)
        mac.turnOn(.untilOff)
        XCTAssertEqual(mac.screensKept, 1, "already on: neither longer nor twice")
        XCTAssertEqual(remote.status, .init(minutesLeft: 60))
    }

    /// At every single question on the way, also the very last one.
    func testAConsentTakenBackWhileTheConditionsAreChecked() async throws {
        var stopped = 0
        for moment in 1...10 {
            try begin()
            var asked = 0
            mac.onControl = { [unowned self] in
                asked += 1
                if asked == moment { mac.access.set(.tasks, false, for: mac.known) }
            }
            mac.turnOn()
            guard asked >= moment else { break }
            stopped += 1
            for _ in 0..<200 where remote.status != nil { try await Task.sleep(for: .milliseconds(1)) }
            XCTAssertNil(remote.status, "\(moment)")
            XCTAssertFalse(remote.isAccessOn, "\(moment)")
            XCTAssertFalse(mac.isScreenKept, "\(moment)")
            XCTAssertNotEqual(mac.watching.last, true, "\(moment)")
        }
        XCTAssertGreaterThan(stopped, 1)
    }

    func testTheMacFallsAsleepAsItIsTurnedOn() {
        // The press comes after macOS said that it goes to sleep.
        mac.events.post(name: NSWorkspace.willSleepNotification, object: nil)
        mac.turnOn()
        XCTAssertFalse(remote.isAccessOn)
        XCTAssertEqual(remote.problem, .macNotOpen)
        XCTAssertEqual(mac.screensKept, 0)
        mac.events.post(name: NSWorkspace.didWakeNotification, object: nil)
        // And just before: it stays on, no task starts, and the time runs.
        turnOn()
        mac.events.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertTrue(remote.isAccessOn)
        XCTAssertEqual(remote.obstacle, .macLocked)
        mac.pass(seconds: 1800)
        mac.events.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertNil(remote.obstacle)
        mac.pass(seconds: 1800)
        XCTAssertFalse(remote.isAccessOn)
        assertEnded(.time, "after the sleep")
    }

    // MARK: Ends

    func testTurningItOffEndsIt() {
        turnOn()
        remote.turnOff()
        assertEnded(.turnedOff, "by the user")
        XCTAssertEqual(mac.access.connections.first?.grants, [.tasks, .shelf], "the consent stays")
        XCTAssertEqual(mac.taskApps.apps.map(\.state), [.ready], "and the list")
        XCTAssertFalse(mac.settings.confirmEveryChange)
        turnOn()
    }

    func testDisconnectingT3EndsIt() {
        turnOn()
        mac.connections.disconnect(mac.known)
        assertEnded(.lost(.consent), "disconnected")
        XCTAssertFalse(remote.isConnected)
    }

    func testTakingTheConsentBackEndsIt() {
        turnOn()
        mac.connections.set(.shelf, false, for: mac.known, input: nil, now: 100, voiceOver: false)
        XCTAssertTrue(remote.isAccessOn, "another consent has nothing to do with it")
        mac.connections.set(.tasks, false, for: mac.known, input: nil, now: 100, voiceOver: false)
        assertEnded(.lost(.consent), "taken back")
        XCTAssertTrue(remote.isConnected)
        XCTAssertEqual(remote.missing, [.consent])
    }

    func testAskingBeforeEveryChangeEndsIt() {
        turnOn()
        mac.settings.confirmEveryChange = true
        assertEnded(.lost(.asking), "asking")
        remote.appear()
        XCTAssertEqual(remote.missing, [.asking])
    }

    func testRemovingTheLastAppEndsIt() {
        mac.taskApps.add(URL(fileURLWithPath: "/Programy testowe/com.apple.mail.app"))
        turnOn()
        mac.taskApps.remove(RemoteMac.notes.id)
        XCTAssertTrue(remote.isAccessOn, "one is left")
        mac.taskApps.remove(RemoteMac.mail.id)
        assertEnded(.lost(.app), "the last one")
    }

    /// A task finds out that macOS refuses the app, away from the main thread.
    func testARefusalOfTheLastAppEndsIt() async throws {
        try begin(needsCheck: true)
        turnOn()
        let list = mac.taskApps.list
        _ = await Task.detached { list.setChecked(false, for: "com.apple.Notes") }.value
        for _ in 0..<500 where remote.status != nil { try await Task.sleep(for: .milliseconds(2)) }
        assertEnded(.lost(.app), "refused")
    }

    /// Removed from the Mac while no window of Hyperglide is open.
    func testTheLastAppGoneFromTheMacEndsItAtTheNextLook() async {
        turnOn()
        await remote.check()
        XCTAssertTrue(remote.isAccessOn)
        mac.uninstall(RemoteMac.notes)
        await remote.check()
        assertEnded(.lost(.app), "uninstalled")
    }

    func testLosingTheConsentOfMacOSEndsIt() async {
        turnOn()
        mac.mayControl = false
        await remote.check()
        assertEnded(.lost(.control), "macOS")
    }

    func testQuittingEndsIt() {
        turnOn(.untilOff)
        mac.connections.stop()
        assertEnded(.quit, "quit")
    }

    func testTimeEndsItAlsoWithoutAnyQuestion() async throws {
        turnOn()
        XCTAssertEqual(remote.status, .init(minutesLeft: 60))
        for _ in 0..<100 where mac.sleepers.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertLessThanOrEqual(try XCTUnwrap(mac.sleepers.first).time, .seconds(5), "it looks often enough")
        mac.pass(seconds: 61)
        await mac.wake()
        XCTAssertEqual(remote.status, .init(minutesLeft: 59))
        mac.pass(seconds: 3600 - 61 - 2)
        await mac.wake()
        XCTAssertEqual(remote.status, .init(minutesLeft: 1), "never zero while it is on")
        for _ in 0..<100 where mac.sleepers.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(try XCTUnwrap(mac.sleepers.first).time, .seconds(2), "to the very end")
        mac.pass(seconds: 2)
        await mac.wake()
        assertEnded(.time, "the hour is over")
        XCTAssertTrue(mac.sleepers.isEmpty, "nothing wakes Hyperglide any more")
    }

    func testTheLengthsAndTheTimeOfTheEnd() {
        for (length, hours) in [(RemoteAccess.Length.hour, 1.0), (.eightHours, 8)] {
            XCTAssertEqual(remote.endDate(of: length), mac.date + hours * 3600)
            turnOn(length)
            mac.pass(seconds: hours * 3600 - 1)
            XCTAssertTrue(remote.isAccessOn)
            XCTAssertEqual(remote.endDate, mac.date + 1)
            mac.pass(seconds: 1)
            XCTAssertFalse(remote.isAccessOn)
        }
        XCTAssertNil(remote.endDate(of: .untilOff))
        turnOn(.untilOff)
        XCTAssertEqual(remote.status, .init(minutesLeft: nil))
        XCTAssertNil(remote.endDate)
        mac.pass(seconds: 90 * 86400)
        XCTAssertTrue(remote.isAccessOn)
    }

    /// The clock in the menu bar moves; the hour doesn't.
    func testAnotherDateChangesNothing() {
        turnOn()
        mac.date -= 86400
        XCTAssertTrue(remote.isAccessOn)
        XCTAssertEqual(remote.endDate, mac.date + 3600, "the new clock, the same hour")
        mac.date += 30 * 86400
        XCTAssertTrue(remote.isAccessOn)
        mac.time += 3600 * 1_000_000_000
        XCTAssertFalse(remote.isAccessOn)
    }

    func testTwoEndsAtOnceLetTheScreenGoOnce() {
        turnOn()
        mac.pass(seconds: 3600)
        remote.turnOff()
        XCTAssertFalse(remote.isAccessOn)
        remote.turnOff()
        mac.settings.confirmEveryChange = true
        mac.connections.stop()
        assertEnded(.turnedOff, "time and the button")

        // Ending it from the news about its end, and turning it on again at once.
        mac.settings.confirmEveryChange = false
        ends = []
        let again = remote.ended.sink { [unowned self] _ in remote.turnOff() }
        turnOn()
        remote.turnOff()
        again.cancel()
        XCTAssertEqual(ends, [.turnedOff])
        turnOn()
        XCTAssertEqual(mac.screensKept, 3)
        XCTAssertEqual(mac.screensLetGo, 2)
    }

    /// A look that began before the end belongs to an access that is gone.
    func testALookFromBeforeDoesNotEndTheNextAccess() async {
        turnOn()
        mac.uninstall(RemoteMac.notes)
        let look = Task { await remote.check() }
        await Task.yield()
        remote.turnOff()
        mac.install(RemoteMac.notes)
        turnOn()
        await look.value
        XCTAssertTrue(remote.isAccessOn)
        XCTAssertEqual(ends, [.turnedOff])
    }

    // MARK: What doesn't end it

    func testClosingTheConversationInT3LeavesItOn() {
        turnOn()
        let channels = [UUID(), UUID()]
        for channel in channels { mac.access.open(channel, name: "claude-code", connectionID: mac.connection.id.uuidString, secret: mac.connection.secret) }
        for channel in channels { mac.access.close(channel) }
        remote.conditionsChanged()
        XCTAssertTrue(remote.isAccessOn)
        XCTAssertEqual(ends, [])
    }

    func testNeitherALockedMacNorAModelThatIsNotReadyEndsIt() async {
        turnOn()
        mac.presence.screenLocked = true
        mac.obstacle = .modelNotReady
        await remote.check()
        XCTAssertTrue(remote.isAccessOn)
        XCTAssertTrue(mac.isScreenKept)
        XCTAssertEqual(remote.obstacle, .macLocked)
        mac.presence.screenLocked = false
        mac.obstacle = nil
        mac.pass(seconds: 3)
        XCTAssertNil(remote.obstacle, "it works on after unlocking")
    }

    /// It lives in memory only, also the one “until turned off”.
    func testNothingOfItIsSavedSoARestartFindsItOff() throws {
        let before = mac.defaults.dictionaryRepresentation() as NSDictionary
        let files = try FileManager.default.subpathsOfDirectory(atPath: root.path)
        turnOn(.untilOff)
        XCTAssertEqual(mac.defaults.dictionaryRepresentation() as NSDictionary, before)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: root.path), files)
        let after = RemoteAccess(settings: mac.settings, taskApps: mac.taskApps, connections: { [mac] in mac!.access.connections }, host: remote.host, isAvailable: true)
        XCTAssertFalse(after.isAccessOn)
        XCTAssertNil(after.status)
    }

    // MARK: The Mac

    private func assertLocked(_ what: String, _ presence: LiveSystemPresence, file: StaticString = #filePath, line: UInt = #line) {
        turnOn(file: file, line: line)
        mac.pass(seconds: 3)
        XCTAssertNil(remote.obstacle, file: file, line: line)
        mac.presence = presence
        // Everything else is wrong as well, and this comes first.
        mac.obstacle = .planLimit
        mac.isBusy = true
        XCTAssertEqual(remote.obstacle, .macLocked, what, file: file, line: line)
        XCTAssertTrue(remote.isAccessOn, what, file: file, line: line)
    }

    func testALockedMacRefuses() { assertLocked("locked", .init(screenLocked: true, sessionOnConsole: true, displaysAsleep: false)) }
    func testScreensThatAreOffRefuse() { assertLocked("screens off", .init(screenLocked: false, sessionOnConsole: true, displaysAsleep: true)) }
    func testAnotherUserInFrontRefuses() { assertLocked("another user", .init(screenLocked: false, sessionOnConsole: false, displaysAsleep: false)) }
    func testNoAnswerAboutTheSessionRefuses() { assertLocked("no session", .init(screenLocked: nil, sessionOnConsole: nil, displaysAsleep: false)) }
    func testNoAnswerAboutTheScreensRefuses() { assertLocked("no screens", .init(screenLocked: false, sessionOnConsole: true, displaysAsleep: nil)) }

    func testAMacGoingToSleepRefusesUntilItIsBack() {
        turnOn()
        mac.pass(seconds: 3)
        mac.events.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertEqual(remote.obstacle, .macLocked, "macOS still calls the screen unlocked")
        mac.events.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertNil(remote.obstacle)
        // What the screens and the session say on the way there isn't the end of the sleep, nor is the hand that chose “Sleep”.
        mac.events.post(name: NSWorkspace.willSleepNotification, object: nil)
        for event in [NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            mac.events.post(name: event, object: nil)
            XCTAssertEqual(remote.obstacle, .macLocked, event.rawValue)
        }
        // A short nap: back in 20 seconds.
        mac.pass(seconds: 20)
        XCTAssertEqual(remote.obstacle, .macLocked)
        mac.events.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertNil(remote.obstacle)

        // The news of waking got lost and nobody is at the Mac. The time runs in the sleep, and then only what macOS says now counts.
        mac.events.post(name: NSWorkspace.willSleepNotification, object: nil)
        remote.noteInput()
        mac.pass(seconds: 59)
        XCTAssertEqual(remote.obstacle, .macLocked)
        mac.pass(seconds: 1)
        XCTAssertNil(remote.obstacle)
        mac.presence.displaysAsleep = true
        XCTAssertEqual(remote.obstacle, .macLocked)
        mac.presence.displaysAsleep = false
        // The same for turning it on.
        remote.turnOff()
        mac.events.post(name: NSWorkspace.willSleepNotification, object: nil)
        mac.turnOn()
        XCTAssertFalse(remote.isAccessOn)
        mac.pass(seconds: 60)
        mac.turnOn()
        XCTAssertTrue(remote.isAccessOn)
    }

    /// What macOS writes there when it is unlocked is nothing at all. Anything it writes that isn't an answer isn't “unlocked”.
    func testAnUnclearLockIsNotAnUnlockedMac() {
        func blockers(_ value: Any?) -> Set<StandbyPauseReason> {
            var session: [String: Any] = ["kCGSSessionOnConsoleKey": true]
            session["CGSSessionScreenIsLocked"] = value
            return LiveSystemPresence.from(sessionDictionary: session, displaysAsleep: false).blockers
        }
        XCTAssertEqual(blockers(nil), [])
        XCTAssertEqual(blockers(false), [])
        XCTAssertEqual(blockers(NSNumber(value: 0)), [])
        XCTAssertEqual(blockers(true), [.screenLocked])
        for unclear in ["tak", Date(), [true]] as [Any] { XCTAssertEqual(blockers(unclear), [.sessionStateUnknown], "\(unclear)") }
    }

    // MARK: The model

    func testAModelThatIsNotReadyComesBeforeBusy() {
        turnOn()
        mac.isBusy = true
        for obstacle in [MCPTaskObstacle.modelNotReady, .planLimit] {
            mac.obstacle = obstacle
            XCTAssertEqual(remote.obstacle, obstacle)
        }
        mac.obstacle = nil
        XCTAssertEqual(remote.obstacle, .busy)
    }

    private final class Screen: Perceiving {
        func observe(includeScreenshot: Bool) async -> ScreenObservation { fatalError("no task runs") }
    }

    private final class Hands: ActionExecuting {
        weak var delegate: ActionExecutorDelegate?
        var isPaused = false
        func modelHandedOver() {}
        func enqueue(_ action: Action) {}
        func drain() async {}
        func cancelAll() {}
        func takeFeedback() -> [String] { [] }
    }

    private final class Bar: AgentUI {
        func agentPhaseChanged(_ phase: AgentPhase) {}
        func agentActivity(_ text: String?) {}
        func agentSaid(_ text: String) {}
        func agentError(_ text: String) {}
        func agentConfirm(_ question: String) async -> Bool { false }
        func agentMetrics(_ metrics: TurnMetrics) {}
        func agentTaskStarted(_ instruction: String) {}
    }

    /// The limit counts for the model the user chose, also when a successor that is ready already stands in for it.
    func testAPlanLimitHoldsATaskBackAlsoWithASuccessor() {
        let agent = AgentController(session: DemoSession([]), perception: Screen(), executor: Hands(), ui: Bar(), settings: { AgentSettings() })
        func obstacle(_ mayStart: Bool = true) -> MCPTaskObstacle? { TaskModel.obstacle(agent: agent, configured: "sonnet", mayStart: mayStart) }
        XCTAssertNil(obstacle())
        XCTAssertEqual(obstacle(false), .modelNotReady)
        let reset = Date().addingTimeInterval(3600)
        agent.handoverStore.recordLimit(for: .claude, rawResetsAt: reset)
        XCTAssertEqual(obstacle(), .planLimit)
        XCTAssertEqual(obstacle(false), .planLimit)
        XCTAssertNil(TaskModel.obstacle(agent: agent, configured: "openai/gpt-5.4", mayStart: true), "somebody else's limit")
        let successor = HandoverSuccessor(providerID: "codex", modelID: "codex/gpt-6.3-astra", providerName: "Codex", modelDisplayName: "Astra")
        agent.setHandoverModelOverride(successor.modelID)
        agent.setActiveSubstitution(HandoverSubstitution(limitedProvider: .claude, resetsAt: reset, resetDateIsTrusted: true, successor: successor, scope: .untilReset))
        XCTAssertEqual(obstacle(), .planLimit)
        // The limit is over, but the successor hasn't left yet: it would get the task.
        agent.handoverStore = AgentHandoverStore()
        XCTAssertEqual(obstacle(), .planLimit)
    }

    // MARK: The person at the Mac

    func testSomebodyUsedTheMacASecondAgo() {
        turnOn()
        XCTAssertEqual(remote.obstacle, .busy, "whoever turned it on is still there")
        mac.pass(seconds: 2)
        XCTAssertNil(remote.obstacle)
        remote.noteInput()
        mac.pass(seconds: 1)
        XCTAssertEqual(remote.obstacle, .busy)
        mac.pass(seconds: 0.9)
        XCTAssertEqual(remote.obstacle, .busy)
        mac.pass(seconds: 0.1)
        XCTAssertNil(remote.obstacle)
    }

    /// A password is typed: no monitor hears of it, but macOS says that a key was pressed. The later of the two counts.
    func testWhatOnlyMacOSKnowsOfCounts() {
        turnOn()
        mac.pass(seconds: 60)
        XCTAssertNil(remote.obstacle)
        mac.sinceInput = 1.9
        XCTAssertEqual(remote.obstacle, .busy)
        mac.sinceInput = 2
        XCTAssertNil(remote.obstacle)
        remote.noteInput()
        XCTAssertEqual(remote.obstacle, .busy, "the monitors as before")
    }

    func testWithoutTheMouseAndTheKeyboardThereIsNoAccess() {
        mac.canWatch = false
        mac.turnOn()
        XCTAssertFalse(remote.isAccessOn)
        XCTAssertFalse(mac.isScreenKept)
        XCTAssertEqual(mac.watching.last, false, "nothing half put in is left")
        XCTAssertEqual(remote.problem, .inputNotWatched)
        XCTAssertEqual(ends, [], "it never began")
        mac.canWatch = true
        turnOn()
        XCTAssertNil(remote.problem)
    }

    // MARK: A disk that doesn't answer

    /// The time, the consent of macOS and the button wait for no app.
    func testAReadThatNeverEndsHoldsNothingBack() async throws {
        for reason in [RemoteAccess.End.time, .lost(.control), .turnedOff] {
            try begin()
            turnOn()
            mac.silenceDisk(true)
            for _ in 0..<3 {
                for _ in 0..<100 where mac.sleepers.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
                mac.pass(seconds: 5)
                await mac.wake()
            }
            XCTAssertTrue(remote.isAccessOn, "nobody said that an app is gone")
            for _ in 0..<100 where mac.sleepers.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
            switch reason {
            case .time: mac.pass(seconds: 3600 - 15)
            case .turnedOff: remote.turnOff()
            default: mac.mayControl = false
            }
            await mac.wake()
            // Not asked: `isAccessOn` would end it itself.
            XCTAssertNil(remote.status, "\(reason)")
            XCTAssertFalse(mac.isScreenKept, "\(reason)")
            assertEnded(reason, "\(reason)")
            XCTAssertEqual(mac.mostReads, 1, "one read at a time")
        }
    }

    // MARK: Through the tool

    /// The agent asks for an app that is gone from the Mac. The access doesn't live on what it remembers.
    func testARequestThatFindsTheLastAppGoneEndsIt() async throws {
        turnOn()
        mac.pass(seconds: 3)
        mac.uninstall(RemoteMac.notes)
        XCTAssertTrue(remote.isAccessOn)
        remote.lookAtApps()
        for _ in 0..<500 where remote.status != nil { try await Task.sleep(for: .milliseconds(2)) }
        assertEnded(.lost(.app), "found by the request")
    }

    /// Only what the user changes here makes a reading worthless.
    func testTheRevisionFollowsTheList() {
        let before = remote.appsRevision
        mac.taskApps.remove(RemoteMac.notes.id)
        XCTAssertNotEqual(remote.appsRevision, before)
    }

    func testStartDecidesInEventTrackingMode() async throws {
        // XCTest alone has no AppKit run loop modes.
        _ = NSApplication.shared
        turnOn()
        mac.pass(seconds: 5)
        let monitor = UserActivityMonitor(), remote = remote
        mac.monitor = monitor
        monitor.systemInput = { 1000 }
        remote.tasks = MCPTaskRegistry { _, _, _ in XCTFail("Started during tracking") }
        let tool = try XCTUnwrap(MCPTaskTools.make(apps: AllowedAppsReader(mac.taskApps.list), gate: { remote }).first)
        guard case .readReply(let call) = tool.work else { return XCTFail() }
        let channel = UUID()
        mac.access.open(channel, name: "claude-code", connectionID: mac.connection.id.uuidString, secret: mac.connection.secret)
        let ticket = try XCTUnwrap(mac.access.ticket(for: [.tasks], on: channel)), permit = MCPPermit(ticket, of: mac.access, author: nil, conversation: "test")
        let done = expectation(description: "task_start returned while tracking")
        // Enter from the run loop itself so the main dispatch queue can run the decision after the disk read.
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                var finished = false
                Task { @MainActor in
                    let answer = await call(.object(["app": .string("Notatki"), "instruction": .string("x"), "request_key": .string("1")]), permit)
                    XCTAssertEqual(RunLoop.main.currentMode, .eventTracking)
                    XCTAssertEqual(answer.body["code"]?.string, "busy")
                    finished = true
                }
                let end = Date().addingTimeInterval(2)
                while !finished && Date() < end { _ = RunLoop.main.run(mode: .eventTracking, before: end) }
                XCTAssertTrue(finished)
                done.fulfill()
            }
        }
        await fulfillment(of: [done], timeout: 4)
        monitor.systemInput = { 1.99 }
        XCTAssertEqual(remote.obstacle, .busy)
        monitor.systemInput = { 2 }
        XCTAssertNil(remote.obstacle)
    }

    /// The tool of the agent with this very access, the list and the consents.
    func testATaskStartsOnlyWhenEverythingIsRight() async throws {
        var begun = 0
        let remote = remote
        remote.tasks = MCPTaskRegistry { _, _, _ in begun += 1 }
        let tool = try XCTUnwrap(MCPTaskTools.make(apps: AllowedAppsReader(mac.taskApps.list), gate: { remote }).first)
        guard case .readReply(let call) = tool.work else { return XCTFail() }
        let channel = UUID()
        mac.access.open(channel, name: "claude-code", connectionID: mac.connection.id.uuidString, secret: mac.connection.secret)
        let ticket = try XCTUnwrap(mac.access.ticket(for: [.tasks], on: channel)), permit = MCPPermit(ticket, of: mac.access, author: nil, conversation: "test")
        func code(_ app: String = "Notatki", key: String = "1") async -> String? {
            await call(.object(["app": .string(app), "instruction": .string("x"), "request_key": .string(key)]), permit).body["code"]?.string
        }
        var answer = await code()
        XCTAssertEqual(answer, "access_off")
        turnOn()
        answer = await code()
        XCTAssertEqual(answer, "busy")
        mac.pass(seconds: 2)
        mac.presence.screenLocked = nil
        answer = await code()
        XCTAssertEqual(answer, "mac_locked")
        mac.presence.screenLocked = false
        mac.obstacle = .planLimit
        answer = await code()
        XCTAssertEqual(answer, "not_ready")
        mac.obstacle = nil
        answer = await code("Poczta")
        XCTAssertEqual(answer, "app_not_allowed")
        XCTAssertEqual(begun, 0)
        answer = await code()
        XCTAssertNil(answer)
        XCTAssertEqual(begun, 1)
        mac.pass(seconds: 3600)
        answer = await code("Notatki", key: "2")
        XCTAssertEqual(answer, "access_off")
        assertEnded(.time, "the question itself finds it over")
        XCTAssertEqual(begun, 1)
    }
}
