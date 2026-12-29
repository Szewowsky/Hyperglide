import os
import XCTest
@testable import GlideCore

/// A Mac with the apps a test puts on it, and the file with the list. Nothing here is installed or started.
final class ControlledApps: @unchecked Sendable {
    static let notes = InstalledApp(id: "com.apple.Notes", name: "Notatki", fileName: "Notes", schemes: ["applenotes", "notes"])
    static let mail = InstalledApp(id: "com.apple.mail", name: "Poczta", fileName: "Mail", schemes: ["mailto", "message"])
    static let safari = InstalledApp(id: "com.apple.Safari", name: "Safari", fileName: "Safari", schemes: ["http", "https", "file"])

    private let lock = NSLock()
    private var apps: [String: InstalledApp] = [:]
    private var saved: MCPStored = .none
    private var refusals: Set<String> = []
    private var blocked = false
    /// While an app is being read, away from the lock.
    var onRead: (@Sendable (String) -> Void)?

    init(_ apps: [InstalledApp] = [notes, mail, safari]) { apps.forEach(install) }

    func install(_ app: InstalledApp) { lock.withLock { apps[app.id.lowercased()] = app } }
    func uninstall(_ id: String) { lock.withLock { apps[id.lowercased()] = nil } }
    /// "write", "delete", "block" and "unblock" stop working.
    func refuse(_ what: Set<String>) { lock.withLock { refusals = what } }
    var file: MCPStored {
        get { lock.withLock { saved } }
        set { lock.withLock { saved = newValue } }
    }
    var isBlocked: Bool { lock.withLock { blocked } }
    var text: String { if case .data(let data) = file { String(decoding: data, as: UTF8.self) } else { "" } }

    /// The app starts.
    func list(needsCheck: Bool = true) -> AllowedApps {
        AllowedApps(storage: AllowedAppsStorage(read: { self.file }, write: { data in
            self.lock.withLock {
                guard !self.refusals.contains("write") else { return false }
                self.saved = .data(data)
                return true
            }
        }, delete: {
            self.lock.withLock {
                guard !self.refusals.contains("delete") else { return false }
                self.saved = .none
                return true
            }
        }, isBlocked: { self.isBlocked }, block: {
            self.lock.withLock { if !self.refusals.contains("block") { self.blocked = true } }
        }, unblock: {
            self.lock.withLock {
                guard !self.refusals.contains("unblock") else { return !self.blocked }
                self.blocked = false
                return true
            }
        }), needsCheck: needsCheck) { id in
            self.onRead?(id)
            return self.lock.withLock { self.apps[id.lowercased()].map { ($0, "/\($0.fileName).app") } }
        }
    }
}

final class ClosedAppsTests: XCTestCase {
    private func reason(_ id: String, _ schemes: Set<String> = [], on mac: [InstalledApp] = []) -> ClosedApps.Reason? {
        ClosedApps.reason(for: InstalledApp(id: id, name: "X", fileName: "X", schemes: schemes)) { id in mac.first { $0.id.lowercased() == id.lowercased() } }
    }

    /// Every app the contract names, section 11, with the betas its maker gives another identifier.
    func testEveryGroupOfTheContract() {
        let groups: [(ClosedApps.Reason, [String])] = [
            (.agent, ["app.hyperglide.mac", "com.t3tools.t3code", "com.anthropic.claudefordesktop", "com.anthropic.claudefordesktop.artifact-app.d2ad", "com.openai.codex",
                      "com.raycast.agents", "com.stablyai.orca", "app.openbot.desktop", "com.anysphere.sand", "com.todesktop.230313mzl4w4u92", "co.anysphere.cursor.nightly", "com.exafunction.windsurf", "com.exafunction.windsurfNext",
                      "com.google.antigravity", "com.google.antigravity-ide", "dev.kiro.desktop", "ai.opencode.desktop", "ai.opencode.desktop.beta", "ai.opencode.desktop.dev"]),
            (.terminal, KnownApps.terminalBundleIDs.sorted() + ["dev.warp.Warp-Dev", "dev.warp.WarpOss", "com.mitchellh.ghostty.debug"]),
            (.editor, ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.apple.dt.Xcode", "dev.zed.Zed", "dev.zed.Zed-Preview", "dev.zed.Zed-Nightly",
                       "com.jetbrains.intellij", "com.jetbrains.intellij.ce", "com.jetbrains.pycharm-EAP"]),
            (.browser, KnownApps.browserBundleIDs.sorted() + ["com.google.Chrome.beta", "com.brave.Browser.nightly", "com.microsoft.edgemac.Dev"]),
            (.system, ["com.apple.finder", "com.apple.systempreferences"]),
            (.passwords, ["com.apple.Passwords", "com.apple.keychainaccess", "com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop", "com.bitwarden.beta.desktop",
                          "com.dashlane.dashlanephonefinal", "com.lastpass.lastpassmacdesktop", "org.keepassxc.KeePassXC", "me.proton.pass.electron"]),
            (.automation, ["com.apple.ScriptEditor2", "com.apple.Automator", "com.apple.automator.Moja-Automatyzacja", "com.apple.shortcuts", "com.apple.shortcuts.droplet.A2C84EE9",
                           "com.raycast.macos", "com.stairways.keyboardmaestro.editor", "com.stairways.keyboardmaestro.engine", "org.pqrs.Karabiner-Elements.Settings",
                           "com.runningwithcrayons.Alfred", "com.runningwithcrayons.Alfred-Preferences", "com.hegenberg.BetterTouchTool", "com.hegenberg.BetterTouchTool-setapp",
                           "org.hammerspoon.Hammerspoon"]),
            (.remoteScreen, ["com.apple.ScreenContinuity", "com.apple.ScreenSharing", "com.teamviewer.TeamViewer", "com.teamviewer.TeamViewerQS", "com.philandro.anydesk", "com.microsoft.rdc.macos"]),
        ]
        for (group, ids) in groups {
            for id in ids {
                XCTAssertEqual(reason(id), group, id)
                XCTAssertEqual(reason(id.uppercased()), group, "macOS doesn't tell the case apart: \(id)")
                // Many of them open web pages as well. The user hears what the app is.
                XCTAssertEqual(reason(id, ["https"]), group, id)
            }
        }
    }

    func testAnyAppThatOpensWebAddressesIsClosed() {
        for schemes: Set<String> in [["http"], ["https"], ["downie", "HTTPS"]] { XCTAssertEqual(reason("com.charliemonroe.Downie-setapp", schemes), .web) }
        XCTAssertNil(reason("com.apple.mail", ["mailto", "message", "httpx"]))
    }

    func testAPageSavedAsAnApp() {
        let ego = InstalledApp(id: "com.citrolabs.ego.lite", name: "ego lite", fileName: "ego lite", schemes: ["http", "https"])
        for id in ["com.google.Chrome.app.okhffflamkgjjhgpfeonakpgfpdpfifm", "com.google.Chrome.canary.app.x", "com.apple.Safari.WebApp.8C5B2D7E", "com.microsoft.edgemac.app.x"] {
            XCTAssertEqual(reason(id), .webApp, id)
        }
        // A browser not known by its identifier is recognized by what it opens.
        XCTAssertEqual(reason("com.citrolabs.ego.lite.app.okhffflamkgjjhgpfeonakpgfpdpfifm", on: [ego]), .webApp)
        let nested = InstalledApp(id: "com.maker.app.browser", name: "B", fileName: "B", schemes: ["https"])
        XCTAssertEqual(reason("com.maker.app.browser.app.x", on: [nested]), .webApp)
        // Nobody knows its browser any more. Its own bundle does.
        let orphan = "com.citrolabs.ego.lite.app.sample"
        XCTAssertEqual(ClosedApps.reason(for: InstalledApp(id: orphan, name: "P", fileName: "P", isWebApp: true)) { _ in nil }, .webApp)
        // Only a browser's page. An ordinary identifier may have the same word.
        let editor = InstalledApp(id: "com.maker", name: "E", fileName: "E")
        XCTAssertNil(reason("com.maker.app.notes", on: [editor]))
    }

    func testOrdinaryAppsAreNotClosedByASimilarIdentifier() {
        for id in ["com.apple.Notes", "com.apple.mail", "com.apple.iCal", "com.apple.TextEdit", "com.apple.FinalCutApp", "notion.id", "com.tinyspeck.slackmacgap",
                   "com.apple.finderly", "com.microsoft.Word", "com.openai.codexbar", "com.steipete.codexbar", "org.pqrsoft.app", "com.raycaster.game"] {
            XCTAssertNil(reason(id), id)
        }
    }
}

final class AllowedAppsTests: XCTestCase {
    private typealias State = AllowedApps.App.State
    private func states(_ list: AllowedApps) -> [String: State] { Dictionary(uniqueKeysWithValues: list.apps.map { ($0.id, $0.state) }) }
    private func id(_ list: AllowedApps, _ name: String) -> String? { if case .app(let app, _) = list.match(name) { app.id } else { nil } }

    func testStartsEmptyAndTheChoiceAndTheCheckOutliveARestart() {
        let mac = ControlledApps()
        var list = mac.list()
        XCTAssertEqual(list.apps, [])
        XCTAssertEqual(mac.file, .none, "nothing is written by looking")
        XCTAssertEqual(list.add(ControlledApps.mail), .added)
        XCTAssertEqual(list.add(ControlledApps.notes), .added)
        XCTAssertTrue(list.setChecked(true, for: "com.apple.Notes", at: "/Notes.app"))
        for _ in 0..<2 {
            XCTAssertEqual(list.apps, [.init(id: "com.apple.mail", name: "Poczta", state: .unchecked), .init(id: "com.apple.Notes", name: "Notatki", state: .ready)])
            // Added again it stays as it is, once.
            XCTAssertEqual(list.add(ControlledApps.notes), .added)
            list = mac.list()
        }
        XCTAssertTrue(list.remove("com.apple.Notes"))
        XCTAssertEqual(mac.list().apps.map(\.id), ["com.apple.mail"])
        XCTAssertEqual(list.add(ControlledApps.notes), .added)
        XCTAssertEqual(states(list)["com.apple.Notes"], .unchecked, "removed and added again, it has to be checked again")
    }

    func testClosedAppsCannotBeAddedNorWorkWhenWrittenIntoTheFile() {
        let finder = InstalledApp(id: "com.apple.finder", name: "Finder", fileName: "Finder"), terminal = InstalledApp(id: "com.apple.Terminal", name: "Terminal", fileName: "Terminal")
        let mac = ControlledApps([ControlledApps.notes, ControlledApps.safari, finder, terminal])
        let list = mac.list()
        for (app, reason) in [(ControlledApps.safari, ClosedApps.Reason.browser), (finder, .system), (terminal, .terminal)] { XCTAssertEqual(list.add(app), .closed(reason)) }
        XCTAssertEqual(list.apps, [])
        XCTAssertEqual(mac.file, .none)

        let ids = ["com.apple.Safari", "com.apple.finder", "COM.APPLE.TERMINAL", "com.apple.Notes"]
        mac.file = .data(Data(#"{"version":1,"apps":[\#(ids.map { #"{"id":"\#($0)","name":"Notatki","checkedPath":"/Notes.app"}"# }.joined(separator: ","))]}"#.utf8))
        for needsCheck in [true, false] {
            let byHand = mac.list(needsCheck: needsCheck)
            XCTAssertEqual(byHand.apps.map(\.state), [.closed(.browser), .closed(.system), .closed(.terminal), .ready])
            for name in ids.dropLast() + ["Safari", "Finder", "terminal"] { XCTAssertEqual(byHand.match(name), .refused([byHand.apps[3]]), name) }
            // The name is the app's own, never the one in the file.
            XCTAssertEqual(id(byHand, "Notatki"), "com.apple.Notes")
        }
    }

    /// Without restarting Hyperglide: an update of the app gave it web addresses, or it is gone.
    func testAnAppClosedOrRemovedLaterIsRefused() {
        let mac = ControlledApps(), list = mac.list()
        XCTAssertEqual(list.add(ControlledApps.notes), .added)
        XCTAssertTrue(list.setChecked(true, for: "com.apple.Notes", at: "/Notes.app"))
        XCTAssertEqual(id(list, "Notes"), "com.apple.Notes")
        mac.install(InstalledApp(id: "com.apple.Notes", name: "Notatki", fileName: "Notes", schemes: ["notes", "https"]))
        XCTAssertEqual(states(list), ["com.apple.Notes": .closed(.web)])
        XCTAssertEqual(list.match("Notes"), .refused([]))
        mac.uninstall("com.apple.Notes")
        XCTAssertEqual(list.apps, [.init(id: "com.apple.Notes", name: "Notatki", state: .missing)])
        XCTAssertEqual(list.match("com.apple.Notes"), .refused([]))
        mac.install(ControlledApps.notes)
        XCTAssertEqual(id(list, "Notes"), "com.apple.Notes")
    }

    func testTheLastReadChecksTheBundleAgainAtTheSamePath() {
        let notes = ControlledApps.notes, mail = ControlledApps.mail
        let mac = ControlledApps(), list = mac.list(needsCheck: false)
        XCTAssertEqual(list.add(notes), .added)
        XCTAssertEqual(list.add(mail), .added)
        for replacement: InstalledApp? in [nil, InstalledApp(id: notes.id, name: notes.name, fileName: notes.fileName, schemes: ["https"])] {
            mac.install(notes)
            mac.onRead = { [weak mac] id in
                guard id == mail.id else { return }
                if let replacement { mac?.install(replacement) } else { mac?.uninstall(notes.id) }
            }
            XCTAssertEqual(list.match(notes.name), .refused([.init(id: mail.id, name: mail.name, state: .ready)]))
        }
    }

    func testAnAppIsNamedInThreeWaysAndNeverNearly() {
        let mac = ControlledApps(), list = mac.list(needsCheck: false)
        for app in [ControlledApps.notes, ControlledApps.mail] { XCTAssertEqual(list.add(app), .added) }
        for name in ["Notes", "notes", "NOTATKI", "notatki", "com.apple.Notes", "COM.apple.notes"] { XCTAssertEqual(id(list, name), "com.apple.Notes", name) }
        for name in ["Note", "Notat", "Notatk", "Notes 2", "Notes.app", "", " ", "com.apple", "Safari", "Poczta Notatki"] { XCTAssertEqual(list.match(name), .refused(list.apps), name) }
        // One spelling of a letter with a mark or another.
        XCTAssertEqual(list.add(InstalledApp(id: "pl.zolw", name: "Żółw", fileName: "Zolw")), .added)
        mac.install(InstalledApp(id: "pl.zolw", name: "Żółw", fileName: "Zolw"))
        XCTAssertEqual(id(list, "żółw".decomposedStringWithCanonicalMapping), "pl.zolw")
    }

    func testANameOfTwoAppsIsRefused() {
        let other = InstalledApp(id: "com.ktos.notes", name: "Notes", fileName: "Notatnik")
        let mac = ControlledApps([ControlledApps.notes, other]), list = mac.list()
        for app in [ControlledApps.notes, other] { XCTAssertEqual(list.add(app), .added) }
        XCTAssertTrue(list.setChecked(true, for: "com.apple.Notes", at: "/Notes.app"))
        // Also while only one of them may be used.
        for _ in 0..<2 {
            XCTAssertEqual(list.match("notes"), .refused(list.apps.filter { $0.state == .ready }))
            XCTAssertEqual(id(list, "Notatki"), "com.apple.Notes")
            XCTAssertEqual(id(list, "com.apple.Notes"), "com.apple.Notes")
            XCTAssertTrue(list.setChecked(true, for: other.id, at: "/Notatnik.app"))
        }
        XCTAssertEqual(id(list, "Notatnik"), other.id)
        XCTAssertTrue(list.remove(other.id))
        XCTAssertEqual(id(list, "notes"), "com.apple.Notes", "only the list counts, not everything on the Mac")
    }

    func testFromMacOS273AnAppIsUsedOnlyAfterACheckAndALaterRefusalTakesItBack() {
        let mac = ControlledApps(), older = mac.list(needsCheck: false)
        XCTAssertEqual(older.add(ControlledApps.notes), .added)
        XCTAssertEqual(states(older), ["com.apple.Notes": .ready], "one consent of macOS covers every app")
        // The same list after an update of macOS.
        let list = mac.list()
        XCTAssertEqual(states(list), ["com.apple.Notes": .unchecked])
        XCTAssertEqual(list.match("Notes"), .refused([]))
        XCTAssertTrue(list.setChecked(true, for: "com.apple.notes", at: "/Notes.app"))
        XCTAssertEqual(id(list, "Notes"), "com.apple.Notes")
        XCTAssertTrue(list.setChecked(false, for: "com.apple.Notes"))
        XCTAssertEqual(list.match("Notes"), .refused([]))
        XCTAssertEqual(states(mac.list()), ["com.apple.Notes": .unchecked])
        XCTAssertTrue(list.setChecked(true, for: "com.apple.mail", at: "/Mail.app"))
        XCTAssertEqual(list.apps.map(\.id), ["com.apple.Notes"], "a check never adds an app")
    }

    // MARK: The file

    func testADamagedOrNewerFileAllowsNothing() {
        let mac = ControlledApps(), list = mac.list()
        XCTAssertEqual(list.add(ControlledApps.notes), .added)
        XCTAssertTrue(list.setChecked(true, for: "com.apple.Notes", at: "/Notes.app"))
        let good = mac.text
        XCTAssertEqual(mac.list().apps.map(\.state), [.ready])
        let entry = #"{"checkedPath":"/Notes.app","id":"com.apple.Notes","name":"Notatki"}"#
        XCTAssertEqual(good, #"{"apps":[\#(entry)],"version":1}"#)
        for bad in ["", "null", "[]", "{}", "*", String(good.dropLast()), good.replacingOccurrences(of: "1}", with: "2}"), good.replacingOccurrences(of: "1}", with: "0}"),
                    #"{"version":1}"#, #"{"version":1,"apps":"*"}"#, #"{"version":1,"apps":[{"id":"com.apple.Notes"}]}"#, #"{"version":1,"apps":[{"id":"","name":"","checkedPath":"/Notes.app"}]}"#,
                    #"{"version":1,"apps":[\#(entry),\#(entry.replacingOccurrences(of: "Notes", with: "NOTES"))]}"#] {
            mac.file = .data(Data(bad.utf8))
            let list = mac.list(needsCheck: false)
            XCTAssertEqual(list.apps, [], bad)
            XCTAssertEqual(list.match("Notes"), .refused([]), bad)
            XCTAssertEqual(mac.file, .data(Data(bad.utf8)), "left alone until the user changes the list")
        }
        mac.file = .failed
        XCTAssertEqual(mac.list().apps, [])
    }

    func testWhatCannotBeSavedGivesNothingAndWhatIsTakenAwayDoesNotComeBack() {
        let mac = ControlledApps(), list = mac.list()
        for app in [ControlledApps.notes, ControlledApps.mail] { XCTAssertEqual(list.add(app), .added) }
        XCTAssertTrue(list.setChecked(true, for: "com.apple.Notes", at: "/Notes.app"))
        XCTAssertTrue(list.remove("com.apple.mail"))
        mac.refuse(["write", "delete"])
        XCTAssertEqual(list.add(ControlledApps.mail), .notSaved)
        XCTAssertEqual(list.apps.map(\.id), ["com.apple.Notes"])
        mac.refuse([])
        XCTAssertEqual(list.add(ControlledApps.mail), .added)
        mac.refuse(["write", "delete"])
        XCTAssertFalse(list.setChecked(true, for: "com.apple.mail", at: "/Mail.app"))
        XCTAssertEqual(states(list)["com.apple.mail"], .unchecked)
        mac.refuse(["write"])
        XCTAssertFalse(list.setChecked(false, for: "com.apple.Notes"))
        XCTAssertEqual(states(list)["com.apple.Notes"], .unchecked, "at once")
        XCTAssertEqual(mac.list().apps, [], "the old list can't bring it back")
        XCTAssertFalse(list.remove("com.apple.Notes"))
        XCTAssertEqual(list.apps.map(\.id), ["com.apple.mail"])
        mac.refuse([])
        XCTAssertTrue(list.setChecked(true, for: "com.apple.mail", at: "/Mail.app"))
        XCTAssertEqual(states(mac.list()), ["com.apple.mail": .ready], "the next save that works has everything")
    }

    /// Neither the new list nor the lack of one reaches the disk.
    func testWhatIsTakenAwayStaysAwayAfterARestartAlsoWhenTheFileCannotBeChanged() {
        let changes: [(String, (AllowedApps) -> Bool)] = [("a refusal", { $0.setChecked(false, for: "com.apple.Notes") }), ("a removal", { $0.remove("com.apple.Notes") })]
        for (name, takeAway) in changes {
            let mac = ControlledApps(), list = mac.list()
            for app in [ControlledApps.notes, ControlledApps.mail] {
                XCTAssertEqual(list.add(app), .added)
                XCTAssertTrue(list.setChecked(true, for: app.id, at: "/\(app.fileName).app"))
            }
            let old = mac.file
            mac.refuse(["write", "delete"])
            XCTAssertFalse(takeAway(list), name)
            XCTAssertEqual(mac.file, old, "the disk still says otherwise")
            for _ in 0..<2 { XCTAssertEqual(mac.list().match("Notes"), .refused([]), name) }
            // The disk works again: the old list is gone for good, and a new one counts.
            mac.refuse([])
            XCTAssertEqual(mac.list().apps, [], name)
            let later = mac.list()
            XCTAssertEqual(later.apps, [], name)
            XCTAssertFalse(mac.isBlocked, name)
            XCTAssertEqual(later.add(ControlledApps.mail), .added)
            XCTAssertEqual(mac.list().apps.map(\.id), ["com.apple.mail"], name)
        }
    }

    func testAListThatWasNotSavedIsSavedByTheNextTryAndAGrantThatWasNotSavedBlocksNothing() {
        let mac = ControlledApps(), list = mac.list()
        for app in [ControlledApps.notes, ControlledApps.mail] { XCTAssertEqual(list.add(app), .added) }
        mac.refuse(["write", "delete"])
        XCTAssertFalse(list.setChecked(true, for: "com.apple.Notes", at: "/Notes.app"))
        XCTAssertFalse(mac.isBlocked, "the saved list is still the right one")
        XCTAssertFalse(list.isUnsaved)
        XCTAssertEqual(mac.list().apps.count, 2)
        XCTAssertFalse(list.remove("com.apple.Notes"))
        XCTAssertTrue(mac.isBlocked)
        XCTAssertTrue(list.isUnsaved)
        XCTAssertFalse(list.saveAgain())
        mac.refuse(["unblock"])
        XCTAssertFalse(list.saveAgain(), "a list that won't count after a restart isn't saved")
        mac.refuse([])
        XCTAssertTrue(list.saveAgain())
        XCTAssertFalse(list.isUnsaved)
        XCTAssertFalse(mac.isBlocked)
        XCTAssertEqual(mac.list().apps.map(\.id), ["com.apple.mail"])
    }

    /// The user is faster than the disk: `match` waits for a bundle, meanwhile the list changes, and only then it goes on.
    func testAChangeWhileAnAppIsBeingReadCounts() {
        let changes: [(String, @Sendable (AllowedApps, ControlledApps) -> Void)] = [
            ("removed", { list, _ in list.remove("com.apple.Notes") }),
            ("refused by macOS", { list, _ in list.setChecked(false, for: "com.apple.Notes") }),
            ("another of the same name", { list, mac in
                let other = InstalledApp(id: "com.ktos.notes", name: "Notes", fileName: "Notatnik")
                mac.install(other)
                _ = list.add(other)
            }),
        ]
        for (name, change) in changes {
            let mac = ControlledApps(), list = mac.list()
            XCTAssertEqual(list.add(ControlledApps.notes), .added)
            XCTAssertTrue(list.setChecked(true, for: "com.apple.Notes", at: "/Notes.app"))
            let started = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0), once = Counter(), done = expectation(description: name)
            mac.onRead = { _ in
                guard once.add() == 1 else { return }
                started.signal()
                goOn.wait()
            }
            let answer = Answer()
            Thread.detachNewThread {
                answer.value = list.match("Notes")
                done.fulfill()
            }
            XCTAssertEqual(started.wait(timeout: .now() + 10), .success)
            change(list, mac)
            goOn.signal()
            wait(for: [done], timeout: 10)
            guard case .refused(let allowed)? = answer.value else { XCTFail("\(name): \(String(describing: answer.value))"); continue }
            XCTAssertEqual(allowed, list.apps.filter { $0.state == .ready }, name)
        }
    }

    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var match: AllowedApps.Match?
        var value: AllowedApps.Match? {
            get { lock.withLock { match } }
            set { lock.withLock { match = newValue } }
        }
    }

    func testAChangeIsReportedOnce() {
        let list = ControlledApps().list(), count = Counter()
        list.onChange = { _ = count.add() }
        XCTAssertEqual(list.add(ControlledApps.notes), .added)
        XCTAssertEqual(list.add(ControlledApps.notes), .added)
        XCTAssertTrue(list.setChecked(true, for: "com.apple.Notes", at: "/Notes.app"))
        XCTAssertEqual(list.add(ControlledApps.safari), .closed(.browser))
        XCTAssertTrue(list.remove("com.apple.Notes"))
        XCTAssertTrue(list.remove("com.apple.Notes"))
        XCTAssertEqual(count.value, 3)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        @discardableResult
        func add() -> Int { lock.withLock { count += 1; return count } }
    }
}

final class AllowedAppsReaderTests: XCTestCase {
    func testTimedOutReadKeepsNoOtherRequests() async throws {
        final class Token: Sendable {}
        let reader = AllowedAppsReader(ControlledApps().list(), limit: 0.1)
        let disk = DispatchSemaphore(value: 0)
        defer { disk.signal() }
        let first = await reader.read { _ in disk.wait(timeout: .now() + 5) == .success }
        XCTAssertNil(first)
        weak var retained: Token?
        do {
            let item = Token()
            retained = item
            let second = await reader.read { [item] _ in ObjectIdentifier(item) }
            XCTAssertNil(second)
        }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(retained)
    }

    func testOnlyOneReadUntilTheDiskAnswersAgain() async throws {
        let reader = AllowedAppsReader(ControlledApps().list(), limit: 0.1)
        let disk = DispatchSemaphore(value: 0)
        defer { disk.signal() }
        let first = await reader.read { _ in disk.wait(timeout: .now() + 5) == .success }
        XCTAssertNil(first)
        let begun = ContinuousClock.now
        for _ in 0..<10 {
            let next = await reader.read { _ in XCTFail("No work behind a blocked read"); return true }
            XCTAssertNil(next)
        }
        XCTAssertLessThan(begun.duration(to: .now), .milliseconds(100))
        disk.signal()
        for _ in 0..<100 {
            if await reader.read({ _ in true }) == true { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Reader stayed busy after the disk answered")
    }
}
