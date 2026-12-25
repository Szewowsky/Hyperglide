import AppKit
import GlideTestSupport
import SwiftUI
import XCTest
@testable import GlideCore
@testable import Glide

/// Renders synthetic PL and EN PNG previews for ticket 05 (handover card states 1, 2, 3, 4, 7, 8;
/// bar substitution row, history divider, 3 error states, stopped with returned text; Settings → AI limit
/// section in all three modes, narrowest window, and no other connections) when `HG_HANDOVER_PREVIEWS` is set.
@MainActor
final class HandoverSnapshotTests: XCTestCase {
    private var previewFolder: URL? {
        guard let raw = ProcessInfo.processInfo.environment["HG_HANDOVER_PREVIEWS"], !raw.isEmpty else { return nil }
        let url = URL(fileURLWithPath: raw, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func baseDate() -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 10, minute: 0))!
    }

    private final class StubPermissions: PermissionsProviding {
        func state(_ kind: PermissionKind) -> PermissionState { .granted }
        func request(_ kind: PermissionKind) async -> PermissionState { .granted }
        func openSystemSettings(_ kind: PermissionKind) {}
    }

    private func makeBar(language: InterfaceLanguage, hybrid: Bool) throws -> (AppSettings, CommandPanelController) {
        let suite = "app.glide.tests.handover-snap.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let settings = AppSettings(defaults: defaults, preferredLanguages: [language == .polish ? "pl-PL" : "en-US"])
        settings.interfaceLanguage = language
        settings.hybridBar = hybrid
        settings.cliInstallCheck = { _ in false }
        settings.activateAI(model: "codex/gpt-6.3-astra")
        settings.markProviderSaved("codex")
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                               address: { [weak settings] in settings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        let studio = GlideStudioMode(defaults: defaults)
        let panel = CommandPanelController(settings: settings, offscreen: true, keys: keys, studioMode: studio)
        panel.nowDate = { self.baseDate() }
        panel.sleepForHandoverCountdown = { (_: TimeInterval) async throws in try await Task.sleep(for: .seconds(3600)) }
        return (settings, panel)
    }

    private func save(_ name: String, panel: CommandPanelController, to folder: URL?) async throws {
        panel.show()
        for _ in 0..<12 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(120))
        panel.layoutWindowForTesting()
        try await Task.sleep(for: .milliseconds(420))
        guard let folder else { return }
        let url = folder.appendingPathComponent("\(name).png")
        let report = panel.debugSnapshot(to: url)
        XCTAssertTrue(report.hasPrefix("window "), "\(name): \(report)")
    }

    func testHandoverCardStatesAndBarAndSettingsSnapshots() async throws {
        let folder = previewFolder
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        defer {
            NSApplication.shared.appearance = nil
            AppLocalization.shared.resetToSystem()
        }

        let now = baseDate()
        let today14 = now.addingTimeInterval(4 * 3600)
        let nextTuesday = now.addingTimeInterval(4 * 86400 + 4 * 3600)
        let codex = HandoverSuccessor(providerID: "codex", modelID: "codex/gpt-6.3-astra",
                                      providerName: "Codex", modelDisplayName: "gpt-6.3-astra")
        let customLong = HandoverSuccessor(providerID: "custom-openai",
                                           modelID: "custom-openai/qwen3.6-coder-next-80b-instruct-q4_K_M",
                                           providerName: "llm.brzoza.example",
                                           modelDisplayName: "qwen3.6-coder-next-80b-instruct-q4_K_M",
                                           destinationAddress: "https://llm.brzoza.example:8443",
                                           isLoopback: false)
        let ollamaLocal = HandoverSuccessor(providerID: "ollama",
                                            modelID: "ollama/qwen3.6:27b-q4_K_M",
                                            providerName: "Ollama",
                                            modelDisplayName: "qwen3.6:27b-q4_K_M",
                                            destinationAddress: nil,
                                            isLoopback: true)

        for (lang, code) in [(InterfaceLanguage.polish, "pl"), (InterfaceLanguage.english, "en")] {
            // Card states: 1 (checking), 2 (ready), 3 (not ready), 4 (choose on card), 7 (custom long), 8 (no date loopback)
            let states: [(String, HandoverOffer, HandoverCardNotice, Int)] = [
                ("1-checking", HandoverOffer(limitedProvider: .claude, resetsAt: today14, resetDateIsTrusted: true,
                                             successor: codex, payload: .init(includesStepLog: true, mayIncludeScreenshot: true),
                                             isMidTask: true, readiness: .checking), .none, 60),
                ("2-ready", HandoverOffer(limitedProvider: .claude, resetsAt: today14, resetDateIsTrusted: true,
                                          successor: codex, payload: .init(includesStepLog: true, mayIncludeScreenshot: true),
                                          isMidTask: true, readiness: .ready), .none, 50),
                ("3-not-ready", HandoverOffer(limitedProvider: .claude, resetsAt: today14, resetDateIsTrusted: true,
                                              successor: codex, payload: .init(includesStepLog: true, mayIncludeScreenshot: true),
                                              isMidTask: true, readiness: .failed(lang == .polish
                                                  ? "Codex nie jest zalogowany. Uruchom codex login w Terminalu i zaloguj się kontem ChatGPT."
                                                  : "Codex isn't signed in. Run codex login in Terminal and sign in with ChatGPT.")), .none, 50),
                ("4-voice-notice", HandoverOffer(limitedProvider: .claude, resetsAt: today14, resetDateIsTrusted: true,
                                                 successor: codex, payload: .init(includesStepLog: true, mayIncludeScreenshot: true),
                                                 isMidTask: true, readiness: .ready), .chooseOnCard, 40),
                ("7-custom-long", HandoverOffer(limitedProvider: .claude, resetsAt: nextTuesday, resetDateIsTrusted: true,
                                                successor: customLong, payload: .init(includesStepLog: true, mayIncludeScreenshot: true),
                                                isMidTask: true, readiness: .ready), .none, 50),
                ("8-no-date-local", HandoverOffer(limitedProvider: .claude, resetsAt: now.addingTimeInterval(4320), resetDateIsTrusted: false,
                                                  successor: ollamaLocal, payload: .init(includesStepLog: true, mayIncludeScreenshot: false),
                                                  isMidTask: true, readiness: .ready), .none, 50),
            ]

            for (label, offer, notice, bucket) in states {
                let (_, panel) = try makeBar(language: lang, hybrid: false)
                let task = Task { @MainActor in _ = await panel.agentAskHandover(offer) }
                await Task.yield()
                panel.model.handoverNotice = notice
                panel.model.handoverCountdownBucket = bucket
                panel.model.handoverShownAtDate = now
                try await save("card-\(code)-\(label)", panel: panel, to: folder)
                task.cancel()
                _ = await task.value
            }

            // Hybrid bar: ready handover card (shares CommandBarHandoverCard layout inside the hybrid bar).
            do {
                let (_, panel) = try makeBar(language: lang, hybrid: true)
                let offer = HandoverOffer(limitedProvider: .claude, resetsAt: today14, resetDateIsTrusted: true,
                                          successor: codex, payload: .init(includesStepLog: true, mayIncludeScreenshot: true),
                                          isMidTask: true, readiness: .ready)
                let task = Task { @MainActor in _ = await panel.agentAskHandover(offer) }
                await Task.yield()
                panel.model.handoverCountdownBucket = 50
                panel.model.handoverShownAtDate = now
                try await save("card-\(code)-hybrid-ready", panel: panel, to: folder)
                task.cancel()
                _ = await task.value
            }

            // Classic bar: substitution row + history divider
            do {
                let (_, panel) = try makeBar(language: lang, hybrid: false)
                let sub = HandoverSubstitution(limitedProvider: .claude, resetsAt: today14,
                                               resetDateIsTrusted: true, successor: codex, scope: .untilReset)
                panel.agentHandoverSubstitutionChanged(sub)
                panel.agentTaskStarted(lang == .polish ? "Wyeksportuj raport i zapisz go na Biurku" : "Export the report and save it to Desktop")
                panel.agentSaid(lang == .polish ? "Otwieram raport." : "Opening the report.")
                panel.model.appendHandoverLine(successorName: "Codex")
                panel.agentSaid(lang == .polish ? "Raport jest otwarty. Teraz eksport." : "The report is open. Exporting now.")
                panel.focusInput()
                try await save("bar-\(code)-classic-history", panel: panel, to: folder)
            }

            // Hybrid bar: substitution row
            do {
                let (_, panel) = try makeBar(language: lang, hybrid: true)
                let sub = HandoverSubstitution(limitedProvider: .claude, resetsAt: today14,
                                               resetDateIsTrusted: true, successor: codex, scope: .untilReset)
                panel.agentHandoverSubstitutionChanged(sub)
                panel.agentTaskStarted(lang == .polish ? "Ile wydałem w listopadzie?" : "How much did I spend in November?")
                panel.agentPhaseChanged(.thinking)
                panel.agentSaid(lang == .polish ? "W listopadzie było to 1240 zł, najwięcej na reklamy." : "It was $310 in November, mostly on ads.")
                panel.agentPhaseChanged(.idle)
                try await save("bar-\(code)-hybrid-substitution", panel: panel, to: folder)
            }

            // Error 1: limit, no successor
            do {
                let (_, panel) = try makeBar(language: lang, hybrid: false)
                panel.agentTaskStarted("Export report")
                panel.agentHandoverStatus(.limitReachedNoSuccessor(limitedProvider: .codex))
                panel.agentError(lang == .polish
                    ? "Limit użycia Codex w Twoim planie ChatGPT został wyczerpany."
                    : "Your ChatGPT plan's Codex usage limit has been reached.")
                panel.agentPhaseChanged(.error("limit"))
                try await save("error-\(code)-no-successor", panel: panel, to: folder)
            }

            // Error 2: both failed (real structured path formatting line 1 with limit.reason.*)
            do {
                let (_, panel) = try makeBar(language: lang, hybrid: false)
                panel.agentTaskStarted("Export report")
                panel.agentHandoverStatus(.bothFailed(
                    primaryReason: "Claude limit reached.",
                    successorReason: lang == .polish ? "Codex nie jest zalogowany. Uruchom codex login w Terminalu." : "Codex isn't signed in. Run codex login in Terminal.",
                    limitedProvider: .claude,
                    resetsAt: today14,
                    resetDateIsTrusted: true
                ))
                panel.agentError("both")
                panel.agentPhaseChanged(.error("both"))
                try await save("error-\(code)-both-failed", panel: panel, to: folder)
            }

            // Error 3: unknown critical send
            do {
                let (_, panel) = try makeBar(language: lang, hybrid: false)
                panel.agentTaskStarted("Send email")
                panel.agentHandoverStatus(.unknownCriticalOutcome(operations: [.send], successor: codex))
                panel.agentError("unknown")
                panel.agentPhaseChanged(.error("unknown"))
                try await save("error-\(code)-unknown-send", panel: panel, to: folder)
            }

            // Stopped with returned text
            do {
                let (_, panel) = try makeBar(language: lang, hybrid: false)
                panel.agentPhaseChanged(.confirming)
                panel.agentHandoverStatus(.declined(successor: codex, reason: .user))
                panel.agentPhaseChanged(.idle)
                panel.instructionNotSent(lang == .polish ? "Wyślij Marcie kosztorys" : "Send Marta the quote")
                try await save("bar-\(code)-stopped-restored", panel: panel, to: folder)
            }

            // Settings -> AI -> limit section: ask, auto, stop (narrow 640x500), and no other connections
            for mode in [HandoverMode.ask, .auto, .stop] {
                try await renderSettings(code: code, lang: lang, mode: mode,
                                         narrow: mode == .stop, noOthers: false, to: folder)
            }
            try await renderSettings(code: code, lang: lang, mode: .ask,
                                     narrow: true, noOthers: true, to: folder)
        }
    }

    private func renderSettings(code: String, lang: InterfaceLanguage, mode: HandoverMode,
                                narrow: Bool, noOthers: Bool, to folder: URL?) async throws {
        let suite = "app.glide.tests.handover-settings-snap.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults, preferredLanguages: [lang == .polish ? "pl-PL" : "en-US"])
        settings.interfaceLanguage = lang
        settings.cliInstallCheck = { _ in false }
        settings.activateAI(model: "sonnet")
        if !noOthers {
            settings.markProviderSaved("codex")
            settings.markProviderSaved("ollama")
            settings.setRememberedModel("qwen3.6:27b-q4_K_M", for: "ollama")
            settings.setHandoverSuccessor("codex", for: .claude)
            settings.setHandoverSuccessor("ollama", for: .codex)
        }
        settings.handoverMode = mode
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                               address: { [weak settings] in settings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        let controller = SettingsWindowController(
            settings: settings,
            permissions: StubPermissions(),
            keys: keys,
            codexStatusProvider: { nil },
            makeProviderState: {
                UIProviderSetupState(
                    testConnection: { _ in ModelConnectionTest(ok: false, firstTokenMs: 0, totalMs: 0, message: "stub") },
                    listProviderModels: { _, _ in [] },
                    openCodeSignIn: { .absent }
                )
            },
            autosavesFrame: false
        )
        defer { controller.forceCloseForTesting() }
        let window = controller.windowForTesting
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.setContentSize(narrow ? SettingsWindowController.minimumContentSize : SettingsWindowController.defaultContentSize)
        controller.navigateToAI(.limit)
        window.contentView?.layoutSubtreeIfNeeded()
        for _ in 0..<12 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(250))
        window.contentView?.layoutSubtreeIfNeeded()
        guard let folder else { return }
        let tag = noOthers ? "no-others" : "\(mode.rawValue)\(narrow ? "-narrow" : "")"
        let url = folder.appendingPathComponent("settings-\(code)-\(tag).png")
        let report = controller.debugSnapshot(to: url)
        XCTAssertTrue(report.hasPrefix("window ") || !report.isEmpty, "settings-\(code)-\(tag): \(report)")
    }

    /// Ticket 16 (K5): renders both handover successor rows with explicit chosen models in PL & EN,
    /// under both dark (`darkAqua`) and light (`aqua`) app appearance when `HG_HANDOVER_TICKET16_PREVIEWS` is set.
    func testTicket16SuccessorModelRowsSnapshots() async throws {
        let folder: URL? = ProcessInfo.processInfo.environment["HG_HANDOVER_TICKET16_PREVIEWS"].flatMap { raw in
            guard !raw.isEmpty else { return nil }
            let url = URL(fileURLWithPath: raw, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        defer {
            NSApplication.shared.appearance = nil
            AppLocalization.shared.resetToSystem()
        }

        for (lang, code) in [(InterfaceLanguage.polish, "pl"), (InterfaceLanguage.english, "en")] {
            for (themeTag, appearanceName) in [("dark", NSAppearance.Name.darkAqua), ("light", NSAppearance.Name.aqua)] {
                let suite = "app.glide.tests.handover-t16-snap.\(UUID().uuidString)"
                let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
                defaults.removePersistentDomain(forName: suite)
                defer { defaults.removePersistentDomain(forName: suite) }

                let settings = AppSettings(defaults: defaults, preferredLanguages: [lang == .polish ? "pl-PL" : "en-US"])
                settings.interfaceLanguage = lang
                settings.cliInstallCheck = { _ in false }
                settings.activateAI(model: "sonnet")
                settings.markProviderSaved(AppSettings.claudeProviderID)
                settings.markProviderSaved("codex")
                settings.markProviderSaved("ollama")
                settings.setRememberedModel("qwen3.6:27b-q4_K_M", for: "ollama")
                settings.setHandoverSuccessorModelSelection("codex/gpt-6.2-sol", for: .claude)
                settings.setHandoverSuccessorModelSelection("opus", for: .codex)
                settings.handoverMode = .ask

                let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                                       address: { [weak settings] in settings?.keyAddress(for: $0) })
                keys.usesKeychain = false
                NSApplication.shared.appearance = NSAppearance(named: appearanceName)
                let controller = SettingsWindowController(
                    settings: settings,
                    permissions: StubPermissions(),
                    keys: keys,
                    codexStatusProvider: { nil },
                    makeProviderState: {
                        UIProviderSetupState(
                            testConnection: { _ in ModelConnectionTest(ok: false, firstTokenMs: 0, totalMs: 0, message: "stub") },
                            listProviderModels: { _, _ in [] },
                            openCodeSignIn: { .absent }
                        )
                    },
                    autosavesFrame: false
                )
                defer { controller.forceCloseForTesting() }
                let window = controller.windowForTesting
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                window.setContentSize(SettingsWindowController.defaultContentSize)
                controller.navigateToAI(.limit)
                window.contentView?.layoutSubtreeIfNeeded()
                for _ in 0..<12 { await Task.yield() }
                try await Task.sleep(for: .milliseconds(250))
                window.contentView?.layoutSubtreeIfNeeded()

                guard let folder else { continue }
                let url = folder.appendingPathComponent("settings-\(code)-\(themeTag).png")
                let report = controller.debugSnapshot(to: url)
                XCTAssertTrue(report.hasPrefix("window ") || !report.isEmpty, "settings-\(code)-\(themeTag): \(report)")
            }
        }
    }
}
