import AppKit
import GlideCore
import SwiftUI
import XCTest
@testable import Glide

/// The window shown when the settings can't be read: its words, buttons and pictures. It never goes on screen here.
@MainActor
final class SettingsProblemWindowTests: XCTestCase {
    private var log: [String] = []
    private var announcements: [String] = []

    override func setUp() async throws { usePolishInterface() }
    override func tearDown() async throws { AccessibleTexts.enable(false) }

    private let copy = URL(fileURLWithPath: "/nowhere/copy.plist")

    private func problem(_ kind: SettingsProblem.Kind = .unread(keys: ["model"]), earlier: Bool = false, survived: Bool = false,
                         copied: Bool = true, copyIsDamaged: Bool? = nil) -> SettingsProblem {
        SettingsProblem(kind: kind, isEarlierName: earlier, survivedRestart: survived, copy: copied ? copy : nil, copyIsDamaged: copyIsDamaged)
    }

    private let pendingNew = SettingsGuard.PendingSave.newSettings(id: "fresh-1")
    private let pendingKeep = SettingsGuard.PendingSave.keepPrevious(expectedKeys: ["model"])

    private func controller(_ problem: SettingsProblem,
                            newSettings: SettingsGuard.NewSettings? = nil,
                            keepPrevious: SettingsGuard.NewSettings? = nil,
                            confirmSave: @escaping @MainActor (SettingsGuard.PendingSave) -> SettingsGuard.SaveConfirmation = { _ in .confirmed },
                            relaunchFails: Bool = false,
                            agrees: Bool = true,
                            uptime: @escaping @MainActor () -> TimeInterval = { 0 },
                            sleep: @escaping @MainActor (TimeInterval) async -> Void = { _ in }) -> SettingsProblemWindowController {
        log = []
        announcements = []
        let resolvedNew = newSettings ?? .waiting(pendingNew)
        let resolvedKeep = keepPrevious ?? .waiting(pendingKeep)
        return SettingsProblemWindowController(
            problem: problem,
            newSettings: { self.log.append("new settings"); return resolvedNew },
            keepPrevious: { self.log.append("keep previous"); return resolvedKeep },
            confirmSave: confirmSave,
            relaunch: {
                self.log.append("relaunch")
                if relaunchFails { throw CocoaError(.fileNoSuchFile) }
            },
            quit: { self.log.append("quit") },
            reveal: { self.log.append("reveal \($0.lastPathComponent)") },
            confirm: { _, _, answer in self.log.append("ask"); answer(agrees) },
            announce: { self.announcements.append($0) },
            uptime: uptime,
            sleep: sleep)
    }

    private func settle(_ window: NSWindow) async throws {
        for _ in 0..<3 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func texts(_ controller: SettingsProblemWindowController) async throws -> [String] {
        AccessibleTexts.enable(true)
        _ = AccessibleTexts.all(in: controller.window)
        try await settle(controller.window)
        return AccessibleTexts.all(in: controller.window)
    }

    // MARK: Words

    func testEveryProblemSaysWhatHappenedAndWhatToDo() async throws {
        let title = "Nie mogę odczytać Twoich ustawień.\nNic nie zostało zmienione."
        let always = [title, "Spróbuj ponownie", "Zamknij", "Pokaż kopię"], new = "Zacznij od nowych ustawień"
        for (problem, expected, offersNew) in [
            (problem(), "Spróbuj ponownie. Jeśli to nie pomoże, uruchom Maca ponownie.", false),
            (problem(survived: true), "Ponowne uruchomienie Maca nie pomogło. Możesz zacząć od nowych ustawień.", true),
            (problem(.damaged), "Plik ustawień jest uszkodzony", true),
            (problem(.damaged, earlier: true), "z poprzedniej wersji", true),
            (problem(.damaged, copied: false), "Nie udało się utworzyć kopii. Bez niej ustawienia zostaną bez zmian.", true),
        ] {
            let shown = try await texts(controller(problem))
            for text in always + [expected] { XCTAssertTrue(shown.contains { $0.contains(text) }, "\(text) in \(shown)") }
            XCTAssertEqual(shown.contains(new), offersNew, "\(shown)")
        }

        let lostPL = try await texts(controller(problem(.newSettingsLost)))
        for text in [
            "Nowe ustawienia się nie zapisały.\nmacOS oddał poprzednie.",
            "Zgody i prywatność ustawię ostrzej, resztę zostawię.",
            "Zostaw poprzednie", "Zacznij od nowych ustawień", "Pokaż kopię", "Zamknij",
        ] {
            XCTAssertTrue(lostPL.contains { $0.contains(text) }, "\(text) in \(lostPL)")
        }
        XCTAssertFalse(lostPL.contains { $0.contains("Nic nie zostało zmienione") })

        AppLocalization.shared.setSelection(.english)
        let shownEN = try await texts(controller(problem()))
        for text in [
            "I can't read your settings.\nNothing was changed.",
            "Try again. If that doesn't help, restart your Mac.",
            "Try again", "Close", "Show copy",
        ] {
            XCTAssertTrue(shownEN.contains { $0.contains(text) }, "\(text) in \(shownEN)")
        }
        let lostEN = try await texts(controller(problem(.newSettingsLost)))
        for text in [
            "Your new settings weren't saved.\nmacOS returned the previous ones.",
            "I'll use stricter consent and privacy settings and keep the rest.",
            "Keep previous", "Start with new settings", "Show copy", "Close",
        ] {
            XCTAssertTrue(lostEN.contains { $0.contains(text) }, "\(text) in \(lostEN)")
        }
    }

    func testTheQuestionSaysWhatStaysAndThatPrivacyIsStricter() throws {
        for isEarlierName in [false, true] {
            let alert = SettingsProblemWindowController.makeQuestion(isEarlierName: isEarlierName)
            XCTAssertEqual(alert.messageText, "Zacząć od nowych ustawień?")
            XCTAssertTrue(alert.informativeText.contains("Obecne ustawienia zostaną zastąpione. Zachowam kopię pliku, klucze API w Pęku kluczy i Półkę."))
            XCTAssertTrue(alert.informativeText.contains("Ponownie zapytam o zgody i włączę bardziej restrykcyjne ustawienia prywatności."))
            XCTAssertEqual(alert.informativeText.contains("Nie przeniosę ustawień ani kluczy API z poprzedniej wersji."), isEarlierName)
            XCTAssertEqual(alert.buttons.map(\.title), ["Anuluj", "Zacznij od nowych ustawień"])
            XCTAssertEqual(alert.buttons.map(\.keyEquivalent), ["\u{1b}", ""], "Return clears nothing")
        }
        AppLocalization.shared.setSelection(.english)
        for isEarlierName in [false, true] {
            let alert = SettingsProblemWindowController.makeQuestion(isEarlierName: isEarlierName)
            XCTAssertTrue(alert.informativeText.contains("Your current settings will be replaced. I'll keep a copy of the file, your API keys in Keychain and your Shelf."))
            XCTAssertTrue(alert.informativeText.contains("I'll ask for consent again and use stricter privacy settings."))
            XCTAssertEqual(alert.informativeText.contains("I won't import settings or API keys from the earlier version."), isEarlierName)
        }
    }

    // MARK: Buttons

    func testTryAgainStartsTheAppAnewAndCloseEndsIt() {
        var window = controller(problem())
        window.startAgain()
        XCTAssertEqual(log, ["relaunch", "quit"])

        window = controller(problem(), relaunchFails: true)
        window.startAgain()
        XCTAssertEqual(log, ["relaunch"], "it stays open")
        XCTAssertEqual(window.model.error, L10n.tr("settings_problem.error.relaunch"))

        window = controller(problem())
        window.showCopy()
        window.window.close()
        XCTAssertEqual(log, ["reveal copy.plist", "quit"])
    }

    /// There is no menu to do it here.
    func testCommandQDoesWhatCloseDoes() throws {
        UIQuitAction.handler = nil
        defer { UIQuitAction.handler = nil }
        let window = controller(problem())
        window.takeQuitShortcut()
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
                                                   context: nil, characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12))
        XCTAssertTrue(window.window.performKeyEquivalent(with: event))
        XCTAssertEqual(log, ["quit"])

        UIQuitAction.handler = nil
        let delegate = SettingsProblemDelegate(problem: problem(), settingsGuard: nil)
        withExtendedLifetime(delegate) { XCTAssertNotNil(UIQuitAction.handler, "the real window takes it") }
    }

    func testNewSettingsNeedAnOfferAndAYes() async {
        controller(problem()).askForNewSettings()
        XCTAssertEqual(log, [], "not before a restart of the Mac")
        controller(problem(.damaged), agrees: false).askForNewSettings()
        XCTAssertEqual(log, ["ask"])
        let survived = controller(problem(survived: true))
        survived.askForNewSettings()
        await survived.waitForSaveCompletion()
        XCTAssertEqual(log, ["ask", "new settings", "relaunch", "quit"])
        controller(problem(.damaged), newSettings: .lookAgain).askForNewSettings()
        XCTAssertEqual(log, ["ask", "new settings", "relaunch", "quit"])
    }

    func testAFailedNewStartSaysSoAndStays() async {
        for (result, error, stage) in [
            (SettingsGuard.NewSettings.noCopy, L10n.tr("settings_problem.error.copy"), SettingsProblemModel.Stage.problem),
            (.noNote, L10n.tr("settings_problem.error.note"), .problem), (.notAccepted, nil, .notAccepted),
        ] as [(SettingsGuard.NewSettings, String?, SettingsProblemModel.Stage)] {
            let window = controller(problem(.damaged), newSettings: result)
            window.askForNewSettings()
            XCTAssertEqual(log, ["ask", "new settings"])
            XCTAssertEqual(window.model.error, error)
            XCTAssertEqual(window.model.stage, stage)
        }
        let window = controller(problem(.damaged), relaunchFails: true)
        window.askForNewSettings()
        await window.waitForSaveCompletion()
        XCTAssertEqual(window.model.stage, .ready, "cleared already, so it no longer says nothing was changed")
    }

    func testWindowAfterNotAcceptedShowsTruthfulStateForBothEmptyReadAndReturnedPrevious() async throws {
        let mac = try FakeSettingsMac()
        defer { mac.remove() }
        mac.save(["model": "codex/gpt-6.3-astra", "astraClipConsent": true])
        try mac.writeToDisk()
        mac.returnsNothing = true
        guard case .problem = mac.guardian.check() else { return XCTFail("expected initial unread") }
        mac.bootSession = "boot-2"
        XCTAssertEqual(mac.guardian.startWithNewSettings(), .notAccepted)

        // When macOS STILL returns nothing, next launch shows .unread, NEVER "macOS returned the previous ones" or Keep previous.
        guard case let .problem(emptyNext) = mac.guardian.check() else { return XCTFail("expected unread after notAccepted") }
        XCTAssertNotEqual(emptyNext.kind, .newSettingsLost)
        let shownEmpty = try await texts(controller(emptyNext))
        XCTAssertFalse(shownEmpty.contains { $0.contains("macOS oddał poprzednie") }, "\(shownEmpty)")
        XCTAssertFalse(shownEmpty.contains("Zostaw poprzednie"), "\(shownEmpty)")

        // Once Mac restarts and returns the previous settings from disk, next launch shows .newSettingsLost with its own truthful text.
        mac.returnsNothing = false
        mac.loseMemoryToDisk()
        guard case let .problem(returnedNext) = mac.guardian.check() else { return XCTFail("expected newSettingsLost") }
        XCTAssertEqual(returnedNext.kind, .newSettingsLost)
        let shownReturned = try await texts(controller(returnedNext))
        XCTAssertFalse(shownReturned.contains { $0.contains("Nic nie zostało zmienione") }, "\(shownReturned)")
        XCTAssertFalse(shownReturned.contains { $0.contains("Ponowne uruchomienie Maca") }, "\(shownReturned)")
        XCTAssertTrue(shownReturned.contains { $0.contains("Nowe ustawienia się nie zapisały.") }, "\(shownReturned)")
        XCTAssertTrue(shownReturned.contains("Zostaw poprzednie"), "\(shownReturned)")
    }

    func testSavingStagePollsDiskWithFakeClockAndHandlesSuccessTimeoutAndClose() async throws {
        // 1. Inspect .saving UI directly (ProgressView, exact PL/EN text, only Close button).
        let staticSaving = controller(problem(.damaged))
        staticSaving.model.stage = .saving
        let savingTextsPL = try await texts(staticSaving)
        XCTAssertTrue(savingTextsPL.contains { $0.contains("Zapisuję ustawienia.") }, "\(savingTextsPL)")
        XCTAssertTrue(savingTextsPL.contains { $0.contains("Zwykle trwa to do 15 sekund.") }, "\(savingTextsPL)")
        XCTAssertEqual(savingTextsPL.filter { $0 == "Spróbuj ponownie" || $0 == "Pokaż kopię" || $0 == "Zacznij od nowych ustawień" }, [])
        XCTAssertTrue(savingTextsPL.contains("Zamknij"))

        AppLocalization.shared.setSelection(.english)
        let savingTextsEN = try await texts(staticSaving)
        XCTAssertTrue(savingTextsEN.contains { $0.contains("Saving your settings.") }, "\(savingTextsEN)")
        XCTAssertTrue(savingTextsEN.contains { $0.contains("This usually takes up to 15 seconds.") }, "\(savingTextsEN)")
        XCTAssertTrue(savingTextsEN.contains("Close"))
        AppLocalization.shared.setSelection(.polish)

        // 2. Disk confirms after 3 fake ticks (1.5 s simulated, zero real waiting).
        let mac = try FakeSettingsMac()
        defer { mac.remove() }
        mac.save(["model": "codex/gpt-6.3-astra", "astraClipConsent": true])
        try mac.damageFile()
        guard case let .problem(initial) = mac.guardian.check() else { return XCTFail("expected damaged") }

        var fakeClock: TimeInterval = 0
        var ticks = 0
        let savingWindow = SettingsProblemWindowController(
            problem: initial,
            newSettings: { mac.guardian.startWithNewSettings() },
            keepPrevious: { mac.guardian.keepPreviousSettings() },
            confirmSave: { mac.guardian.confirmSave($0) },
            relaunch: { self.log.append("relaunch") },
            quit: { self.log.append("quit") },
            reveal: { _ in },
            confirm: { _, _, answer in answer(true) },
            announce: { self.announcements.append($0) },
            uptime: { fakeClock },
            sleep: { step in
                fakeClock += step
                ticks += 1
                if ticks == 3 { try? mac.writeToDisk() }
            })
        log = []
        announcements = []
        savingWindow.askForNewSettings()
        XCTAssertEqual(savingWindow.model.stage, .saving)
        await savingWindow.waitForSaveCompletion()
        XCTAssertEqual(ticks, 3)
        XCTAssertEqual(log, ["relaunch", "quit"])
        XCTAssertTrue(mac.guardian.confirmNewSettings(), "note closed once disk confirmed")

        // 3. Timeout at 30 s without disk flush -> transitions to .notAccepted and note stays open.
        let mac2 = try FakeSettingsMac()
        defer { mac2.remove() }
        mac2.save(["model": "codex/gpt-6.3-astra", "astraClipConsent": true])
        try mac2.damageFile()
        guard case let .problem(initial2) = mac2.guardian.check() else { return XCTFail("expected damaged") }
        var timeoutClock: TimeInterval = 0
        let timeoutWindow = SettingsProblemWindowController(
            problem: initial2,
            newSettings: { mac2.guardian.startWithNewSettings() },
            keepPrevious: { mac2.guardian.keepPreviousSettings() },
            confirmSave: { mac2.guardian.confirmSave($0) },
            relaunch: { self.log.append("relaunch") },
            quit: { self.log.append("quit") },
            reveal: { _ in },
            confirm: { _, _, answer in answer(true) },
            announce: { self.announcements.append($0) },
            uptime: { timeoutClock },
            sleep: { step in timeoutClock += step })
        log = []
        announcements = []
        timeoutWindow.askForNewSettings()
        await timeoutWindow.waitForSaveCompletion()
        XCTAssertEqual(timeoutWindow.model.stage, .notAccepted)
        XCTAssertGreaterThanOrEqual(timeoutClock, 30)
        XCTAssertEqual(log, [])
        XCTAssertFalse(mac2.guardian.confirmNewSettings(), "note stays open after timeout")

        // 4. Closing the window mid-saving cancels polling and leaves the note open so next launch asks again.
        let mac3 = try FakeSettingsMac()
        defer { mac3.remove() }
        mac3.save(["model": "codex/gpt-6.3-astra", "astraClipConsent": true])
        try mac3.damageFile()
        _ = mac3.guardian.startWithNewSettings()
        mac3.save(["model": "codex/gpt-6.3-astra", "astraClipConsent": true])
        try mac3.writeToDisk()
        guard case let .problem(lost3) = mac3.guardian.check() else { return XCTFail("expected newSettingsLost") }
        var closeClock: TimeInterval = 0
        var closeWindowRef: SettingsProblemWindowController?
        let closeWindow = SettingsProblemWindowController(
            problem: lost3,
            newSettings: { mac3.guardian.startWithNewSettings() },
            keepPrevious: { mac3.guardian.keepPreviousSettings() },
            confirmSave: { mac3.guardian.confirmSave($0) },
            relaunch: { self.log.append("relaunch") },
            quit: { self.log.append("quit") },
            reveal: { _ in },
            confirm: { _, _, answer in answer(true) },
            announce: { _ in },
            uptime: { closeClock },
            sleep: { step in
                closeClock += step
                closeWindowRef?.window.close()
                await Task.yield()
            })
        closeWindowRef = closeWindow
        log = []
        closeWindow.keepPreviousSettings()
        await closeWindow.waitForSaveCompletion()
        XCTAssertEqual(log, ["quit"], "closing mid-save quits without relaunching")
        mac3.loseMemoryToDisk()
        guard case let .problem(afterClose) = mac3.guardian.check() else { return XCTFail("must ask again after interruption") }
        XCTAssertEqual(afterClose.kind, .newSettingsLost)
    }

    func testKeepPreviousActionDisabledWithoutCopyAndVoiceOverAnnouncements() async {
        // Without a copy, Keep previous is ignored and does nothing.
        let noCopyKeep = controller(problem(.newSettingsLost, copied: false))
        noCopyKeep.keepPreviousSettings()
        XCTAssertEqual(log, [], "Keep previous must not run when copy is nil")

        var window = controller(problem(.newSettingsLost))
        window.keepPreviousSettings()
        await window.waitForSaveCompletion()
        XCTAssertEqual(log, ["keep previous", "relaunch", "quit"])
        XCTAssertEqual(announcements, ["Zapisuję ustawienia. Zwykle trwa to do 15 sekund."])

        window = controller(problem(.newSettingsLost), relaunchFails: true)
        window.keepPreviousSettings()
        await window.waitForSaveCompletion()
        XCTAssertEqual(window.model.stage, .keptPrevious)
        XCTAssertEqual(announcements.count, 2)

        window = controller(problem(.newSettingsLost), keepPrevious: .notAccepted)
        window.keepPreviousSettings()
        XCTAssertEqual(window.model.stage, .notAccepted)
        XCTAssertEqual(announcements.count, 1)
        XCTAssertTrue(announcements[0].contains("macOS nie zapisał ustawień."))

        window = controller(problem(), relaunchFails: true)
        window.startAgain()
        window.startAgain()
        XCTAssertEqual(announcements, [L10n.tr("settings_problem.error.relaunch")], "same error announced only once")
    }

    func testCannotWriteNoteProblemShowsExactPolishAndEnglishText() async throws {
        let plTexts = try await texts(controller(problem(.cannotWriteNote, copied: false)))
        XCTAssertTrue(plTexts.contains { $0.contains("Nie mogę zapisać w folderze Hyperglide.") }, "\(plTexts)")
        XCTAssertTrue(plTexts.contains { $0.contains("Zwolnij miejsce na dysku i spróbuj ponownie.") }, "\(plTexts)")
        XCTAssertFalse(plTexts.contains { $0.contains("macOS nie przyjął") }, "\(plTexts)")

        AppLocalization.shared.setSelection(.english)
        let enTexts = try await texts(controller(problem(.cannotWriteNote, copied: false)))
        XCTAssertTrue(enTexts.contains { $0.contains("Hyperglide can't write to its folder.") }, "\(enTexts)")
        XCTAssertTrue(enTexts.contains { $0.contains("Free up disk space and try again.") }, "\(enTexts)")
    }

    func testNoCopyAndRelaunchErrorShowOneMessageWithoutRepetition() async throws {
        // Without a copy: clicking new settings (.noCopy) does not add a duplicate red error, and retry stays possible.
        let noCopyWindow = controller(problem(.damaged, copied: false), newSettings: .noCopy)
        noCopyWindow.askForNewSettings()
        XCTAssertNil(noCopyWindow.model.error, "card already shows copy.none")
        XCTAssertEqual(announcements, [L10n.tr("settings_problem.copy.none")])
        let noCopyTexts = try await texts(noCopyWindow)
        XCTAssertEqual(noCopyTexts.filter { $0.contains("kopii") }.count, 1, "copy failure shown once: \(noCopyTexts)")
        XCTAssertTrue(noCopyTexts.contains("Pokaż kopię"))
        XCTAssertTrue(noCopyTexts.contains("Zacznij od nowych ustawień"))

        // Relaunch error: replaces conflicting detail and hides Try again, leaving Close as the one next step.
        let relaunchWindow = controller(problem(), relaunchFails: true)
        relaunchWindow.startAgain()
        let relaunchTexts = try await texts(relaunchWindow)
        XCTAssertTrue(relaunchTexts.contains { $0.contains("Nie udało się ponownie uruchomić Hyperglide.") })
        XCTAssertFalse(relaunchTexts.contains("Spróbuj ponownie"), "Try again hidden once relaunch failed: \(relaunchTexts)")
        XCTAssertFalse(relaunchTexts.contains { $0.contains("uruchom Maca ponownie") }, "conflicting step hidden: \(relaunchTexts)")
        XCTAssertTrue(relaunchTexts.contains("Zamknij"))
    }

    // MARK:, nothing is written

    func testTheWindowSavesNothing() async throws {
        let mac = try FakeSettingsMac()
        defer { mac.remove() }
        mac.save(["model": "sonnet", "astraClipConsent": true])
        try mac.writeToDisk()
        mac.returnsNothing = true
        let before = try Data(contentsOf: mac.file())
        guard case let .problem(problem) = mac.guardian.check() else { return XCTFail("no problem") }
        let window = controller(problem)
        try await settle(window.window)
        window.window.setFrameOrigin(NSPoint(x: 40, y: 50))
        window.showCopy()
        window.askForNewSettings()
        window.startAgain()
        window.window.close()
        XCTAssertEqual(mac.changes, [])
        XCTAssertEqual(try Data(contentsOf: mac.file()), before)
        XCTAssertEqual(window.window.frameAutosaveName, "")
        XCTAssertFalse(window.window.isRestorable)
    }

    func testTheWindowKnowsNothingOfSettingsKeysOrTheMenuBar() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Glide/UI/SettingsProblemWindow.swift")
        let code = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        for name in ["UserDefaults", "AppSettings", "APIKeyStore", "StatusItem", "Shortcut" + "Center", "setFrameAutosaveName", "AppDelegate()"] {
            XCTAssertFalse(code.contains(name), name)
        }
    }

    // MARK: Pictures

    /// Every state in Polish and English, for a visual check in `HG_RENDERS` (default `/private/tmp/hyperglide-ustawienia-start`).
    func testPicturesOfEveryState() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HG_RENDERS"] ?? "/private/tmp/hyperglide-ustawienia-start",
                         isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (language, code) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            AppLocalization.shared.setSelection(language)
            let shots: [(String, SettingsProblem, SettingsProblemModel.Stage, String?)] = [
                ("1-odczyt", problem(), .problem, nil),
                ("2-odczyt-po-restarcie", problem(survived: true), .problem, nil),
                ("3-uszkodzony", problem(.damaged), .problem, nil),
                ("4-uszkodzony-poprzednia-wersja", problem(.damaged, earlier: true), .problem, nil),
                ("5-bez-kopii", problem(.damaged, copied: false), .problem, nil),
                ("6-blad-ponownego-startu", problem(), .problem, L10n.tr("settings_problem.error.relaunch")),
                ("7-macos-nie-przyjal", problem(survived: true), .notAccepted, nil),
                ("8-nowe-gotowe", problem(.damaged), .ready, nil),
                ("11-nowe-nie-zapisaly-sie", problem(.newSettingsLost), .problem, nil),
                ("12-zapisuje", problem(.damaged), .saving, nil),
                ("13-nie-mozna-zapisac-notatki", problem(.cannotWriteNote, copied: false), .problem, nil),
                ("14-nowe-nie-zapisaly-sie-bez-kopii", problem(.newSettingsLost, copied: false), .problem, nil),
            ]
            for (name, problem, stage, error) in shots {
                let controller = controller(problem)
                controller.model.stage = stage
                controller.model.error = error
                try await settle(controller.window)
                try picture(controller.window, to: folder.appendingPathComponent("\(name)-\(code).png"))
            }
            for (name, isEarlierName) in [("9-pytanie", false), ("10-pytanie-poprzednia-wersja", true)] {
                let alert = SettingsProblemWindowController.makeQuestion(isEarlierName: isEarlierName)
                alert.layout()
                try picture(alert.window, to: folder.appendingPathComponent("\(name)-\(code).png"))
            }
        }
    }

    private func picture(_ window: NSWindow, to url: URL) throws {
        XCTAssertTrue(window.uiDebugSnapshot(to: url).hasPrefix("window "))
        XCTAssertGreaterThan(try Data(contentsOf: url).count, 5_000, url.lastPathComponent)
    }
}
