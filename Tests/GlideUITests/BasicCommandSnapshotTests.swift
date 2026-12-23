import AppKit
import GlideCore
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide

/// Renders Settings › Commands with a customized basic command and its phrase editor offscreen in Polish and English
/// at a compact (small-window) width on isolated defaults. Checks localized labels and accessibility without touching
/// real preferences, clipboard, microphone, or apps. Writes synthetic PNGs only when `GLIDE_AI_CENTER_PREVIEWS` names
/// a folder: `basic-commands-(pl|en)-compact.png`, `basic-commands-editor-(pl|en).png`,
/// `basic-commands-off-(pl|en)-compact.png`, `basic-commands-conflict-(pl|en)-compact.png` and the whole sheet with the
/// locks and “Restore defaults”, `basic-commands-locked-(pl|en)-compact.png`.
@MainActor
final class BasicCommandSnapshotTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for suite in suites {
            InMemoryDefaults().removePersistentDomain(forName: suite)
        }
        suites = []
        AccessibleTexts.enable(false)
        AppLocalization.shared.resetToSystem()
        NSApplication.shared.appearance = nil
        super.tearDown()
    }

    private func previewFolder() throws -> URL? {
        guard let path = ProcessInfo.processInfo.environment["GLIDE_AI_CENTER_PREVIEWS"], !path.isEmpty else {
            return nil
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func exportPreview(_ name: String, from window: NSWindow, to folder: URL?) throws {
        guard let folder else { return }
        let url = folder.appendingPathComponent("\(name).png")
        let report = window.uiDebugSnapshot(to: url)
        XCTAssertTrue(report.hasPrefix("window "), "\(name): \(report)")
        let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)), name)
        XCTAssertGreaterThan(image.pixelsWide, 0, name)
        XCTAssertGreaterThan(image.pixelsHigh, 0, name)
    }

    private func makeOffscreenWindow(view: some View, size: NSSize) -> NSWindow {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .dark))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: host.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = SettingsTheme.nsCanvas
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        return window
    }

    func testBasicCommandPersonalizationAndEditorExposeLocalizedAccessibilityInPolishAndEnglish() async throws {
        let previews = try previewFolder()
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        AccessibleTexts.enable(true)

        let astraEntry = try XCTUnwrap(SettingsCommandCatalog.basicEntry(id: "astra"))

        for (lang, code) in [(InterfaceLanguage.polish, "pl"), (InterfaceLanguage.english, "en")] {
            let suite = "app.glide.tests.basic-commands-ui-\(code)-\(UUID().uuidString)"
            suites.append(suite)
            let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite), code)
            defaults.removePersistentDomain(forName: suite)

            let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
            settings.interfaceLanguage = lang
            XCTAssertTrue(settings.setBuiltinPhrase("Tryb wideo", for: astraEntry.id), code)
            settings.saveAlias(CommandAlias(phrase: "Myśl mocniej", targetID: "effort"))
            let language = settings.resolvedInterfaceLanguage
            func tr(_ key: String) -> String { L10n.tr(key, language: language) }
            func fmt(_ key: String, _ arg: String) -> String { L10n.format(key, language: language, arg) }

            // 1. Compact detail pane matching the minimum Settings window width (640pt minus compact sidebar).
            let compactSize = NSSize(width: 460, height: SettingsWindowController.minimumContentSize.height)
            let sectionWindow = makeOffscreenWindow(
                view: SettingsCommandsSectionView(settings: settings, compact: true),
                size: compactSize
            )
            defer { sectionWindow.close() }
            _ = AccessibleTexts.all(in: sectionWindow)
            try await Task.sleep(for: .milliseconds(80))
            sectionWindow.contentView?.layoutSubtreeIfNeeded()

            let sectionTexts = AccessibleTexts.all(in: sectionWindow)
            let expectedCustomizedRow = "Tryb wideo, \(tr("settings.commands.custom_badge")), \(fmt("settings.commands.default_phrase_caption", astraEntry.phrase))"
            XCTAssertTrue(sectionTexts.contains(tr("settings.commands.my_commands")), "\(code): my_commands missing")
            XCTAssertTrue(sectionTexts.contains("Myśl mocniej"), "\(code): additional alias missing")
            XCTAssertTrue(sectionTexts.contains(expectedCustomizedRow), "\(code): customized row label missing: \(sectionTexts)")
            XCTAssertTrue(
                sectionTexts.contains(fmt("settings.commands.edit_builtin.a11y", astraEntry.phrase)),
                "\(code): edit builtin button missing"
            )
            XCTAssertTrue(
                sectionTexts.contains(fmt("settings.commands.restore_builtin.a11y", astraEntry.phrase)),
                "\(code): restore builtin button missing"
            )
            XCTAssertTrue(
                sectionTexts.contains(fmt("settings.commands.add_custom_a11y", astraEntry.phrase)),
                "\(code): add custom alias plus button missing"
            )
            if lang == .english {
                XCTAssertFalse(sectionTexts.contains { $0.contains("zmieniona") }, "Polish custom badge leaked into English UI")
                XCTAssertFalse(sectionTexts.contains("Moje komendy"), "Polish heading leaked into English UI")
            }
            try exportPreview("basic-commands-\(code)-compact", from: sectionWindow, to: previews)

            // 2. Built-in phrase editor sheet in PL and EN.
            let editorView = BuiltinCommandPhraseEditor(settings: settings, entry: astraEntry)
            let probe = NSHostingView(rootView: editorView.environment(\.colorScheme, .dark))
            let editorSize = NSSize(width: 430, height: max(300, probe.fittingSize.height))
            let editorWindow = makeOffscreenWindow(view: editorView, size: editorSize)
            defer { editorWindow.close() }
            _ = AccessibleTexts.all(in: editorWindow)
            try await Task.sleep(for: .milliseconds(80))
            editorWindow.contentView?.layoutSubtreeIfNeeded()

            let editorTexts = AccessibleTexts.all(in: editorWindow)
            XCTAssertTrue(editorTexts.contains(tr("settings.commands.builtin_editor.title")), "\(code): editor title missing")
            XCTAssertTrue(
                editorTexts.contains(fmt("settings.commands.builtin_editor.default_phrase", astraEntry.phrase)),
                "\(code): editor default phrase missing"
            )
            XCTAssertTrue(
                editorTexts.contains(fmt("settings.commands.builtin_editor.preview_exact", "Tryb wideo")),
                "\(code): editor live preview missing"
            )
            XCTAssertTrue(
                editorTexts.contains(fmt("settings.commands.builtin_editor.scope_note", astraEntry.phrase)),
                "\(code): editor scope note missing"
            )
            XCTAssertTrue(
                editorTexts.contains(tr("settings.commands.restore_builtin.action"))
                    || editorTexts.contains(fmt("settings.commands.restore_builtin.a11y", astraEntry.phrase)),
                "\(code): editor restore action missing"
            )
            XCTAssertTrue(editorTexts.contains(tr("settings.alias.save")), "\(code): save button missing")
            XCTAssertTrue(editorTexts.contains(tr("settings.alias.cancel")), "\(code): cancel button missing")
            try exportPreview("basic-commands-editor-\(code)", from: editorWindow, to: previews)
        }
    }

    /// One open sheet follows the interface language. Exports it untouched as `commands-(pl|en).png`.
    func testOpenSheetFollowsTheInterfaceLanguage() async throws {
        let previews = try previewFolder()
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        AccessibleTexts.enable(true)
        let suite = "app.glide.tests.basic-commands-language-\(UUID().uuidString)"
        suites.append(suite)
        let settings = AppSettings(defaults: try XCTUnwrap(InMemoryDefaults(suiteName: suite)), preferredLanguages: ["en-US"])
        settings.interfaceLanguage = .polish
        let window = makeOffscreenWindow(view: SettingsCommandsSectionView(settings: settings), size: NSSize(width: 860, height: 2_500))
        defer { window.close() }
        for (language, code) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            settings.interfaceLanguage = language
            _ = AccessibleTexts.all(in: window)
            try await Task.sleep(for: .milliseconds(80))
            window.contentView?.layoutSubtreeIfNeeded()
            let texts = AccessibleTexts.all(in: window)
            for entry in SettingsCommandCatalog.allEntries {
                XCTAssertTrue(texts.contains(entry.phrase), "\(code): \(entry.phrase) missing")
                let other = language == .polish ? entry.english : entry.polish
                XCTAssertFalse(texts.contains(other.phrase), "\(code): \(other.phrase) leaked")
            }
            try exportPreview("commands-\(code)", from: window, to: previews)
        }
    }

    /// The model commands turned off, first alone and then with their phrase given to a shortcut: the switch, the state
    /// and the conflict are said in words, and what stops a recording has no switch.
    func testDisabledCommandAndConflictExposeLocalizedStateInPolishAndEnglish() async throws {
        let previews = try previewFolder()
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        AccessibleTexts.enable(true)
        let astra = try XCTUnwrap(SettingsCommandCatalog.basicEntry(id: "astra"))
        let finish = try XCTUnwrap(SettingsCommandCatalog.basicEntry(id: "finish"))

        for (lang, code) in [(InterfaceLanguage.polish, "pl"), (InterfaceLanguage.english, "en")] {
            let suite = "app.glide.tests.basic-commands-off-\(code)-\(UUID().uuidString)"
            suites.append(suite)
            let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite), code)
            defaults.removePersistentDomain(forName: suite)
            let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
            settings.interfaceLanguage = lang
            let language = settings.resolvedInterfaceLanguage
            func tr(_ key: String) -> String { L10n.tr(key, language: language) }
            func fmt(_ key: String, _ arg: String) -> String { L10n.format(key, language: language, arg) }
            func texts(height: CGFloat, preview: String? = nil) async throws -> [String] {
                let window = makeOffscreenWindow(view: SettingsCommandsSectionView(settings: settings, compact: true),
                                                 size: NSSize(width: 460, height: height))
                defer { window.close() }
                _ = AccessibleTexts.all(in: window)
                try await Task.sleep(for: .milliseconds(80))
                window.contentView?.layoutSubtreeIfNeeded()
                if let preview { try exportPreview(preview, from: window, to: previews) }
                return AccessibleTexts.all(in: window)
            }
            let height = SettingsWindowController.minimumContentSize.height
            let modelSwitch = fmt("settings.commands.switch.a11y", tr("settings.commands.family.model"))
            let astraOff = "\(astra.phrase), \(tr("settings.commands.off_badge"))"
            let conflict = fmt("settings.commands.conflict", astra.phrase)

            XCTAssertTrue(settings.disableCommand(.model), code)
            let off = try await texts(height: height, preview: "basic-commands-off-\(code)-compact")
            XCTAssertTrue(off.contains(modelSwitch), "\(code): switch missing: \(off)")
            XCTAssertTrue(off.contains(astraOff), "\(code): the row doesn't say it is off: \(off)")
            XCTAssertFalse(off.contains(conflict), "\(code): a conflict without a shortcut")

            settings.saveAlias(CommandAlias(phrase: astra.phrase, targetID: "show"))
            let taken = try await texts(height: height, preview: "basic-commands-conflict-\(code)-compact")
            XCTAssertTrue(taken.contains(conflict), "\(code): conflict missing: \(taken)")
            XCTAssertTrue(taken.contains(astraOff), "\(code): the command came back by itself")

            // The whole sheet: a lock instead of a switch, and the way back to defaults.
            let sheet = try await texts(height: 4_000, preview: "basic-commands-locked-\(code)-compact")
            XCTAssertTrue(sheet.contains(fmt("settings.commands.always_on.a11y", finish.phrase)), "\(code): lock missing")
            XCTAssertFalse(sheet.contains(fmt("settings.commands.switch.a11y", finish.phrase)), "\(code): Stop has a switch")
            XCTAssertFalse(sheet.contains(fmt("settings.commands.edit_builtin.a11y", finish.phrase)),
                           "\(code): the phrase of a stopping command can be edited")
            XCTAssertTrue(sheet.contains(fmt("settings.commands.add_custom_a11y", finish.phrase)), "\(code): plus missing")
            XCTAssertTrue(sheet.contains(tr("settings.commands.restore_all")), "\(code): restore missing")
            if lang == .english {
                XCTAssertFalse(sheet.contains { $0.contains("wyłączona") }, "Polish state leaked into English UI")
            }
        }
    }
}
