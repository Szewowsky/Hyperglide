import AppKit
import SwiftUI
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

/// People see "Hyperglide" everywhere; identifiers, folders and settings keep the original name.
@MainActor
final class ProductNameOnScreenTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let oldName = #"\bGlide\b"#

    private var suites: [String] = []

    override func setUp() {
        super.setUp()
        AccessibleTexts.enable(true)
    }

    override func tearDown() {
        AccessibleTexts.enable(false)
        for suite in suites { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suites = []
        super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "app.glide.tests.product-name-\(UUID().uuidString)"
        suites.append(suite)
        return InMemoryDefaults(suiteName: suite)!
    }

    private func assertNoOldName(_ texts: [String], _ place: String, file: StaticString = #filePath, line: UInt = #line) {
        for text in texts where text.range(of: Self.oldName, options: .regularExpression) != nil {
            XCTFail("\(place) still says „\(text)”", file: file, line: line)
        }
    }

    // MARK: Every text in the sources

    /// Where "Glide" stays in a string on purpose: file → the exact strings.
    private static let allowed: [String: Set<String>] = [
        // The migration code keeps the previous folder name to move data from Glide.
        "GlideCore/RenameMigration.swift": ["Glide"],
        // The executable keeps its name, so the debug commands print it.
        "Glide/App/DebugCommands.swift": [#"\(flag) is only available in debug builds: swift run Glide \(flag) …\n"#,
                                          #"usage: Glide --run-task \"<instruction>\" [--model <id>] [--base-url <url>]"#],
        "Glide/App/TranscribeBench.swift": ["usage: Glide --transcribe-bench <dir> [--locale en-US] [--no-parakeet] [--verbose] [--live [count]]"],
        // A hint for Apple Speech: the old name is still understood as an alias.
        "Glide/System/LegacySpeechEngine.swift": ["Glide"],
    ]

    func testNoTextInTheSourcesCallsTheAppGlide() throws {
        let sources = Self.root.appendingPathComponent("Sources")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 100)
        var literals = 0
        var usedExceptions: [String: Set<String>] = [:]
        for file in files {
            let name = file.path.components(separatedBy: "/Sources/").last ?? file.path
            for (line, text) in SwiftStringLiterals.scan(try String(contentsOf: file, encoding: .utf8)) {
                literals += 1
                guard text.range(of: Self.oldName, options: .regularExpression) != nil else { continue }
                if Self.allowed[name]?.contains(text) == true {
                    usedExceptions[name, default: []].insert(text)
                } else {
                    XCTFail("\(name):\(line) still says „\(text.prefix(160))”")
                }
            }
        }
        XCTAssertGreaterThan(literals, 3_000, "the scanner reads the sources")
        XCTAssertEqual(usedExceptions, Self.allowed, "an exception nothing uses any more should go")
    }

    func testTheScannerReadsLiteralsAndSkipsComments() {
        let source = ##"""
        // "comment Glide"
        /* "block /* nested */ Glide" */
        let a = "one \(flag ? "inner" : "x") two" // "tail"
        let b = #"raw "quoted" \n"#
        let c = """
            many
            lines
            """
        let d = "escaped \" quote"
        """##
        XCTAssertEqual(Set(SwiftStringLiterals.scan(source).map(\.text)),
                       [#"one \(flag ? "inner" : "x") two"#, "inner", "x", #"raw "quoted" \n"#,
                        "\n    many\n    lines\n    ", #"escaped \" quote"#])
    }

    // MARK: Live interface

    func testSettingsWindowSaysHyperglideInEverySection() async throws {
        APIKeyStore.shared.usesKeychain = false
        let settings = AppSettings(defaults: makeDefaults())
        settings.model = "sonnet"
        let controller = SettingsWindowController(
            settings: settings, claudeStatus: { ClaudeStatus() }, permissions: NamePermissions(),
            shortcuts: ShortcutCenter(settings: settings, registrar: NameRegistrar()), autosavesFrame: false)
        let window = try XCTUnwrap(Mirror(reflecting: controller).children.first { $0.label == "window" }?.value as? NSWindow)
        window.alphaValue = 0
        XCTAssertEqual(window.title, "Hyperglide")
        // The content below the fold counts too.
        window.setContentSize(NSSize(width: 1120, height: 3_000))
        for model in ["sonnet", AppSettings.astraClipModelID, "openrouter/openai/gpt-5.4-mini", "ollama/qwen3.5"] {
            settings.model = model
            for section in SettingsSection.allCases {
                controller.selectSection(section)
                window.contentView?.layoutSubtreeIfNeeded()
                _ = AccessibleTexts.all(in: window) // The first read makes SwiftUI build the tree.
                try await Task.sleep(for: .milliseconds(80))
                let texts = AccessibleTexts.all(in: window)
                XCTAssertTrue(texts.contains { $0.contains("Hyperglide") }, "\(section): \(texts)")
                assertNoOldName(texts + [section.title, section.subtitle], "Settings \(section)")
            }
        }
    }

    func testBarSaysHyperglideInBothLayouts() async throws {
        APIKeyStore.shared.usesKeychain = false
        let settings = AppSettings(defaults: makeDefaults())
        settings.model = "sonnet"
        for hybrid in [false, true] {
            settings.hybridBar = hybrid
            let panel = CommandPanelController(settings: settings, offscreen: true)
            var seen = Set<String>()
            func look(_ state: String) async throws {
                try await Task.sleep(for: .milliseconds(350))
                let window = try XCTUnwrap(NSApp.windows.first { $0.contentView.map { AccessibleTexts.hosts($0, panel: panel) } ?? false }, state)
                _ = AccessibleTexts.all(in: window)
                try await Task.sleep(for: .milliseconds(80))
                let texts = AccessibleTexts.all(in: window)
                XCTAssertFalse(texts.isEmpty, state)
                assertNoOldName(texts + [panel.model.headline.text], "Bar (hybrid \(hybrid)) \(state)")
                seen.formUnion(texts)
            }
            panel.show()
            panel.resignKeyFocus()
            try await look("resting")
            panel.focusInput()
            try await look("typing")
            panel.setListening(true)
            panel.setLiveTranscript("Otwórz notatki")
            try await look("listening")
            panel.setListening(false)
            panel.setLiveTranscript(nil)
            panel.agentTaskStarted("Pokaż model")
            panel.agentPhaseChanged(.acting)
            try await look("working")
            panel.agentSaid("Gotowe.")
            panel.agentPhaseChanged(.idle)
            XCTAssertEqual(panel.model.headline.text, "Hyperglide")
            try await look("reply")
            panel.focusInput()
            try await look("conversation")
            panel.debugReset()
            panel.showLocalFeedback("Zmieniono poziom.", error: false)
            try await look("local result")
            panel.hide()
            XCTAssertTrue(seen.contains { $0.contains("Hyperglide") }, "hybrid \(hybrid): \(seen.sorted())")
        }
    }

    func testMenuAndWelcomeWindowSayHyperglide() async throws {
        let defaults = makeDefaults()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        addTeardownBlock { MainActor.assumeIsolated { AppLocalization.shared.resetToSystem() } }
        let status = StatusItemController(
            settings: settings, hotKeyName: "⌥Space", onShowPanel: {}, onStopTask: {}, onNewConversation: {},
            onSettings: {}, onSetup: {}, onQuit: {}, studioMode: GlideStudioMode(defaults: defaults))
        addTeardownBlock { MainActor.assumeIsolated { status.removeStatusItemForTesting() } }
        let menu = try XCTUnwrap(status.menuForTesting)
        let items = menu.items + menu.items.flatMap { $0.submenu?.items ?? [] }
        assertNoOldName(items.flatMap { [$0.title, $0.toolTip ?? "", $0.attributedTitle?.string ?? ""] }
            + [menu.title, status.buttonToolTipForTesting ?? ""], "Menu")
        XCTAssertEqual(menu.title, "Hyperglide")
        XCTAssertTrue(menu.items.contains { $0.title.hasPrefix("Open Hyperglide") })
        XCTAssertNotNil(menu.item(withTitle: "Quit Hyperglide"))

        let welcome = OnboardingWindowController(settings: settings, claudeStatus: { ClaudeStatus() },
                                                 permissions: NamePermissions(), hotKeyName: "⌥Space")
        let window = try XCTUnwrap(Mirror(reflecting: welcome).children.first { $0.label == "window" }?.value as? NSWindow)
        XCTAssertEqual(window.title, "Hyperglide setup")
        window.contentView?.layoutSubtreeIfNeeded()
        _ = AccessibleTexts.all(in: window)
        try await Task.sleep(for: .milliseconds(80))
        let texts = AccessibleTexts.all(in: window)
        XCTAssertTrue(texts.contains { $0.contains("Hyperglide setup") }, "\(texts)")
        XCTAssertGreaterThan(texts.count, 10, "\(texts)")
        assertNoOldName(texts, "Welcome")
    }

    func testCommandCatalogAndSharedNamesSayHyperglide() {
        addTeardownBlock { MainActor.assumeIsolated { AppLocalization.shared.resetToSystem() } }
        for (language, expectedSettingsPhrase) in [
            (InterfaceLanguage.polish, "Otwórz ustawienia Hyperglide"),
            (.english, "Open Hyperglide settings"),
        ] {
            AppLocalization.shared.setSelection(language)
            let entries = SettingsCommandCatalog.targets
            assertNoOldName(SettingsCommandCatalog.groups.map(\.title)
                + entries.flatMap { [$0.phrase, $0.copyText, $0.detail, $0.sample] }, "Command catalog (\(language))")
            XCTAssertTrue(entries.contains { $0.phrase == expectedSettingsPhrase }, "\(language)")
            assertNoOldName([LocalCommandRouter.Messages.help, LocalCommandRouter.Messages.startConfirmation], "Feedback (\(language))")
            assertNoOldName(ShortcutRole.allCases.map(\.displayName), "Shortcuts (\(language))")
        }
        XCTAssertEqual(Brand.name, "Hyperglide")
        XCTAssertEqual(SettingsBrand.wordmark, "Hyperglide")
    }

    func testTheNameFitsOnOneLineInTheHistory() {
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let width = (Brand.name as NSString).size(withAttributes: [.font: font]).width
        XCTAssertLessThan(width, CommandPanelView.historyNameWidth)
    }

    // MARK: Spoken name

    /// The new name, its five likely Polish transcripts, and the old name people still say.
    private let names = ["Hyperglide", "hyper glide", "hajperglajd", "hajper glajd", "hiperglajd", "Glide", "glajd"]

    func testCommandsNamingTheAppRunLocallyUnderEveryName() {
        for name in names {
            for phrase in ["Ustawienia \(name)", "Otwórz ustawienia \(name).", "pokaż ustawienia \(name)"] {
                XCTAssertEqual(LocalCommand.recognize(phrase), .settings, phrase)
            }
            let cases: [(String, GlideVoiceCommand)] = [
                ("Ukryj pasek \(name).", .hideBar), ("schowaj pasek \(name)", .hideBar), ("zwiń pasek \(name)", .hideBar),
                ("wyczyść adnotacje \(name)", .clearDrawings), ("usuń adnotacje \(name)", .clearDrawings),
                ("Włącz rozmowę z \(name).", .conversation(true)), ("zakończ rozmowę z \(name)", .conversation(false)),
                ("nowy wątek \(name)", .newConversation), ("nowa rozmowa z \(name)", .newConversation),
                ("wyczyść historię \(name)", .newConversation), ("wyczyść historię rozmowy z \(name)", .newConversation),
                ("zacznij od nowa z \(name)", .newConversation),
            ]
            for (phrase, command) in cases {
                XCTAssertEqual(LocalCommand.recognize(phrase), .glide(command), phrase)
            }
        }
    }

    func testSentencesAboutTheAppStillGoToTheModel() {
        for name in names {
            for phrase in ["nie ukrywaj paska \(name)", "Nie otwieraj ustawień \(name)", "nie, zakończ rozmowę z \(name)",
                           "\(name)", "co potrafi \(name)", "zamknij \(name)", "nowa rozmowa z \(name) o montażu",
                           "wyczyść historię \(name) i Safari", "napisz na Slacku że \(name) działa"] {
                XCTAssertNil(LocalCommand.recognize(phrase), phrase)
            }
        }
        for phrase in ["ustawienia hyper", "ustawienia systemowe", "ukryj pasek hajper", "zakończ rozmowę z klientem"] {
            XCTAssertNil(LocalCommand.recognize(phrase), phrase)
        }
    }

    func testDictatedWordsKeepTheNameAsSaid() {
        XCTAssertEqual(LocalCommand.recognize("Zapisz na półce: Glide to teraz hajper glajd."),
                       .glide(.note(.save(.text, "Glide to teraz hajper glajd."))))
        XCTAssertEqual(LocalCommand.recognize("Wpisz w T3 Code: zmień Glide na Hyper Glide"),
                       .glide(.draftT3("zmień Glide na Hyper Glide")))
    }

    func testOpeningTheAppByAnOldOrMisheardNameFindsHyperglide() {
        for name in ProductName.spokenForms where name != "hyperglide" {
            XCTAssertEqual(AppLauncher.aliases[name], "Hyperglide", name)
        }
        XCTAssertEqual(AppLauncher.aliases["chrome"], "Google Chrome")
    }

    // MARK: What the rename must not touch

    func testSettingsKeysAreTheOnesFromBeforeTheRename() throws {
        let source = try text("Sources/Glide/Contracts/AppSettings.swift")
        let block = try XCTUnwrap(source.components(separatedBy: "private enum Keys {").last?.components(separatedBy: "}").first)
        let keys = SwiftStringLiterals.scan(block).map(\.text)
        XCTAssertEqual(keys, [
            "model", "providerBaseURLs", "providerImageModes", "providerModels", "effort", "codexEffortByModel",
            "mouseSpeed", "screenshotPolicy", "screenshotWidth", "maxStepsPerTask", "customInstructions", "claudePath",
            "voiceLocale", "voiceInputDeviceUID", "voiceInputDeviceName", "pushToTalk", "hybridCommandBar",
            "voiceCommitMode", "voiceCommitPause", "voiceAccuracy", "localPushToTalk", "commandAliases", "speakReplies",
            "hotKey", "conversationHotKey", "astraClipHotKey", "astraClipConsent", "keepAnnotations",
            "dismissAnnotationsOnMouseMove", "appearanceStyle", "pauseOnUserInput", "instantCommands", "hasCompletedOnboarding",
            "interfaceLanguage",
        ])
        XCTAssertEqual(CommandBarAnchor.defaultsKey, "CommandBarAnchor")
        XCTAssertEqual(ShortcutRole.allCases.map(\.rawValue), ["glide", "conversation", "astraClip"])

        let defaults = makeDefaults()
        GlideStudioMode(defaults: defaults).soundsEnabled = false
        XCTAssertEqual(defaults.object(forKey: "glideStudioSoundsEnabled") as? Bool, false)

        for (file, key) in [("Glide/UI/SettingsWindowController.swift", "GlideSettingsWindow"),
                            ("Glide/Perception/PerceptionEngine.swift", "cropScreenshotsToWindow"),
                            ("Glide/Perception/PerceptionScreenCapture.swift", "keepScreenStreamWarm"),
                            ("GlideCore/PerfTrace.swift", "perfLogEnabled"),
                            ("GlideCore/HTTPModelConfig.swift", "httpModel.reasoningEffort.")] {
            XCTAssertTrue(SwiftStringLiterals.scan(try text("Sources/\(file)")).contains { $0.text == key }, key)
        }
    }

    func testDataFoldersAndKeychainServiceUseHyperglide() async {
        let support = "/Library/Application Support/Hyperglide"
        let notes = await NoteArchive().root.path
        XCTAssertTrue(notes.hasSuffix("\(support)/Notes"), notes)
        XCTAssertTrue(VoiceModelStore.modelsRoot.path.hasSuffix("\(support)/Models"))
        XCTAssertEqual(KeychainStore.service, "app.hyperglide.mac")
    }

    func testTheBundleHasHyperglideNameAndBundleID() throws {
        let script = try text("scripts/build_app.sh")
        for line in [#"APP_NAME="Hyperglide""#, #"EXECUTABLE_NAME="Glide""#, #"BUNDLE_ID="app.hyperglide.mac""#] {
            XCTAssertTrue(script.components(separatedBy: "\n").contains(line), line)
        }
        func value(_ key: String) -> String? {
            script.components(separatedBy: "<key>\(key)</key>").dropFirst().first?
                .components(separatedBy: "<string>").dropFirst().first?.components(separatedBy: "</string>").first
        }
        XCTAssertEqual(value("CFBundleIdentifier"), "$BUNDLE_ID")
        XCTAssertEqual(value("CFBundleName"), "$APP_NAME")
        XCTAssertEqual(value("CFBundleDisplayName"), "$APP_NAME")
        XCTAssertEqual(value("CFBundleExecutable"), "$EXECUTABLE_NAME")
        for key in ["NSMicrophoneUsageDescription", "NSAudioCaptureUsageDescription", "NSSpeechRecognitionUsageDescription",
                    "NSAppleEventsUsageDescription"] {
            let purpose = try XCTUnwrap(value(key), key)
            XCTAssertTrue(purpose.contains("Hyperglide"), purpose)
            assertNoOldName([purpose], key)
        }
    }

    private func text(_ path: String) throws -> String {
        try String(contentsOf: Self.root.appendingPathComponent(path), encoding: .utf8)
    }
}

@MainActor
private final class NamePermissions: PermissionsProviding {
    func state(_ kind: PermissionKind) -> PermissionState { .notDetermined }
    func request(_ kind: PermissionKind) async -> PermissionState { .notDetermined }
    func openSystemSettings(_ kind: PermissionKind) {}
}

@MainActor
private final class NameRegistrar: HotKeyRegistrar {
    private final class Registration: HotKeyRegistration { func unregister() {} }
    func register(_ combo: HotKeyCombo, onPress: @escaping @MainActor () -> Void,
                  onRelease: @escaping @MainActor () -> Void) -> HotKeyRegistration? { Registration() }
}

/// What VoiceOver can read in a window: labels, titles, values, help and placeholders.
@MainActor
enum AccessibleTexts {
    /// SwiftUI builds its accessibility tree only while an assistive client asks for it. Only this process is affected.
    static func enable(_ on: Bool) {
        NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                                     with: NSNumber(value: on), with: "AXEnhancedUserInterface")
    }

    static func all(in window: NSWindow) -> [String] {
        guard let content = window.contentView else { return [] }
        return all(in: content, title: window.title)
    }

    static func all(in content: NSView, title: String? = nil) -> [String] {
        var texts: [String] = title.map { [$0] } ?? []
        var seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return }
            // SwiftUI's nodes answer these selectors without adopting the protocol.
            func read(_ name: String) -> Any? { object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil }
            for name in ["accessibilityLabel", "accessibilityTitle", "accessibilityHelp", "accessibilityPlaceholderValue",
                         "accessibilityValue", "accessibilityValueDescription"] {
                let value = read(name)
                if let text = value as? String ?? (value as? NSAttributedString)?.string { texts.append(text) }
            }
            (read("accessibilityChildren") as? [Any])?.compactMap { $0 as? NSObject }.forEach(visit)
            if let view = object as? NSView {
                if let help = view.toolTip { texts.append(help) }
                view.subviews.forEach(visit)
            }
        }
        visit(content)
        return texts.filter { !$0.isEmpty }
    }

    /// Whether `view` belongs to `panel`'s window.
    static func hosts(_ view: NSView, panel: CommandPanelController) -> Bool {
        guard let window = view.window else { return false }
        return Mirror(reflecting: panel).children.contains { ($0.value as? NSWindow) === window }
    }
}

/// The string literals of a Swift source, with the line each starts on. Comments are skipped; a literal inside
/// an interpolation is listed on its own too. Escapes stay as written.
private enum SwiftStringLiterals {
    static func scan(_ source: String) -> [(line: Int, text: String)] {
        var scanner = Scanner(Array(source))
        scanner.code(untilParenthesis: false)
        return scanner.found
    }

    private struct Scanner {
        let text: [Character]
        var index = 0
        var line = 1
        var found: [(line: Int, text: String)] = []

        init(_ text: [Character]) { self.text = text }

        func has(_ word: String, at offset: Int = 0) -> Bool {
            let start = index + offset
            return start + word.count <= text.count && zip(text[start...], word).allSatisfy { $0 == $1 }
        }

        mutating func advance(_ count: Int = 1) {
            for _ in 0..<count where index < text.count {
                if text[index].isNewline { line += 1 }
                index += 1
            }
        }

        /// Reads code up to the end, or past the parenthesis that closes an interpolation.
        mutating func code(untilParenthesis: Bool) {
            var depth = 0
            while index < text.count {
                if has("//") {
                    while index < text.count, !text[index].isNewline { advance() }
                } else if has("/*") {
                    var nested = 0
                    repeat {
                        if has("/*") { nested += 1; advance(2) } else if has("*/") { nested -= 1; advance(2) } else { advance() }
                    } while nested > 0 && index < text.count
                } else if let hashes = literalStart() {
                    literal(hashes: hashes)
                } else {
                    if text[index] == "(" { depth += 1 }
                    if text[index] == ")" {
                        if untilParenthesis, depth == 0 { return advance() }
                        depth -= 1
                    }
                    advance()
                }
            }
        }

        /// The number of `#` before a literal that starts here, or nil.
        func literalStart() -> Int? {
            var hashes = 0
            while index + hashes < text.count, text[index + hashes] == "#" { hashes += 1 }
            return has("\"", at: hashes) ? hashes : nil
        }

        mutating func literal(hashes: Int) {
            let pounds = String(repeating: "#", count: hashes)
            let firstLine = line
            advance(hashes)
            let quote = has("\"\"\"") ? "\"\"\"" : "\""
            advance(quote.count)
            let start = index
            while index < text.count, !has(quote + pounds) {
                if has("\\" + pounds + "(") {
                    advance(2 + hashes)
                    code(untilParenthesis: true)
                } else if has("\\" + pounds) {
                    advance(2 + hashes)
                } else {
                    advance()
                }
            }
            found.append((firstLine, String(text[start..<min(index, text.count)])))
            advance(quote.count + hashes)
        }
    }
}
