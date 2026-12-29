import AppKit
import GlideCore
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide

/// The hint above a new skill, in windows that never come on screen. Copies go to a list instead of the clipboard.
@MainActor
final class SkillAuthoringHintTests: XCTestCase {
    private var temp: URL!
    private var store: SkillLibraryStore!
    private var library: SkillLibrary!
    private var copied: [String] = []
    private var announced: [String] = []

    override func setUp() async throws {
        try await super.setUp()
        temp = FileManager.default.temporaryDirectory.appending(path: "hg-skill-hint-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        AppLocalization.shared.setSelection(.polish)
        store = SkillLibraryStore(root: temp.appending(path: "Skills"), keychain: FakeSkillIntegrityKeychain())
        library = SkillLibrary(store: store, studioMode: GlideStudioMode(defaults: InMemoryDefaults()), offscreen: true,
                               announce: { [unowned self] in announced.append($0) }, yieldToPreviousApp: {})
        AccessibleTexts.enable(true)
    }

    override func tearDown() async throws {
        AccessibleTexts.enable(false)
        NSApplication.shared.appearance = nil
        (library, store) = (nil, nil)
        try? FileManager.default.removeItem(at: temp)
        AppLocalization.shared.resetToSystem()
        try await super.tearDown()
    }

    // MARK: Helpers

    private func host(_ size: CGSize = CGSize(width: 540, height: 760)) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.sharingType = .none
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = SettingsTheme.nsCanvas
        window.contentView = NSHostingView(rootView: SkillDraftSheet(library: library, copyText: { [unowned self] in copied.append($0) }))
        window.setContentSize(size)
        return window
    }

    private func close(_ window: NSWindow) {
        window.contentView = nil
        window.close()
    }

    private func texts(_ window: NSWindow) async throws -> [String] {
        for _ in 0..<4 {
            window.contentView?.layoutSubtreeIfNeeded()
            _ = AccessibleTexts.all(in: window)
            try await Task.sleep(for: .milliseconds(30))
        }
        return AccessibleTexts.all(in: window)
    }

    /// SwiftUI's nodes answer these selectors without adopting the protocol.
    private func button(_ label: String, in window: NSWindow) -> NSObject? {
        var seen = Set<ObjectIdentifier>()
        func find(_ object: NSObject) -> NSObject? {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return nil }
            func read(_ name: String) -> Any? { object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil }
            if (read("accessibilityRole") as? String) == NSAccessibility.Role.button.rawValue,
               [read("accessibilityLabel") as? String, read("accessibilityTitle") as? String].contains(label) { return object }
            for child in (read("accessibilityChildren") as? [Any])?.compactMap({ $0 as? NSObject }) ?? [] { if let found = find(child) { return found } }
            for child in (object as? NSView)?.subviews ?? [] { if let found = find(child) { return found } }
            return nil
        }
        return window.contentView.flatMap(find)
    }

    private func picture(_ window: NSWindow, _ name: String) throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HG_RENDERS"] ?? temp.path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("skill-wskazowka-\(name).png")
        XCTAssertTrue(window.uiDebugSnapshot(to: url).hasPrefix("window "))
        XCTAssertGreaterThan(try Data(contentsOf: url).count, 5_000, name)
    }

    // MARK: Tests

    /// Pictures go to `HG_RENDERS`.
    func testANewSkillOffersThePromptInBothModesLanguagesAndLooks() async throws {
        for (language, code) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            AppLocalization.shared.setSelection(language)
            for (look, appearance) in [("ciemny", NSAppearance.Name.darkAqua), ("jasny", .aqua)] {
                NSApplication.shared.appearance = NSAppearance(named: appearance)
                for mode in SkillDraftState.InputMode.allCases {
                    let name = "\(mode == .form ? "formularz" : "wklej")-\(code)-\(look)"
                    library.beginNewDraft()
                    library.draft?.mode = mode
                    library.draft?.name = "private-name"
                    library.draft?.instructions = "PRIVATE-BODY"
                    library.draft?.rawMarkdown = "PRIVATE-RAW"
                    let draft = try XCTUnwrap(library.draft)
                    (copied, announced) = ([], [])

                    let window = host()
                    defer { close(window) }
                    let shown = try await texts(window)
                    let steps = L10n.format("skills.draft.agent_steps_format", L10n.tr("skills.draft.mode_raw"))
                    for text in [L10n.tr("skills.draft.agent_model"), steps] { XCTAssertTrue(shown.contains(text), "\(name): \(text) in \(shown)") }
                    XCTAssertEqual(copied, [], "only a press copies")
                    try picture(window, name)

                    let copy = try XCTUnwrap(button(L10n.tr("skills.draft.agent_copy"), in: window), name)
                    _ = copy.perform(NSSelectorFromString("accessibilityPerformPress"))
                    try await eventually { self.button(L10n.tr("ui.copied"), in: window) != nil }
                    XCTAssertNotNil(button(L10n.tr("ui.copied"), in: window), name)
                    try picture(window, "\(name)-skopiowano")
                    XCTAssertEqual(copied, [SkillAuthoring.prompt], "the prompt alone, without the draft")
                    XCTAssertEqual(announced, [L10n.tr("ui.copied")])
                    XCTAssertEqual(library.draft, draft, "copying changes nothing in the draft")
                    library.discardDraft()
                }
            }
        }

        AppLocalization.shared.setSelection(.polish)
        library.beginNewDraft()
        let smallest = host(CGSize(width: 460, height: 380))
        defer { close(smallest) }
        _ = try await texts(smallest)
        try picture(smallest, "najmniejsze-okno-pl")
    }

    func testNoHintForAReviewAnEditAnImportOrAProposal() async throws {
        let markdown = "---\nname: \"alpha\"\ndescription: \"Synthetic.\"\n---\n\nStep one.\n"
        _ = try await store.approve(markdown: markdown)
        let base = try await store.editBase(name: "alpha")
        let source = SkillImport(name: "beta", files: ["SKILL.md": Data(markdown.replacingOccurrences(of: "alpha", with: "beta").utf8)],
                                 emptyFolders: [], existing: nil)
        let proposal = SkillProposal(id: UUID(), content: MCPSkillProposal(name: "alpha", change: .add(markdown: markdown)),
                                     baseDigest: nil, author: "Agent A", isAuthorConfirmed: false)
        library.beginNewDraft()
        library.draft?.name = "alpha"
        library.draft?.description = "Synthetic."
        library.draft?.instructions = "Step one."
        XCTAssertTrue(library.advanceDraftToReview())
        let review = try XCTUnwrap(library.draft)
        library.discardDraft()

        for (name, draft) in [("review", review), ("edit", try SkillDraftState(editing: base)),
                              ("import", try SkillDraftState(importing: source)), ("proposal", try SkillDraftState(reviewing: proposal, base: nil))] {
            library.draft = draft
            let window = host()
            defer { close(window) }
            let shown = try await texts(window)
            // The sheet itself is there, so a missing hint means something.
            XCTAssertTrue(shown.contains(L10n.tr("skills.draft.cancel")), "\(name): \(shown)")
            XCTAssertFalse(shown.contains(L10n.tr("skills.draft.agent_model")), name)
            XCTAssertNil(button(L10n.tr("skills.draft.agent_copy"), in: window), name)
            library.draft = nil
        }
    }
}
