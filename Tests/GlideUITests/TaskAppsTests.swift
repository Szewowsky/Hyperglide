import AppKit
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide
@testable import GlideCore

/// The allowed apps in Settings: adding, checking and removing, on a Mac made up by the test. No real app is started, asked or
/// controlled. Only `testReadsRealBundlesWithoutStartingThem` reads files of programs that come with macOS.
@MainActor
final class TaskAppsTests: XCTestCase {
    private static let notes = InstalledApp(id: "com.apple.Notes", name: "Notatki", fileName: "Notes", schemes: ["notes"])
    private static let mail = InstalledApp(id: "com.apple.mail", name: "Mail", fileName: "Mail", schemes: ["mailto"])
    private static let calendar = InstalledApp(id: "com.apple.iCal", name: "Kalendarz", fileName: "Calendar", schemes: ["webcal"])
    private static let safari = InstalledApp(id: "com.apple.Safari", name: "Safari", fileName: "Safari", schemes: ["https"])
    private static let links = InstalledApp(id: "pl.linkbox", name: "LinkBox", fileName: "LinkBox", schemes: ["https"])
    private static let page = InstalledApp(id: "com.apple.Safari.WebApp.1", name: "Studio Web", fileName: "Studio Web")
    private static let click = DeliberateDecisionInput(kind: .click, timestamp: 100)

    /// What macOS would do.
    @MainActor
    private final class Mac {
        var running: [String: [InstalledApps.Copy]] = [:]
        /// While an app is being asked.
        var onAsk: (() -> Void)?
        /// What a started app gets as its process. Others don't start.
        var starts: [String: pid_t] = [:]
        /// In turn. The last one stays.
        var answers: [pid_t: [InstalledApps.Control]] = [:]
        var opened: [String] = [], asked: [pid_t] = [], announced: [String] = []
        var sleeps = 0
        /// A start waits for this.
        var gate: CheckedContinuation<Void, Never>?
        var isSlow = false
    }

    private var root: URL!
    private var mac: Mac!
    private let known = Known()
    private let defaults = TrackedSettingsDefaults(backing: InMemoryDefaults())

    private final class Known: @unchecked Sendable {
        private let lock = NSLock()
        private var apps: [String: InstalledApp] = [:]
        private var places: [String: URL] = [:]
        var moved: [String: URL] {
            get { lock.withLock { places } }
            set { lock.withLock { places = newValue } }
        }
        func installation(_ id: String) -> AllowedApps.Installation? {
            self[id].map { ($0, (moved[id] ?? TaskAppsTests.url(id)).resolvingSymlinksInPath().path) }
        }
        subscript(id: String) -> InstalledApp? {
            get { lock.withLock { apps[id.lowercased()] } }
            set { lock.withLock { apps[id.lowercased()] = newValue } }
        }
    }

    override func setUp() async throws {
        usePolishInterface()
        root = FileManager.default.temporaryDirectory.appending(path: "apps-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        mac = Mac()
        for app in [Self.notes, Self.mail, Self.calendar, Self.safari, Self.links, Self.page] { known[app.id] = app }
    }

    override func tearDown() async throws {
        AccessibleTexts.enable(false)
        try FileManager.default.removeItem(at: root)
    }

    nonisolated private static func url(_ id: String) -> URL { URL(fileURLWithPath: "/Programy testowe/\(id).app") }
    private func url(_ app: InstalledApp) -> URL { Self.url(app.id) }
    private func run(_ app: InstalledApp, _ process: pid_t, from url: URL? = nil) {
        mac.running[app.id, default: []].append(.init(process: process, bundle: url ?? self.url(app)))
    }

    /// Hyperglide starts, with what the last one left in its folder.
    private func model(needsCheck: Bool = true, storage: AllowedAppsStorage? = nil) -> TaskApps {
        let mac = mac!, known = known
        let list = AllowedApps(storage: storage ?? .file(in: root, defaults: defaults), needsCheck: needsCheck) { known.installation($0) }
        return TaskApps(list: list, environment: .init(
            read: { known[$0.deletingPathExtension().lastPathComponent] },
            location: { known[$0] == nil ? nil : known.moved[$0] ?? Self.url($0) },
            running: { mac.running[$0] ?? [] },
            open: { url in
                let id = url.deletingPathExtension().lastPathComponent
                mac.opened.append(id)
                if mac.isSlow { await withCheckedContinuation { mac.gate = $0 } }
                guard let process = mac.starts[id] else { return nil }
                let copy = InstalledApps.Copy(process: process, bundle: url)
                mac.running[id] = [copy]
                return copy
            },
            control: { process in
                mac.asked.append(process)
                mac.onAsk?()
                let answers = mac.answers[process] ?? [.unclear]
                if answers.count > 1 { mac.answers[process] = Array(answers.dropFirst()) }
                return answers[0]
            },
            icon: { _ in nil },
            announce: { mac.announced.append($0) },
            sleep: { _ in mac.sleeps += 1 }))
    }

    private func settled(_ model: TaskApps, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<2000 where model.checked != nil { try? await Task.sleep(for: .milliseconds(1)) }
        XCTAssertNil(model.checked, file: file, line: line)
    }

    private func state(_ model: TaskApps, _ app: InstalledApp) -> AllowedApps.App.State? { model.apps.first { $0.id == app.id }?.state }
    private func press(_ model: TaskApps, _ app: InstalledApp, _ input: DeliberateDecisionInput? = click) {
        model.openAndCheck(app.id, input: input, now: 100, voiceOver: false)
    }

    // MARK: Checking

    func testAddingNeverStartsAnAppAndOneThatRunsIsCheckedAtOnce() async {
        let model = model()
        XCTAssertEqual(model.apps, [])
        run(Self.notes, 11)
        mac.answers = [11: [.allowed]]
        for app in [Self.notes, Self.calendar] {
            model.add(url(app))
            await settled(model)
        }
        XCTAssertEqual(state(model, Self.notes), .ready)
        XCTAssertEqual(state(model, Self.calendar), .unchecked)
        XCTAssertFalse(model.areAllUnchecked)
        XCTAssertEqual(mac.opened, [])
        XCTAssertEqual(mac.asked, [11])
        XCTAssertEqual(self.model().apps, model.apps, "after a restart, without another check")
        XCTAssertEqual(mac.asked, [11])
    }

    func testAddingDoesNotReopenAnAppThatQuitsBeforeTheCheck() async {
        let model = model()
        run(Self.notes, 11)
        model.add(url(Self.notes))
        mac.running = [:]
        await settled(model)
        XCTAssertEqual(mac.opened, [])
        XCTAssertEqual(mac.asked, [])
        XCTAssertEqual(state(model, Self.notes), .unchecked)
    }

    func testCancelledCheckDoesNotOpenAnApp() async {
        let model = model()
        model.add(url(Self.notes))
        press(model, Self.notes)
        model.stopChecking()
        // Run a second check to completion on the same actor.
        model.add(url(Self.mail))
        press(model, Self.mail)
        await settled(model)
        XCTAssertEqual(mac.opened, [Self.mail.id])
    }

    func testCheckBelongsToTheBundleLocationEvenAfterRestart() async {
        let model = model()
        run(Self.notes, 11)
        mac.answers[11] = [.allowed]
        model.add(url(Self.notes))
        await settled(model)
        let id = Self.notes.id
        known[id] = InstalledApp(id: id, name: "Notes", fileName: "Notes")
        XCTAssertEqual(self.model().apps.first?.state, .ready, "updated in place")
        known.moved[id] = URL(fileURLWithPath: "/Inne miejsce/com.apple.Notes.app")
        mac.running = [:]
        for list in [model.list, self.model().list] {
            XCTAssertEqual(list.apps.first?.state, .unchecked)
            XCTAssertEqual(list.match(id), .refused([]))
        }
    }

    func testCheckWithoutASavedLocationIsNotEnough() throws {
        let file = root.appending(path: "mcp-task-apps.json")
        try Data(#"{"version":1,"apps":[{"id":"com.apple.Notes","name":"Notatki","isChecked":true}]}"#.utf8).write(to: file)
        XCTAssertEqual(model().apps.first?.state, .unchecked)
        XCTAssertEqual(model().list.match("Notes"), .refused([]))
    }

    func testAnAppStartsOnlyAfterTheUsersOwnPress() async {
        let model = model()
        model.add(url(Self.notes))
        XCTAssertTrue(model.areAllUnchecked)
        mac.starts = [Self.notes.id: 12]
        // Still starting at first.
        mac.answers = [12: [.unclear, .unclear, .allowed]]
        for input: DeliberateDecisionInput? in [nil, .init(kind: .key, timestamp: 100), .init(kind: .click, timestamp: 100, isSynthetic: true), .init(kind: .click, timestamp: 50)] {
            press(model, Self.notes, input)
            XCTAssertNil(model.checked)
        }
        XCTAssertEqual(mac.opened, [])
        press(model, Self.notes)
        XCTAssertEqual(model.checked, Self.notes.id)
        await settled(model)
        XCTAssertEqual(state(model, Self.notes), .ready)
        XCTAssertEqual(mac.opened, [Self.notes.id])
        XCTAssertEqual(mac.sleeps, 2)
        XCTAssertEqual(mac.announced, ["Notatki: sprawdzona"])
        // Checked: nothing to start again.
        press(model, Self.notes)
        XCTAssertNil(model.checked)
        XCTAssertEqual(mac.opened.count, 1)
    }

    func testARefusalAndSilenceLeaveTheAppUncheckedAndSayWhatToDo() async {
        let model = model()
        model.add(url(Self.notes))
        // Doesn't start at all.
        press(model, Self.notes)
        await settled(model)
        XCTAssertEqual(model.failure, .init(id: Self.notes.id, reason: .unanswered))
        XCTAssertEqual(mac.asked, [])
        // Starts and never answers.
        mac.starts = [Self.notes.id: 13]
        press(model, Self.notes)
        await settled(model)
        XCTAssertEqual(model.failure, .init(id: Self.notes.id, reason: .unanswered))
        XCTAssertEqual(mac.asked.count, TaskApps.tries)
        mac.answers = [13: [.denied]]
        press(model, Self.notes)
        await settled(model)
        XCTAssertEqual(model.failure, .init(id: Self.notes.id, reason: .denied))
        XCTAssertEqual(state(model, Self.notes), .unchecked)
        XCTAssertEqual(mac.announced.last, "Notatki: macOS nie pozwala sterować tą aplikacją. Zezwól na to w Ustawieniach systemowych.")
        mac.answers = [13: [.allowed]]
        press(model, Self.notes)
        await settled(model)
        XCTAssertNil(model.failure)
        XCTAssertEqual(state(model, Self.notes), .ready)
        // macOS changes its mind: found when the user adds the app once more, or by a task.
        mac.answers = [13: [.denied]]
        model.add(url(Self.notes))
        await settled(model)
        XCTAssertEqual(state(model, Self.notes), .unchecked)
        mac.answers = [13: [.allowed]]
        press(model, Self.notes)
        await settled(model)
        let list = model.list
        await Task.detached { _ = list.setChecked(false, for: "com.apple.Notes") }.value
        for _ in 0..<2000 where state(model, Self.notes) == .ready { try? await Task.sleep(for: .milliseconds(1)) }
        XCTAssertEqual(state(model, Self.notes), .unchecked, "the window hears of it by itself")
    }

    func testACheckOfAnotherCopyOfTheAppDoesNotCount() async {
        let other = URL(fileURLWithPath: "/Inne miejsce/com.apple.Notes.app"), model = model()
        mac.answers = [31: [.allowed], 32: [.allowed]]
        // The user adds one copy, another runs.
        run(Self.notes, 31, from: other)
        model.add(url(Self.notes))
        await settled(model)
        XCTAssertEqual(state(model, Self.notes), .unchecked)
        press(model, Self.notes)
        await settled(model)
        XCTAssertEqual(state(model, Self.notes), .unchecked)
        XCTAssertEqual(model.failure, .init(id: Self.notes.id, reason: .otherCopy))
        XCTAssertEqual(mac.asked, [])
        XCTAssertEqual(mac.opened, [], "macOS would only bring the other one forward")
        // Both run: the right one is asked.
        run(Self.notes, 32)
        press(model, Self.notes)
        await settled(model)
        XCTAssertEqual(mac.asked, [32])
        XCTAssertEqual(state(model, Self.notes), .ready)
        // The user picks a copy macOS wouldn't open.
        model.remove(Self.notes.id)
        known.moved[Self.notes.id] = other
        model.add(url(Self.notes))
        await settled(model)
        XCTAssertEqual(state(model, Self.notes), .unchecked)
        XCTAssertEqual(mac.asked, [32])
        // macOS answers a start with another copy.
        mac.running = [:]
        let stubborn = TaskApps(list: model.list, environment: .init(
            location: { _ in other }, running: { _ in [] }, open: { _ in .init(process: 32, bundle: Self.url("com.apple.Notes")) }, control: { _ in .allowed },
            icon: { _ in nil }, announce: { _ in }))
        press(stubborn, Self.notes)
        await settled(stubborn)
        XCTAssertEqual(state(stubborn, Self.notes), .unchecked)
    }

    func testAnAppMovedOrReplacedDuringACheckStaysUnchecked() async {
        let elsewhere = URL(fileURLWithPath: "/Inne miejsce/com.apple.Notes.app")
        let changes: [(String, () -> Void)] = [
            ("moved", { self.known.moved[Self.notes.id] = elsewhere }), ("ended", { self.mac.running = [:] }),
            ("another copy took over", { self.mac.running[Self.notes.id] = [.init(process: 41, bundle: elsewhere)] }),
            ("gone from the Mac", { self.known[Self.notes.id] = nil }),
        ]
        for (name, change) in changes {
            known.moved = [:]
            mac.running = [:]
            known[Self.notes.id] = Self.notes
            mac.answers = [41: [.unclear, .allowed]]
            run(Self.notes, 41)
            let model = model(storage: AllowedAppsStorage(read: { .none }, write: { _ in true }, delete: { true }, isBlocked: { false }, block: {}, unblock: { true }))
            mac.onAsk = change
            model.add(url(Self.notes))
            await settled(model)
            mac.onAsk = nil
            known[Self.notes.id] = Self.notes
            model.refresh()
            XCTAssertEqual(state(model, Self.notes), .unchecked, name)
            // A refusal takes the sign away whatever happens to the app.
            known.moved = [:]
            mac.running = [:]
            run(Self.notes, 42)
            mac.answers[42] = [.denied]
            XCTAssertTrue(model.list.setChecked(true, for: Self.notes.id, at: url(Self.notes).path))
            mac.onAsk = change
            model.add(url(Self.notes))
            await settled(model)
            mac.onAsk = nil
            known[Self.notes.id] = Self.notes
            model.refresh()
            XCTAssertEqual(state(model, Self.notes), .unchecked, "\(name), refused")
        }
    }

    func testStoppingRemovingAndClosingDuringACheck() async {
        let model = model()
        mac.isSlow = true
        mac.starts = [Self.notes.id: 14, Self.calendar.id: 15]
        mac.answers = [14: [.allowed], 15: [.allowed]]
        for app in [Self.notes, Self.calendar] { model.add(url(app)) }
        func started() async { for _ in 0..<2000 where mac.gate == nil { try? await Task.sleep(for: .milliseconds(1)) } }
        func open() async {
            mac.gate?.resume()
            mac.gate = nil
            try? await Task.sleep(for: .milliseconds(20))
        }
        press(model, Self.notes)
        await started()
        model.stopChecking()
        XCTAssertNil(model.checked)
        await open()
        XCTAssertEqual(state(model, Self.notes), .unchecked, "stopped")
        XCTAssertEqual(mac.asked, [])
        mac.running = [:]
        press(model, Self.calendar)
        await started()
        model.remove(Self.calendar.id)
        await open()
        XCTAssertEqual(model.apps.map(\.id), [Self.notes.id], "a check doesn't bring back what was removed")
        // Updated since the list was drawn: it isn't started.
        mac.isSlow = false
        known[Self.notes.id] = InstalledApp(id: Self.notes.id, name: "Notatki", fileName: "Notes", schemes: ["https"])
        let before = mac.opened.count
        press(model, Self.notes)
        XCTAssertEqual(state(model, Self.notes), .closed(.web))
        XCTAssertNil(model.checked)
        XCTAssertEqual(mac.opened.count, before)
    }

    func testBeforeMacOS273NothingIsCheckedOrStarted() async {
        let model = model(needsCheck: false)
        run(Self.notes, 16)
        for app in [Self.notes, Self.calendar] { model.add(url(app)) }
        press(model, Self.calendar)
        XCTAssertNil(model.checked)
        XCTAssertEqual(model.apps.map(\.state), [.ready, .ready])
        XCTAssertEqual(mac.asked, [])
        XCTAssertEqual(mac.opened, [])
        XCTAssertFalse(PermissionOSVersion.macOS27_2.hasPerAppAccessibilityScope)
        XCTAssertTrue(PermissionOSVersion.macOS27_3.hasPerAppAccessibilityScope)
    }

    func testOnlyAClearAnswerOfMacOSCountsAsAnAllowance() {
        XCTAssertEqual(InstalledApps.control(.success), .allowed)
        XCTAssertEqual(InstalledApps.control(.apiDisabled), .denied)
        for error: AXError in [.cannotComplete, .invalidUIElement, .attributeUnsupported, .noValue, .failure, .notImplemented] { XCTAssertEqual(InstalledApps.control(error), .unclear) }
    }

    // MARK: Refusals

    func testWhatCannotBeAddedSaysWhy() {
        let model = model()
        for (app, reason) in [(Self.safari, ClosedApps.Reason.browser), (Self.links, .web), (Self.page, .webApp)] {
            model.add(url(app))
            XCTAssertEqual(model.refusal, .init(name: app.name, id: app.id, reason: .closed(reason)))
        }
        XCTAssertEqual(mac.announced.last, "Nie dodano: Studio Web. To strona zapisana jako aplikacja. Do stron agent ma własne narzędzia.")
        model.add(URL(fileURLWithPath: "/Programy testowe/Bez identyfikatora.app"))
        XCTAssertEqual(model.refusal, .init(name: "Bez identyfikatora", id: nil, reason: .unreadable))
        XCTAssertEqual(model.apps, [])
        model.add(url(Self.notes))
        XCTAssertNil(model.refusal)

        let broken = self.model(storage: AllowedAppsStorage(read: { .none }, write: { _ in false }, delete: { false }, isBlocked: { false }, block: {}, unblock: { true }))
        broken.add(url(Self.notes))
        XCTAssertEqual(broken.refusal?.reason, .notSaved)
        XCTAssertEqual(broken.apps, [])
    }

    func testARemovalThatCannotBeSavedSaysSo() {
        model().add(url(Self.notes))
        let file = AllowedAppsStorage.file(in: root, defaults: defaults)
        let model = model(storage: AllowedAppsStorage(read: file.read, write: { _ in false }, delete: { false }, isBlocked: { false }, block: {}, unblock: { true }))
        XCTAssertEqual(model.apps.count, 1)
        model.remove(Self.notes.id)
        XCTAssertEqual(model.apps, [])
        XCTAssertTrue(model.isUnsaved)
        model.appear()
        XCTAssertTrue(model.isUnsaved, "the disk still refuses")
    }

    // MARK: Files

    /// Build 42 knows nothing of this file and its own files stay as they were, so going back and forth loses no app.
    func testTheListHasAFileOfItsOwn() throws {
        let registry = root.appending(path: MCPAccessStore.registryName)
        try Data("rejestr".utf8).write(to: registry)
        model().add(url(Self.notes))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), [MCPAccessStore.registryName, "mcp-task-apps.json"])
        XCTAssertEqual(try Data(contentsOf: registry), Data("rejestr".utf8))
        let file = root.appending(path: "mcp-task-apps.json")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(model().apps.map(\.id), [Self.notes.id])
        try Data(#"{"version":2,"apps":[]}"#.utf8).write(to: file)
        XCTAssertEqual(model().apps, [])
        XCTAssertTrue(AllowedAppsStorage.file(in: root, defaults: defaults).delete())
        XCTAssertEqual(AllowedAppsStorage.file(in: root, defaults: defaults).read(), .none)
    }

    /// Something else stands where the list should be. It isn't Hyperglide's, so it stays.
    func testAFolderOrALinkInPlaceOfTheListIsLeftAlone() throws {
        let file = root.appending(path: "mcp-task-apps.json"), storage = AllowedAppsStorage.file(in: root, defaults: defaults)
        let inside = file.appending(path: "cudze.txt"), target = root.appending(path: "cel.json")
        let list = Data(#"{"version":1,"apps":[{"id":"com.apple.Notes","name":"Notatki","isChecked":true}]}"#.utf8)
        func refuses(_ what: String) {
            XCTAssertEqual(storage.read(), .failed, what)
            XCTAssertFalse(storage.write(Data("x".utf8)), what)
            XCTAssertFalse(storage.delete(), what)
            let model = model()
            XCTAssertEqual(model.apps, [], what)
            model.add(url(Self.notes))
            XCTAssertEqual(model.refusal?.reason, .notSaved, what)
            XCTAssertEqual(model.apps, [], what)
        }
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try Data("cudze".utf8).write(to: inside)
        refuses("a folder")
        XCTAssertEqual(try? Data(contentsOf: inside), Data("cudze".utf8))

        try FileManager.default.removeItem(at: file)
        for isThere in [true, false] {
            if isThere { try list.write(to: target) } else { try FileManager.default.removeItem(at: target) }
            try? FileManager.default.removeItem(at: file)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
            refuses("a link, target \(isThere)")
            XCTAssertEqual(try? FileManager.default.destinationOfSymbolicLink(atPath: file.path), target.path)
            XCTAssertEqual(try? Data(contentsOf: target), isThere ? list : nil)
        }
    }

    private func removeWhileFolderIsLocked(_ list: AllowedApps) throws {
        XCTAssertEqual(list.add(Self.notes), .added)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        XCTAssertFalse(list.remove(Self.notes.id))
        XCTAssertTrue(list.isUnsaved)
        XCTAssertEqual(list.apps, [])
    }

    func testChangingShelfCannotBringBackARemovedApp() throws {
        let keys = AgentKeychain()
        let settings = AppSettings(defaults: defaults)
        func access(_ settings: AppSettings) -> MCPAccess {
            MCPAccess(storage: MCPAccessStore(folder: root, settings: settings, calls: keys.calls))
        }
        let mcp = access(settings), channel = UUID()
        let t3 = try XCTUnwrap(mcp.addPermanent(name: MCPAccess.t3Name, projects: .all))
        XCTAssertTrue(mcp.open(channel, name: nil, connectionID: t3.id.uuidString, secret: t3.secret))
        XCTAssertTrue(mcp.approve(channel, grants: [.tasks, .shelf]))
        try removeWhileFolderIsLocked(model(needsCheck: false).list)
        XCTAssertFalse(settings.mcpAccessBlocked)
        XCTAssertTrue(mcp.set(.shelf, false, for: .permanent(t3.id)))
        let restarted = AppSettings(defaults: defaults)
        XCTAssertEqual(access(restarted).connections.map(\.grants), [[.tasks]])
        let after = model(needsCheck: false)
        XCTAssertEqual(after.list.match("Notes"), .refused([]))
        XCTAssertEqual(after.apps, [])
    }

    func testSavedListSurvivesRecoveryWithoutChangingMCPConsents() throws {
        for retry in [false, true] {
            let list = model(needsCheck: false).list
            try removeWhileFolderIsLocked(list)
            if retry { XCTAssertTrue(list.saveAgain()) }
            XCTAssertEqual(list.add(Self.mail), .added)
            XCTAssertFalse(list.isUnsaved)
            let after = model(needsCheck: false)
            XCTAssertEqual(after.apps.map(\.id), [Self.mail.id])
            after.remove(Self.mail.id)
        }
    }

    func testBlockedMCPConsentsDoNotClearTheList() {
        let settings = AppSettings(defaults: defaults)
        model().add(url(Self.notes))
        settings.setMCPAccessBlocked(true)
        XCTAssertEqual(model().apps.map(\.id), [Self.notes.id])
        XCTAssertTrue(settings.mcpAccessBlocked)
    }

    /// The whole way of a removal that can't be saved: the file is locked, the app goes, the file is free again, the list is saved.
    func testListLeavesTheSharedPrivacyMarkerAlone() throws {
        let store = PrivacyMarkerStore(folder: root)
        XCTAssertTrue(store.record(.confirmEveryChange))
        let before = try Data(contentsOf: store.url)
        func unchanged(_ step: String, line: UInt = #line) { XCTAssertEqual(try? Data(contentsOf: store.url), before, step, line: line) }
        try FileManager.default.createSymbolicLink(at: root.appending(path: "mcp-task-apps-block"), withDestinationURL: root)
        let model = model(), file = root.appending(path: "mcp-task-apps.json")
        model.add(url(Self.notes))
        unchanged("added")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path) }
        unchanged("locked")
        model.remove(Self.notes.id)
        XCTAssertTrue(model.isUnsaved)
        XCTAssertTrue(defaults.bool(forKey: AppSettings.taskAppsBlockedKey))
        unchanged("removed")
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path)
        unchanged("unlocked")
        XCTAssertTrue(model.list.saveAgain())
        XCTAssertFalse(defaults.bool(forKey: AppSettings.taskAppsBlockedKey))
        unchanged("saved again")
        model.add(url(Self.mail))
        XCTAssertEqual(self.model().apps.map(\.id), [Self.mail.id])
        unchanged("another app")
    }

    func testWindowShowsUnsavedRefusalFromATask() async throws {
        let model = model()
        run(Self.notes, 11)
        mac.answers[11] = [.allowed]
        model.add(url(Self.notes))
        await settled(model)
        let file = root.appending(path: "mcp-task-apps.json")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path) }
        let list = model.list
        let saved = await Task.detached { list.setChecked(false, for: "com.apple.Notes") }.value
        XCTAssertFalse(saved)
        XCTAssertTrue(list.isUnsaved)
        for _ in 0..<2000 where state(model, Self.notes) == .ready { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertEqual(state(model, Self.notes), .unchecked)
        XCTAssertTrue(model.isUnsaved)
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path)
        XCTAssertTrue(list.saveAgain())
        model.refresh()
        XCTAssertFalse(model.isUnsaved)
    }

    /// The disk itself refuses, not a stand-in: first only the file, as a locked one does, then the whole folder.
    func testWhatIsTakenAwayDoesNotComeBackFromALockedDisk() throws {
        let files = FileManager.default, known = known
        for (name, isFile, on, off) in [
            ("a locked file", true, [FileAttributeKey.immutable: true as Any], [FileAttributeKey.immutable: false as Any]),
            ("a locked folder", false, [.posixPermissions: 0o500 as Any], [.posixPermissions: 0o700 as Any]),
        ] {
            let folder = root.appending(path: name, directoryHint: .isDirectory), locked = isFile ? folder.appending(path: "mcp-task-apps.json") : folder
            func launch() -> AllowedApps { AllowedApps(storage: .file(in: folder, defaults: defaults), needsCheck: true) { known.installation($0) } }
            let list = launch()
            XCTAssertEqual(list.add(Self.notes), .added, name)
            XCTAssertTrue(list.setChecked(true, for: Self.notes.id, at: url(Self.notes).path), name)
            try files.setAttributes(on, ofItemAtPath: locked.path)
            defer { try? files.setAttributes(off, ofItemAtPath: locked.path) }
            XCTAssertFalse(list.setChecked(false, for: Self.notes.id), name)
            XCTAssertEqual(launch().match("Notes"), .refused([]), name)
            XCTAssertTrue(defaults.bool(forKey: AppSettings.taskAppsBlockedKey), name)
            try files.setAttributes(off, ofItemAtPath: locked.path)
            XCTAssertEqual(launch().apps, [], name)
            XCTAssertNil(defaults.object(forKey: AppSettings.taskAppsBlockedKey), name)
            XCTAssertEqual(launch().apps, [], name)
        }
    }

    func testReadsRealBundlesWithoutStartingThem() throws {
        let notes = try XCTUnwrap(InstalledApps.read(URL(fileURLWithPath: "/System/Applications/Notes.app")))
        XCTAssertEqual(notes.id, "com.apple.Notes")
        XCTAssertEqual(notes.fileName, "Notes")
        XCTAssertFalse(notes.name.isEmpty)
        XCTAssertNil(ClosedApps.reason(for: notes) { _ in nil })
        let settings = try XCTUnwrap(InstalledApps.read(URL(fileURLWithPath: "/System/Applications/System Settings.app")))
        XCTAssertEqual(ClosedApps.reason(for: settings) { _ in nil }, .system)
        XCTAssertTrue(try XCTUnwrap(InstalledApps.read(URL(fileURLWithPath: "/Applications/Safari.app"))).schemes.isSuperset(of: ["http", "https"]))

        // Read again after an update, not remembered.
        let app = root.appending(path: "Próba.app")
        try FileManager.default.createDirectory(at: app.appending(path: "Contents"), withIntermediateDirectories: true)
        XCTAssertNil(InstalledApps.read(app))
        for schemes in [["proba"], ["proba", "https"]] {
            let info: [String: Any] = ["CFBundleIdentifier": "pl.proba", "CFBundleURLTypes": [["CFBundleURLSchemes": schemes]]]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appending(path: "Contents/Info.plist"))
            XCTAssertEqual(InstalledApps.read(app), InstalledApp(id: "pl.proba", name: "Próba", fileName: "Próba", schemes: Set(schemes)))
        }
        // Addresses it might open, but nobody can say which: no app at all. Without any it is an ordinary one.
        let web = ["CFBundleURLSchemes": ["https"]]
        let unreadable: [(String, Any)] = [
            ("an entry", [web, "x"] as [Any]), ("a scheme", [["CFBundleURLSchemes": ["https", 1] as [Any]]]), ("a scheme of another entry", [["CFBundleURLSchemes": ["proba"]], ["CFBundleURLSchemes": [2]]]),
            ("the list", web), ("the list as text", "https"), ("the schemes", [["CFBundleURLSchemes": "https"]]), ("the schemes by name", [["CFBundleURLSchemes": ["a": "https"]]]),
        ]
        for (name, types) in unreadable {
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "pl.proba", "CFBundleURLTypes": types], format: .xml, options: 0)
                .write(to: app.appending(path: "Contents/Info.plist"))
            XCTAssertNil(InstalledApps.read(app), name)
        }
        for types: Any? in [nil, [Any](), [["CFBundleURLName": "Bez schematów"]]] {
            var info: [String: Any] = ["CFBundleIdentifier": "pl.proba"]
            info["CFBundleURLTypes"] = types
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appending(path: "Contents/Info.plist"))
            XCTAssertEqual(InstalledApps.read(app)?.schemes, [])
        }
        // A page saved by a browser that is gone, with the keys Chromium and Safari write.
        let pages: [(String, [String: Any])] = [
            ("com.citrolabs.ego.lite.app.sample", ["CrAppModeShortcutID": "sample", "CrBundleIdentifier": "com.citrolabs.ego.lite"]),
            ("com.citrolabs.ego.lite.app.sample", ["CrAppModeShortcutID": "sample"]), ("pl.zmieniony", ["CrBundleIdentifier": "com.citrolabs.ego.lite"]),
            ("pl.zmieniony", ["LSTemplateApplication": true, "LSTemplateApplicationParameters": ["CFBundleIdentifier": "com.apple.Safari.WebApp"]]),
        ]
        for (id, keys) in pages {
            try PropertyListSerialization.data(fromPropertyList: keys.merging(["CFBundleIdentifier": id]) { $1 }, format: .xml, options: 0)
                .write(to: app.appending(path: "Contents/Info.plist"))
            let page = try XCTUnwrap(InstalledApps.read(app))
            XCTAssertEqual(ClosedApps.reason(for: page) { _ in nil }, .webApp, "\(id) \(keys.keys.sorted())")
        }
        // The word alone isn't enough, nor are other keys Chromium puts into ordinary programs.
        for keys: [String: Any] in [[:], ["CrProductDirName": "Edytor"], ["LSTemplateApplicationParameters": ["CFBundleIdentifier": "pl.szablon"]]] {
            try PropertyListSerialization.data(fromPropertyList: keys.merging(["CFBundleIdentifier": "pl.firma.app.edytor"]) { $1 }, format: .xml, options: 0)
                .write(to: app.appending(path: "Contents/Info.plist"))
            XCTAssertNil(ClosedApps.reason(for: try XCTUnwrap(InstalledApps.read(app))) { _ in nil })
        }
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleName": "Próba"], format: .xml, options: 0).write(to: app.appending(path: "Contents/Info.plist"))
        XCTAssertNil(InstalledApps.read(app), "no identifier")
    }

    // MARK: On screen

    /// An app without screenshots says what its tasks lose on the card.
    func testARowOfAnAppWithoutScreenshotsSaysSo() async throws {
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        AppLocalization.shared.setSelection(.polish)
        ScreenshotSwitches.shared.follow(settings)
        defer { ScreenshotSwitches.shared.follow(AppSettings(defaults: nil)) }
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HG_RENDERS"] ?? root.path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let model = model()
        mac.answers = [11: [.allowed]]
        run(Self.notes, 11)
        for app in [Self.notes, Self.mail, Self.calendar] {
            model.add(url(app))
            await settled(model)
        }
        known[Self.calendar.id] = nil // No longer on this Mac: it has no tasks, so no card either.
        model.refresh()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 456, height: 520), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = SettingsTheme.nsCanvas
        window.contentView = NSHostingView(rootView: Form { TaskAppsView(model: model, pickApp: { nil }) }.settingsForm()
            .background(SettingsTheme.canvas).tint(Color.uiAccent).followsLook())
        window.setContentSize(NSSize(width: 456, height: 520))
        func rows() async throws -> [String] {
            AccessibleTexts.enable(true)
            _ = AccessibleTexts.all(in: window)
            for _ in 0..<4 {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            return AccessibleTexts.all(in: window).filter { $0.contains(L10n.tr("tasks.apps.no_screenshots")) }
        }

        var shown = try await rows()
        XCTAssertEqual(shown, [], "nobody has the switch")
        for app in [Self.mail, Self.calendar] { settings.appsWithoutScreenshots.set(true, app.id.uppercased(), name: app.name) }
        shown = try await rows()
        XCTAssertEqual(shown.count, 1, "\(shown)")
        XCTAssertTrue(shown.first?.hasPrefix("Mail") == true, "the window follows the switch: \(shown)")
        for (language, tag) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            AppLocalization.shared.setSelection(language)
            shown = try await rows()
            XCTAssertEqual(shown.count, 1, tag)
            XCTAssertTrue(window.uiDebugSnapshot(to: folder.appendingPathComponent("aplikacje-bez-zrzutow-\(tag).png")).hasPrefix("window "))
        }
        AppLocalization.shared.setSelection(.polish)
        settings.appsWithoutScreenshots = AppsWithoutScreenshots(saved: 5)
        shown = try await rows()
        XCTAssertEqual(shown.count, 2, "without a readable list no task has pictures")
    }

    /// Every view of the chosen design in both languages, in the smallest Settings window. Pictures go to `HG_RENDERS`.
    func testEveryStateOnScreen() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HG_RENDERS"] ?? root.path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let access = MCPAccess(storage: MemoryStorage(), supportedProjects: [.all])
        let directory = root.appending(path: "m", directoryHint: .isDirectory), polka = root.appending(path: "polka")
        let skills = SkillLibraryStore(root: root.appending(path: "skills"), keychain: FakeSkillIntegrityKeychain())
        let model = model(), older = self.model(needsCheck: false, storage: AllowedAppsStorage(read: { .none }, write: { _ in true }, delete: { true }, isBlocked: { false }, block: {}, unblock: { true }))

        func look(_ name: String, _ model: TaskApps, _ keys: [String], not absent: [String] = [], named: [String] = []) async throws {
            let connections = MCPConnections(access: access, taskApps: model) {
                MCPServer(directory: directory, access: access, trust: .controlled(requirement: nil), shelf: NoteArchive(root: polka), skills: skills, onCard: $0)
            }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 456, height: 620), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.appearance = NSAppearance(named: .darkAqua)
            window.backgroundColor = SettingsTheme.nsCanvas
            window.contentView = NSHostingView(rootView: MCPConnectionsView(connections: connections, pickApp: { nil })
                .background(SettingsTheme.canvas).tint(Color.uiAccent).followsLook())
            window.setContentSize(NSSize(width: 456, height: 620))
            for (language, tag) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
                AppLocalization.shared.setSelection(language)
                AccessibleTexts.enable(true)
                _ = AccessibleTexts.all(in: window)
                for _ in 0..<4 {
                    window.contentView?.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(25))
                }
                let shown = AccessibleTexts.all(in: window)
                for key in keys + ["tasks.apps.title", "tasks.apps.closed.title", "tasks.apps.closed.detail"] {
                    XCTAssertTrue(shown.contains { $0.contains(L10n.tr(key)) }, "\(name)-\(tag): \(key) in \(shown)")
                }
                for key in absent { XCTAssertFalse(shown.contains { $0 == L10n.tr(key) || $0.contains(", " + L10n.tr(key)) }, "\(name)-\(tag): \(key) in \(shown)") }
                // Buttons say which app they are for.
                for app in model.apps { XCTAssertTrue(shown.contains(L10n.format("tasks.apps.remove.named", app.name)), "\(name)-\(tag): \(app.name) in \(shown)") }
                for app in named { XCTAssertTrue(shown.contains(L10n.format("tasks.apps.check.named", app)), "\(name)-\(tag): \(app) in \(shown)") }
                XCTAssertTrue(window.uiDebugSnapshot(to: folder.appendingPathComponent("aplikacje-\(name)-\(tag).png")).hasPrefix("window "))
            }
            AppLocalization.shared.setSelection(.polish)
        }

        try await look("pusta", model, ["tasks.apps.empty.title", "tasks.apps.empty.detail", "tasks.apps.add"], not: ["tasks.apps.footer", "tasks.apps.all_unchecked"])
        for app in [Self.calendar, Self.mail] { model.add(url(app)) }
        try await look("niesprawdzone", model, ["tasks.apps.all_unchecked", "tasks.apps.unchecked", "tasks.apps.unchecked.detail", "tasks.apps.add"],
                       not: ["tasks.apps.empty.title", "tasks.apps.footer"], named: ["Kalendarz", "Mail"])
        mac.starts = [Self.mail.id: 21]
        mac.answers = [21: [.allowed], 22: [.denied]]
        press(model, Self.mail)
        await settled(model)
        run(Self.notes, 21)
        model.add(url(Self.notes))
        await settled(model)
        try await look("lista", model, ["tasks.apps.checked", "tasks.apps.unchecked", "tasks.apps.unchecked.detail", "tasks.apps.add", "tasks.apps.footer"],
                       not: ["tasks.apps.all_unchecked"], named: ["Kalendarz"])
        mac.starts[Self.calendar.id] = 22
        press(model, Self.calendar)
        await settled(model)
        try await look("macos-odmowil", model, ["tasks.apps.check.denied"], not: ["tasks.apps.unchecked.detail"], named: ["Kalendarz"])
        for (name, app, reason) in [("odmowa", Self.safari, "browser"), ("odmowa-http", Self.links, "web"), ("odmowa-strona", Self.page, "web_app")] {
            model.add(url(app))
            try await look(name, model, ["tasks.apps.refused.\(reason)", "tasks.apps.add.other"], not: ["tasks.apps.add"])
        }
        known[Self.mail.id] = InstalledApp(id: Self.mail.id, name: "Mail", fileName: "Mail", schemes: ["https"])
        known[Self.notes.id] = nil
        model.remove(Self.calendar.id)
        try await look("zamknieta-pozniej", model, ["tasks.apps.closed.sign", "tasks.apps.refused.web", "tasks.apps.missing"], not: ["tasks.apps.footer"])
        known[Self.notes.id] = Self.notes
        older.add(url(Self.notes))
        try await look("starszy-macos", older, ["tasks.apps.footer"], not: ["tasks.apps.checked", "tasks.apps.unchecked", "tasks.apps.check"])

        known[Self.mail.id] = Self.mail
        model.remove(Self.notes.id)
        mac.running[Self.notes.id] = []
        run(Self.notes, 33, from: root.appending(path: "AppTranslocation/Notes.app"))
        model.add(url(Self.notes))
        press(model, Self.notes)
        await settled(model)
        try await look("inne-miejsce", model, ["tasks.apps.check.other_copy"], named: ["Notatki"])
        let file = root.appending(path: "mcp-task-apps.json")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path) }
        XCTAssertFalse(model.list.setChecked(false, for: Self.mail.id))
        try await look("niezapisana", model, ["tasks.apps.not_saved"])
    }

    /// The window has a text for every reason, and it is the one of the chosen design.
    func testEveryReasonHasItsText() {
        let texts = ClosedApps.Reason.allCases.map { L10n.tr($0.detailKey) }
        XCTAssertEqual(Set(texts).count, ClosedApps.Reason.allCases.count)
        for (reason, text) in zip(ClosedApps.Reason.allCases, texts) { XCTAssertNotEqual(text, reason.detailKey) }
        XCTAssertEqual(SettingsSection.agents.subtitle, "Kto może korzystać z Hyperglide i co może.")
        XCTAssertEqual(L10n.tr("tasks.apps.check.other_copy", language: .polish), "Aplikacja działa z innego miejsca. Zamknij ją i sprawdź ponownie.")
        XCTAssertEqual(L10n.tr("tasks.apps.check.other_copy", language: .english), "The app is running from a different location. Quit it and check again.")
        XCTAssertEqual(L10n.tr("tasks.apps.missing", language: .polish), "Nie można odnaleźć aplikacji")
        XCTAssertEqual(L10n.tr("tasks.apps.missing", language: .english), "Can’t locate the app")
    }
}
