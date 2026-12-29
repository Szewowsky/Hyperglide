import AppKit
import GlideCore
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide

@MainActor
final class SkillBarAndVoiceFlowTests: XCTestCase {
    /// Wraps 13's `DemoWindow` to hold a read specifically once `SkillRun` has started (not during pre-run check).
    @MainActor
    private final class GatedDemoWindow: SkillWindowSource, SkillWindowHands {
        let base = DemoWindow()
        var holdWhen: (() -> Bool)?
        var pending: CheckedContinuation<Void, Never>?

        func pointToWindow() async -> SkillWindowHandle? { await base.pointToWindow() }
        func canRead(_ window: SkillWindowHandle) -> Bool { base.canRead(window) }
        func read(_ window: SkillWindowHandle) async -> SkillWindowReading? {
            if holdWhen?() == true {
                holdWhen = nil
                await withCheckedContinuation { pending = $0 }
            }
            return await base.read(window)
        }
        func activate(_ window: SkillWindowHandle) async -> Bool { await base.activate(window) }
        func press(_ control: SkillControl, in window: SkillWindowHandle) async -> Bool { await base.press(control, in: window) }
        func change(_ edit: SkillFieldEdit, in window: SkillWindowHandle) async -> Bool { await base.change(edit, in: window) }
        func release() { base.release() }
    }

    private final class RecordingBarDelegate: PanelDelegate {
        var submit: (String) -> Void = { _ in }
        var stop: () -> Void = {}
        func panelSubmitted(_ text: String) { submit(text) }
        func panelRequestedStop() { stop() }
        func panelToggledVoice() {}
        func panelCancelledVoice() {}
        func panelRequestedNewConversation() {}
        func panelRequestedSettings() {}
        func panelSelectedModel(_ modelID: String) {}
    }

    private var root: URL!
    private var defaults: InMemoryDefaults!
    private var settings: AppSettings!
    private var studio: GlideStudioMode!
    private var keys: APIKeyStore!
    private var panel: CommandPanelController!
    private var delegate: RecordingBarDelegate!
    private var keychain: FakeSkillIntegrityKeychain!
    private var store: SkillLibraryStore!
    private var window: GatedDemoWindow!
    private var library: SkillLibrary!
    private var gate: SkillCommandGate!
    private var launcher: SkillCommandLauncher!
    private var sessions: [DemoSession] = []
    private var replies = ["click #1\nlook", "click #2\ndone"]
    private var nowUptime: TimeInterval = 500
    private var currentEvent: NSEvent?
    private var timeoutContinuations: [CheckedContinuation<Void, Error>] = []
    private var isBusyElsewhere = false
    private var stoppedCount = 0
    private var agentSubmitted: [String] = []
    private var acting: [Bool] = []

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hg14fix-\(UUID().uuidString)")
        defaults = InMemoryDefaults()
        settings = AppSettings(defaults: defaults)
        studio = GlideStudioMode(defaults: defaults)
        studio.isManual = false
        studio.showCommandBarInCapture = false
        studio.showConfirmationInCapture = false
        studio.showNoteShelfInCapture = false
        studio.showOrbInCapture = false
        studio.showBubbleInCapture = false

        keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { _ in nil })
        keys.usesKeychain = false

        panel = CommandPanelController(settings: settings, offscreen: true, keys: keys, studioMode: studio, defaults: defaults)
        panel.uptime = { [unowned self] in self.nowUptime }
        panel.currentInputEvent = { [unowned self] in self.currentEvent }
        panel.isVoiceOverRunning = { false }
        panel.scheduleCaptureReveal = { _, action in
            let task = Task { @MainActor in action() }
            return { task.cancel() }
        }
        panel.sleepForConfirmationTimeout = { [weak self] _ in
            try await withCheckedThrowingContinuation { self?.timeoutContinuations.append($0) }
        }

        keychain = FakeSkillIntegrityKeychain()
        store = SkillLibraryStore(root: root, keychain: keychain, now: { Date(timeIntervalSince1970: 1_700_000_000) })
        window = GatedDemoWindow()
        let baseSetup = SkillReviewSetup(
            windows: window,
            catalogue: window.base.catalogue,
            recipient: { SkillRecipient(provider: "TestProvider", model: "Model-14") },
            run: SkillRunSetup(
                hands: window,
                makeSession: { [weak self] _, _ in
                    guard let self else { return nil }
                    let session = DemoSession(self.replies)
                    self.sessions.append(session)
                    return session
                },
                isBusyElsewhere: { [unowned self] in self.isBusyElsewhere }
            )
        )
        // W1: Use the exact same barStartCard wiring helper as AppDelegate.
        let wiredSetup = SkillCommandLauncher.wiringBarStartCard(into: baseSetup, panel: panel)
        library = SkillLibrary(store: store, studioMode: studio, offscreen: true, reviewSetup: wiredSetup, announce: { _ in }, yieldToPreviousApp: {})
        library.review?.onActing = { [weak self] in self?.acting.append($0) }
        gate = SkillCommandGate(
            skill: { [weak self] in self?.library.review?.model },
            expand: { [unowned self] in self.settings.commandRequest(for: $0) }
        )
        launcher = SkillCommandLauncher(
            library: library,
            panel: panel,
            gate: gate,
            speechLocale: { [unowned self] in self.settings.speechLocale.identifier },
            isBusyElsewhere: { [unowned self] in self.isBusyElsewhere },
            stopAll: { [weak self] in
                self?.stoppedCount += 1
                self?.panel.cancelSkillStartConsent()
                self?.library.review?.model?.stopRun()
            }
        )
        launcher.attachToPanel()

        delegate = RecordingBarDelegate()
        delegate.submit = { [weak self] text in
            guard let self else { return }
            Task { @MainActor in
                let handled = await self.launcher.handleRawInput(text, source: .typed, preserveDraft: self.panel.preserveDraftIfEmpty)
                if !handled {
                    self.agentSubmitted.append(text)
                }
            }
        }
        delegate.stop = { [weak self] in
            self?.stoppedCount += 1
            self?.panel.cancelSkillStartConsent()
            self?.library.review?.model?.stopRun()
        }
        panel.delegate = delegate
        AccessibleTexts.enable(true)
        AppLocalization.shared.setSelection(.polish)
    }

    override func tearDown() async throws {
        AccessibleTexts.enable(false)
        timeoutContinuations.forEach { $0.resume(throwing: CancellationError()) }
        timeoutContinuations = []
        panel.cancelSkillStartConsent()
        library.review?.closeNow()
        library.closeWindowForTesting()
        panel.hide()
        if let root { try? FileManager.default.removeItem(at: root) }
        AppLocalization.shared.resetToSystem()
        try await super.tearDown()
    }

    private func approveSkill(name: String, description: String, body: String = "Sprawdź film i przejdź dalej.") async throws -> VerifiedSkillSnapshot {
        let md = try SkillDocument.buildMarkdown(name: name, description: description, instructions: body)
        return try await store.approve(
            markdown: md,
            author: SkillRevisionRecord.localAuthor,
            assignments: SkillLocalAssignments(requiredData: ["Tytuł"], apps: ["test.browser"])
        )
    }

    private func writeUnverifiedDraft(name: String) throws {
        let folder = root.appendingPathComponent("items/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let md = try SkillDocument.buildMarkdown(name: name, description: "Niezweryfikowany szkic", instructions: "Nie uruchamiaj.")
        try Data(md.utf8).write(to: folder.appendingPathComponent("SKILL.md"))
    }

    private func clickEvent(at timestamp: TimeInterval, synthetic: Bool = false) -> NSEvent {
        let event = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: .zero,
            modifierFlags: [],
            timestamp: timestamp,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        )!
        if synthetic, let cg = event.cgEvent {
            cg.setIntegerValueField(.eventSourceUserData, value: SyntheticInput.eventTag)
            return NSEvent(cgEvent: cg) ?? event
        }
        return event
    }

    private func keyEvent(keyCode: UInt16, at timestamp: TimeInterval, modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: timestamp,
            windowNumber: 0,
            context: nil,
            characters: keyCode == 49 ? " " : "\r",
            charactersIgnoringModifiers: keyCode == 49 ? " " : "\r",
            isARepeat: isRepeat,
            keyCode: keyCode
        )!
    }

    private func settle(_ rounds: Int = 5) async {
        for _ in 0..<rounds { await Task.yield() }
    }

    private func configureReviewClock(_ review: SkillReviewModel) {
        review.uptime = { [unowned self] in self.nowUptime }
        review.currentInput = { [unowned self] in DeliberateDecisionInput(kind: .click, timestamp: self.nowUptime) }
        review.isVoiceOverRunning = { false }
    }

    private func accessibleTexts(in view: some View, size: NSSize = NSSize(width: 520, height: 320)) async throws -> String {
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        win.sharingType = .none
        win.appearance = NSAppearance(named: .darkAqua)
        win.alphaValue = 0
        win.ignoresMouseEvents = true
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        win.contentView = host
        win.orderFrontRegardless()
        defer {
            win.contentView = nil
            win.orderOut(nil)
        }
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            _ = AccessibleTexts.all(in: win)
            try await Task.sleep(for: .milliseconds(30))
        }
        return AccessibleTexts.all(in: win).joined(separator: "\n")
    }

    private func renderPNG(of view: some View, size: NSSize, filename: String) throws -> URL? {
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        XCTAssertGreaterThan(rep.pixelsWide, 0)
        guard let outDir = ProcessInfo.processInfo.environment["HG_OUT"], !outDir.isEmpty else {
            return nil
        }
        let dirURL = URL(fileURLWithPath: outDir, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let url = dirURL.appendingPathComponent(filename)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: url)
        return url
    }

    // MARK: - W4: Explicit selection, default highlight, arrow over exact match, Esc, capture hiding

    func testSlashListDefaultHighlightIsNotSelectionAndArrowOverridesExactMatch() async throws {
        _ = try await approveSkill(name: "foo", description: "Krótka nazwa")
        _ = try await approveSkill(name: "foo-bar", description: "Dłuższa nazwa")
        _ = try await approveSkill(name: "youtube-studio", description: "SEKRET-OPIS-YOUTUBE")
        _ = try await approveSkill(name: "youtube-shorts", description: "Pionowe wideo")
        try writeUnverifiedDraft(name: "draft-only")

        studio.showCommandBarInCapture = true
        panel.show()

        // Default highlight is NOT a selection on `/` or `/you`.
        panel.model.input = "/"
        try await eventually { !self.panel.model.skillSlash.items.isEmpty }
        XCTAssertTrue(panel.model.isShowingSkillSlash)
        XCTAssertNil(panel.model.skillSlash.selectedIndex)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        panel.model.onReturn()
        await settle()
        XCTAssertNil(library.review?.model, "Bare / must NOT launch the first skill without explicit selection")
        XCTAssertEqual(panel.model.input, "/")

        panel.model.input = "/you"
        await settle()
        XCTAssertEqual(panel.model.skillSlash.items.map(\.name), ["youtube-shorts", "youtube-studio"],
                       "Unverified draft must not appear in slash list")
        XCTAssertNil(panel.model.skillSlash.selectedIndex)
        panel.model.onReturn()
        await settle()
        XCTAssertNil(library.review?.model, "/you with multiple matches must NOT launch first item without arrow/Tab/click")
        XCTAssertEqual(panel.model.input, "/you")

        // Esc closes list WITHOUT losing input and stays hidden (.none) because `/` remains in field.
        panel.model.onEscape()
        XCTAssertFalse(panel.model.isShowingSkillSlash)
        XCTAssertEqual(panel.model.input, "/you")
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "Bar must stay .none after Esc while / command stays in field")

        // W4: On `/foo` (where `foo` is exact match), pressing ↓ twice selects `foo-bar` and Enter opens `foo-bar`.
        panel.model.input = "/foo"
        try await eventually { !self.panel.model.skillSlash.items.isEmpty }
        XCTAssertEqual(panel.model.skillSlash.items.map(\.name), ["foo", "foo-bar"])
        XCTAssertNil(panel.model.skillSlash.selectedIndex)
        XCTAssertTrue(panel.moveSkillSlashSelection(by: 1)) // -> foo (index 0)
        XCTAssertEqual(panel.model.skillSlash.selectedItem?.name, "foo")
        XCTAssertTrue(panel.moveSkillSlashSelection(by: 1)) // -> foo-bar (index 1)
        XCTAssertEqual(panel.model.skillSlash.selectedItem?.name, "foo-bar")
        panel.model.onReturn()
        for _ in 0..<30 where library.review?.model == nil { await Task.yield() }
        XCTAssertEqual(library.review?.model?.skill.document.name, "foo-bar",
                       "Enter after arrow selection must open the actually selected row even when another item is an exact match")
        XCTAssertTrue(sessions.isEmpty)
        library.review?.closeNow()
        await settle()

        // Tab completes keeping literal trailing arguments intact.
        panel.model.input = "/you SEKRET-ARG /tmp/plik"
        try await eventually { !self.panel.model.skillSlash.items.isEmpty }
        XCTAssertTrue(panel.moveSkillSlashSelection(by: 1))
        XCTAssertTrue(panel.moveSkillSlashSelection(by: 1))
        XCTAssertTrue(panel.autocompleteSkillSlash())
        XCTAssertEqual(panel.model.input, "/youtube-studio SEKRET-ARG /tmp/plik")
    }

    func testReopenedListDoesNotShowOrAcceptAStaleRevision() async throws {
        _ = try await approveSkill(name: "demo", description: "Test")
        panel.show()
        panel.model.input = "/dem"
        try await eventually { !self.panel.model.skillSlash.items.isEmpty }
        let old = try XCTUnwrap(panel.model.skillSlash.items.first)
        panel.model.onEscape()
        try Data("changed".utf8).write(to: root.appendingPathComponent("items/demo/SKILL.md"))
        panel.model.input = "/demo"
        XCTAssertTrue(panel.model.skillSlash.items.isEmpty)
        panel.model.onSkillSlashSelect(old)
        await panel.refreshSkillCandidatesNow()
        XCTAssertTrue(panel.model.skillSlash.items.isEmpty)
        XCTAssertNil(library.review?.model)
    }

    func testClickAndTabPreserveArgumentsAfterAnInlineColon() async throws {
        _ = try await approveSkill(name: "demo", description: "Test")
        panel.show()
        let args = "https://a.pl  10:30\nlinia 2"
        panel.model.input = "/dem:" + args
        try await eventually { !self.panel.model.skillSlash.items.isEmpty }
        XCTAssertTrue(panel.autocompleteSkillSlash())
        XCTAssertEqual(panel.model.input, "/demo " + args)
        panel.model.input = "/demo:" + args
        try await eventually { !self.panel.model.skillSlash.items.isEmpty }
        let candidate = try XCTUnwrap(panel.model.skillSlash.items.first)
        panel.model.onSkillSlashSelect(candidate)
        try await eventually { self.library.review?.model != nil }
        XCTAssertEqual(library.review?.model?.request.goal, args)
    }

    func testSettlingTranscriptHidesBeforeAnotherFrameAndWhileSwitchingWords() async throws {
        studio.showCommandBarInCapture = true
        panel.show()
        panel.model.settlingTranscript = "ordinary"
        await settle()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)
        panel.model.settlingTranscript = "/demo PRIVATE"
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        await settle()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
    }

    func testPrivateCommandCannotReplaceAnOpenActionOrJoinItsHistory() async throws {
        studio.showCommandBarInCapture = true
        studio.showConfirmationInCapture = true
        panel.show()
        let confirmation = Task { await self.panel.agentConfirm("Test?") }
        try await eventually { self.panel.model.confirmationID != nil }
        let original = panel.model.confirmationID
        panel.model.input = "/demo PRIVATE"
        await settle()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        panel.model.onReturn()
        XCTAssertEqual(panel.model.confirmationID, original)
        XCTAssertEqual(panel.model.input, "/demo PRIVATE")
        panel.stopFromOutside()
        _ = await confirmation.value
    }

    // MARK: - W2: Refusals without private names, transcript hiding, real AX tree check at readOnly

    func testRefusalsNeverLeakPrivateNamesAndTranscriptHidesBar() async throws {
        let secretA = "sekret-skill-alfa"
        let secretB = "sekret-skill-beta"
        let secretTyped = "SEKRET-LITEROWKA-99"
        _ = try await approveSkill(name: secretA, description: "Opis A")
        _ = try await approveSkill(name: secretB, description: "Opis B")

        let unknownMsg = CommandPanelController.describeSkillRefusal(.unknown(secretTyped))
        XCTAssertFalse(unknownMsg.contains(secretTyped), "Unknown refusal must never echo typed secret")
        let ambiguousMsg = CommandPanelController.describeSkillRefusal(.ambiguous([
            SkillSlashCandidate(name: secretA, description: "", revision: 1, combinedDigest: "a"),
            SkillSlashCandidate(name: secretB, description: "", revision: 1, combinedDigest: "b"),
        ]))
        XCTAssertFalse(ambiguousMsg.contains(secretA), "Ambiguous refusal must never echo skill names")
        XCTAssertFalse(ambiguousMsg.contains(secretB), "Ambiguous refusal must never echo skill names")
        let questionMsg = CommandPanelController.describeSkillRefusal(.questionNotAllowed)
        XCTAssertFalse(questionMsg.isEmpty)

        // Capture hiding for explicit skill commands in input, liveTranscript, and settlingTranscript.
        studio.showCommandBarInCapture = true
        panel.show()
        await settle()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)

        panel.model.liveTranscript = "uruchom skill \(secretA): SEKRET-DANE"
        await settle()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "Explicit skill command in liveTranscript must hide bar")
        panel.model.liveTranscript = nil
        await settle()

        panel.model.settlingTranscript = "/\(secretA) SEKRET-DANE"
        await settle()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "Explicit slash command in settlingTranscript must hide bar")
        panel.model.settlingTranscript = nil
        await settle()

        panel.model.input = "uruchom skill \(secretA): SEKRET-DANE"
        await settle()
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "Explicit voice command in input must hide bar")
    }

    func testStartCardRealAccessibilityTreeExposesOnlyPublicMetadataWhenReadOnly() async throws {
        let secretName = "sekret-skill-nazwa"
        let secretArg = "SEKRET-ARGUMENT-14"
        _ = try await approveSkill(name: secretName, description: "SEKRET-OPIS-14")

        let opened = await launcher.handleRawInput("/\(secretName) \(secretArg)", source: .typed)
        XCTAssertTrue(opened)
        let review = try XCTUnwrap(library.review?.model)
        configureReviewClock(review)
        review.setData("SEKRET-NOWY-TYTUL", for: .title)
        await review.pointToWindow()
        XCTAssertTrue(review.canStart)

        // Default: both review window and bar start card are hidden from capture.
        studio.showCommandBarInCapture = true
        studio.showConfirmationInCapture = false
        review.askToStart()
        await settle(10)

        let card = try XCTUnwrap(panel.model.skillStartCard)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "Start card must be hidden by default")
        XCTAssertTrue(card.privateInCapture)
        XCTAssertEqual(library.review?.window?.sharingType, NSWindow.SharingType.none)

        // Enable question capture -> .readOnly on bar ONLY, private review stays .none.
        studio.showConfirmationInCapture = true
        await settle(5)
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)
        XCTAssertEqual(library.review?.window?.sharingType, NSWindow.SharingType.none)

        // W2: Walk the ACTUAL rendered accessibility tree of CommandPanelView while readOnly.
        let axText = try await accessibleTexts(in: CommandPanelView(model: panel.model, meter: panel.meter, pointer: CommandBarPointer()))
        XCTAssertTrue(axText.contains(L10n.tr("skills.start_card.title")))
        XCTAssertTrue(axText.contains(card.summary.text))
        XCTAssertTrue(axText.contains(L10n.tr("bar.confirm.cancel")))
        XCTAssertTrue(axText.contains(L10n.tr("skills.run.start")))
        for secret in [secretName, secretArg, "SEKRET-OPIS-14", "SEKRET-NOWY-TYTUL", window.base.channel, window.base.title, window.base.film] {
            XCTAssertFalse(axText.contains(secret), "Rendered AX tree leaked secret when readOnly: \(secret)")
        }

        // Too-early click (< 0.4 s) is refused.
        nowUptime = 500.2
        currentEvent = clickEvent(at: nowUptime)
        panel.model.onSkillStartAnswer(card.id, true)
        XCTAssertTrue(panel.model.skillStartCard?.attemptRefused == true)
        XCTAssertTrue(sessions.isEmpty)

        // Return NEVER approves (even after 0.4 s).
        nowUptime = 501.0
        currentEvent = keyEvent(keyCode: 36, at: nowUptime)
        panel.model.onReturn()
        XCTAssertTrue(panel.model.skillStartCard?.attemptRefused == true)
        XCTAssertTrue(sessions.isEmpty)

        // Synthetic click NEVER approves.
        currentEvent = clickEvent(at: nowUptime, synthetic: true)
        panel.model.onSkillStartAnswer(card.id, true)
        XCTAssertTrue(sessions.isEmpty)

        // W3: Dictated "tak" while start card is open NEVER approves and NEVER goes to agent.
        let takHandled = await launcher.handleRawInput("tak", source: .voice)
        XCTAssertTrue(takHandled)
        XCTAssertEqual(panel.model.skillStartCard?.voiceRefusal, L10n.tr("standby.approve_by_click"))
        XCTAssertTrue(agentSubmitted.isEmpty)
        XCTAssertTrue(sessions.isEmpty)

        // Conscious click after 0.4 s approves and runs to "Twoja kolej".
        nowUptime = 502.0
        currentEvent = clickEvent(at: nowUptime)
        panel.model.onSkillStartAnswer(card.id, true)
        for _ in 0..<40 where review.run?.ending == nil { await Task.yield() }
        XCTAssertEqual(review.run?.ending, .lastStep)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(window.base.presses, [window.base.moreName, window.base.basicName])
    }

    // MARK: - W3: askSkillStartConsent refuses when another question is open (never replaces)

    func testAskSkillStartConsentRefusesWhenAnotherQuestionIsOpen() async throws {
        // 1. Existing Apple Speech consent card must stay untouched.
        let speechID = panel.requestAppleSpeechConsent()
        XCTAssertNotNil(speechID)
        let outcomeWithSpeech = await panel.askSkillStartConsent(summary: SkillPublicSummary(source: .library, materials: 1))
        XCTAssertEqual(outcomeWithSpeech, .busy)
        XCTAssertEqual(panel.model.appleSpeechRequestID, speechID, "Apple Speech card must not be replaced")
        XCTAssertNil(panel.model.skillStartCard)
        panel.cancelAppleSpeechConsent()

        // 2. Existing action confirmation must stay untouched.
        let confirmTask = Task { @MainActor in
            await self.panel.agentConfirm("Wysłać test?")
        }
        await settle(5)
        let confirmID = try XCTUnwrap(panel.model.confirmationID)
        let outcomeWithConfirm = await panel.askSkillStartConsent(summary: SkillPublicSummary(source: .library, materials: 1))
        XCTAssertEqual(outcomeWithConfirm, .busy)
        XCTAssertEqual(panel.model.confirmationID, confirmID, "Action confirmation must not be replaced")
        // W3: Dictated "tak" while confirmation is open must NOT approve and must NOT reach agent.
        let takOnConfirm = await launcher.handleRawInput("tak", source: .voice)
        XCTAssertTrue(takOnConfirm)
        XCTAssertEqual(panel.model.confirmationVoiceRefusal, L10n.tr("standby.approve_by_click"))
        XCTAssertEqual(panel.model.confirmationID, confirmID)
        XCTAssertTrue(agentSubmitted.isEmpty)
        panel.stopFromOutside()
        _ = await confirmTask.value
        await settle(5)

        // 3. Existing handover offer must stay untouched.
        let codex = HandoverSuccessor(
            providerID: "codex",
            modelID: "codex/gpt-6.3-astra",
            providerName: "Codex",
            modelDisplayName: "gpt-6.3-astra"
        )
        let offer = HandoverOffer(
            limitedProvider: .claude,
            resetsAt: Date().addingTimeInterval(3600),
            resetDateIsTrusted: true,
            successor: codex,
            payload: .init(includesStepLog: true, mayIncludeScreenshot: true),
            isMidTask: true,
            readiness: .checking
        )
        let handoverTask = Task { @MainActor in
            await self.panel.agentAskHandover(offer)
        }
        await settle(5)
        let handoverID = try XCTUnwrap(panel.model.handoverRequestID)
        let outcomeWithHandover = await panel.askSkillStartConsent(summary: SkillPublicSummary(source: .library, materials: 1))
        XCTAssertEqual(outcomeWithHandover, .busy)
        XCTAssertEqual(panel.model.handoverRequestID, handoverID, "Handover card must not be replaced")
        panel.cancelHandover()
        _ = await handoverTask.value
        await settle(5)

        // 4. Existing skill start card must stay untouched.
        let firstTask = Task { @MainActor in
            await self.panel.askSkillStartConsent(summary: SkillPublicSummary(source: .library, materials: 1))
        }
        await settle(5)
        let firstID = try XCTUnwrap(panel.model.skillStartCard?.id)
        let secondOutcome = await panel.askSkillStartConsent(summary: SkillPublicSummary(source: .library, materials: 2))
        XCTAssertEqual(secondOutcome, .busy)
        XCTAssertEqual(panel.model.skillStartCard?.id, firstID)
        panel.cancelSkillStartConsent()
        _ = await firstTask.value
    }

    // MARK: - W5: Reopen with different args & async re-check after store read

    func testReopeningSameSkillWithDifferentArgsDoesNotSilentlyDropNewData() async throws {
        let skill = try await approveSkill(name: "args-skill", description: "Args")
        // Open with empty request -> reopening with new args replaces cleanly.
        XCTAssertTrue(library.review?.open(skill, request: SkillReviewRequest(origin: .library, goal: "")) == true)
        XCTAssertTrue(library.review?.open(skill, request: SkillReviewRequest(origin: .library, goal: "nowy cel")) == true)
        XCTAssertEqual(library.review?.model?.request.goal, "nowy cel")

        // Now has input ("nowy cel") -> reopening with different args MUST return false & ask to discard.
        XCTAssertFalse(library.review?.open(skill, request: SkillReviewRequest(origin: .library, goal: "jeszcze inny cel")) == true)
        XCTAssertEqual(library.review?.confirmsDiscard, true)
        XCTAssertEqual(library.review?.model?.request.goal, "nowy cel")
    }

    func testOpenVerifiedRechecksCurrencyAndBusyAfterAsyncRead() async throws {
        let approved = try await approveSkill(name: "note-taking", description: "Valid hyphenated skill")
        let candidate = SkillSlashCandidate(
            name: approved.document.name,
            description: approved.document.description,
            revision: approved.revision.revision,
            combinedDigest: approved.revision.combinedDigest
        )

        // Command became stale while readVerified was running.
        var stillCurrent = true
        let staleResult = await launcher.openVerified(
            candidate,
            args: "dane",
            rawInput: "/note-taking dane",
            isStillCurrent: {
                defer { stillCurrent = false }
                return stillCurrent
            }
        )
        // First call checks before await (true) then sets false -> after await returns false!
        XCTAssertFalse(staleResult)
        XCTAssertNil(library.review?.model)

        // Valid reopen succeeds for `note-taking`.
        let ok = await launcher.openVerified(candidate, args: "dane", rawInput: "/note-taking dane")
        XCTAssertTrue(ok)
        XCTAssertEqual(library.review?.model?.skill.document.name, "note-taking")
        XCTAssertEqual(library.review?.model?.request.goal, "dane")
    }

    // MARK: - 13 integration: /other & voice during running/paused skill, takeover after bar consent

    func testSlashAndVoiceDuringRunningAndPausedSkillGoThroughGateAndKeepNotePrivate() async throws {
        _ = try await approveSkill(name: "main-skill", description: "Main")
        _ = try await approveSkill(name: "other-skill", description: "Other")

        window.base.holdRead = false
        replies = ["click #1"] // Keep model waiting on step 2 so skill stays running.
        let opened = await launcher.handleRawInput("/main-skill", source: .typed)
        XCTAssertTrue(opened)
        let review = try XCTUnwrap(library.review?.model)
        configureReviewClock(review)
        await review.pointToWindow()
        review.askToStart()
        await settle(10)
        nowUptime = 502.0
        currentEvent = clickEvent(at: nowUptime)
        panel.model.onSkillStartAnswer(try XCTUnwrap(panel.model.skillStartCard?.id), true)
        for _ in 0..<40 where sessions.first?.sent.count != 2 { await Task.yield() }
        XCTAssertTrue(review.isRunning)

        // 1. Typing `/other-skill` and pressing Enter while running goes through gate -> pauses skill, keeps note private.
        panel.model.input = "/other-skill"
        await settle(5)
        panel.model.onReturn()
        await settle(5)
        XCTAssertEqual(review.interruption?.cause, .command("/other-skill", .typed))
        XCTAssertEqual(review.skill.document.name, "main-skill", "Must NOT switch to /other-skill while running")
        XCTAssertEqual(panel.model.input, "", "Private note must not remain in the bar field")
        XCTAssertEqual(panel.model.messages.last?.text, L10n.tr("skills.run.bar_paused"))

        // 2. Clicking a row in the `/` list while PAUSED also goes through gate -> updates private note only.
        panel.model.input = "/other"
        await settle(5)
        let otherCandidate = SkillSlashCandidate(name: "other-skill", description: "Other", revision: 1, combinedDigest: "unused")
        panel.model.onSkillSlashSelect(otherCandidate)
        await settle(5)
        XCTAssertEqual(review.interruption?.cause, .command("/other", .typed))
        XCTAssertEqual(review.skill.document.name, "main-skill")

        // 3. Explicit voice command while PAUSED also goes through gate.
        let voiceHandled = await launcher.handleRawInput("Uruchom skill other-skill: SEKRET-GLOS", source: .voice)
        XCTAssertTrue(voiceHandled)
        XCTAssertEqual(review.interruption?.cause, .command("Uruchom skill other-skill: SEKRET-GLOS", .voice))
        XCTAssertEqual(review.skill.document.name, "main-skill")
        XCTAssertTrue(agentSubmitted.isEmpty)
        XCTAssertEqual(sessions.count, 1)
    }

    func testBarConsentForFieldEditsKeepsValuesPrivateAndRechecksThem() async throws {
        let markdown = try SkillDocument.buildMarkdown(name: "film-test", description: "Test", instructions: "Wpisz dane.")
        let skill = try await store.approve(markdown: markdown, assignments: SkillLocalAssignments(requiredData: ["Tytuł", "Tagi"]))
        for changed in [true, false] {
            let form = ValuesWindow(polish: true)
            let session = DemoSession(["put title #1\nput tags #2\ndone"])
            let setup = SkillReviewSetup(windows: form, catalogue: form.catalogue,
                recipient: { SkillRecipient(provider: "Test", model: "Model") },
                run: SkillRunSetup(fillsFields: true, hands: form, makeSession: { _, _ in session }, isBusyElsewhere: { false }))
            let review = SkillReviewModel(skill: skill, request: SkillReviewRequest(),
                setup: SkillCommandLauncher.wiringBarStartCard(into: setup, panel: panel), verify: { _ in skill }, announce: { _ in })
            configureReviewClock(review)
            review.setData("SEKRET-PO", for: .title)
            review.setData("SEKRET-F", for: .tags)
            await review.pointToWindow()
            await review.chooseTags(.add)
            review.askToStart()
            try await eventually { self.panel.model.skillStartCard != nil }
            let card = try XCTUnwrap(panel.model.skillStartCard)
            XCTAssertEqual(card.summary, SkillPublicSummary(source: .library, materials: 2))
            XCTAssertTrue(form.edits.isEmpty && session.sent.isEmpty)
            if changed { form.title = "Inny" }
            nowUptime += 1
            currentEvent = clickEvent(at: nowUptime)
            panel.model.onSkillStartAnswer(card.id, true)
            try await eventually { review.question == nil && !review.isStarting }
            XCTAssertEqual(form.title, changed ? "Inny" : "SEKRET-PO")
            XCTAssertEqual(form.tags, ["a", "b", "c", "d", "e"] + (changed ? [] : ["SEKRET-F"]))
            XCTAssertEqual(form.edits.count, changed ? 0 : 2)
            XCTAssertEqual(session.sent.isEmpty, changed)
            XCTAssertFalse(session.sent.joined().contains("SEKRET"))
            XCTAssertEqual(review.run?.ending, changed ? nil : .lastStep)
        }
    }

    func testBarStartConsentUsesBeginClearsNoteAndHandlesTakeoverBeforeStart() async throws {
        _ = try await approveSkill(name: "takeover-skill", description: "Takeover")
        replies = ["click #1", "done"]
        let opened = await launcher.handleRawInput("/takeover-skill", source: .typed)
        XCTAssertTrue(opened)
        let review = try XCTUnwrap(library.review?.model)
        configureReviewClock(review)
        await review.pointToWindow()

        // First trigger a takeover during start after bar consent!
        var triggerTakeover = true
        window.base.onActivate = { [weak review] in
            if triggerTakeover {
                triggerTakeover = false
                review?.userTookOver()
            }
        }
        review.askToStart()
        await settle(10)
        nowUptime = 502.0
        currentEvent = clickEvent(at: nowUptime)
        panel.model.onSkillStartAnswer(try XCTUnwrap(panel.model.skillStartCard?.id), true)
        for _ in 0..<40 where review.interruption == nil { await Task.yield() }

        XCTAssertEqual(review.interruption?.cause, .takeover, "Takeover between bar consent and start() must pause cleanly")
        XCTAssertNil(review.note, "Bar consent approval must clear prior note")
        XCTAssertTrue(sessions.isEmpty, "No model call may happen after takeover before start()")

        // Deliberate click on "Kontynuuj bez zmian" resumes the EXACT same bar-approved plan!
        nowUptime = 504.0
        currentEvent = clickEvent(at: nowUptime)
        let resumeTask = review.continueUnchanged()
        XCTAssertNotNil(resumeTask, "self.approved must be set by bar consent so continueUnchanged() can start")
        await resumeTask?.value
        for _ in 0..<40 where review.run?.ending == nil { await Task.yield() }
        XCTAssertEqual(review.run?.ending, .lastStep)
        XCTAssertEqual(sessions.count, 1)
    }

    func testStartCardExpiryDeniesAndStopMenuPriorityAndHideBarDoesNotStopRun() async throws {
        _ = try await approveSkill(name: "demo-skill", description: "Opis")
        let opened = await launcher.handleRawInput("/demo-skill", source: .typed)
        XCTAssertTrue(opened)
        let review = try XCTUnwrap(library.review?.model)
        configureReviewClock(review)
        await review.pointToWindow()

        // 1. 60 s expiry denies with zero model calls.
        review.askToStart()
        await settle(10)
        XCTAssertTrue(panel.hasPendingSkillStartConsent)
        XCTAssertTrue(panel.hasPendingConfirmation)
        XCTAssertEqual(timeoutContinuations.count, 1)
        timeoutContinuations.removeFirst().resume()
        for _ in 0..<40 where panel.hasPendingSkillStartConsent || review.question != nil { await Task.yield() }
        XCTAssertEqual(review.startNotice, .expired)
        XCTAssertTrue(sessions.isEmpty)

        // 2. Stop in status menu is enabled while waiting on the start card, and stops it immediately.
        let stopMenuItem = NSMenuItem(title: L10n.tr("menu.stop_task"), action: nil, keyEquivalent: "")
        review.askToStart()
        for _ in 0..<30 where !panel.hasPendingSkillStartConsent { await Task.yield() }
        stopMenuItem.isEnabled = launcher.hasStoppableWork
        XCTAssertEqual(stopMenuItem.isEnabled, true, "Menu bar Stop Task must be enabled while skill start card waits")

        // Voice "stop" takes priority and stops immediately.
        let stopHandled = await launcher.handleRawInput("stop", source: .voice)
        XCTAssertTrue(stopHandled)
        for _ in 0..<30 where panel.hasPendingSkillStartConsent || review.question != nil { await Task.yield() }
        XCTAssertEqual(stoppedCount, 1)
        XCTAssertFalse(panel.hasPendingSkillStartConsent)

        // 3. Hiding the bar during an active skill run does NOT interrupt the skill.
        window.holdWhen = { [weak review] in review?.run != nil }
        review.askToStart()
        for _ in 0..<30 where !panel.hasPendingSkillStartConsent { await Task.yield() }
        nowUptime = 510.0
        currentEvent = clickEvent(at: nowUptime)
        let cardID = try XCTUnwrap(panel.model.skillStartCard?.id)
        panel.model.onSkillStartAnswer(cardID, true)
        for _ in 0..<60 where window.pending == nil { await Task.yield() }
        XCTAssertTrue(review.isRunning)
        stopMenuItem.isEnabled = launcher.hasStoppableWork
        XCTAssertEqual(stopMenuItem.isEnabled, true, "Menu bar Stop Task must remain enabled while skill runs")
        panel.hide()
        XCTAssertTrue(review.isRunning, "Hiding the command bar must NOT interrupt a running skill")
        window.pending?.resume()
        window.pending = nil
        for _ in 0..<60 where review.run?.ending == nil { await Task.yield() }
        XCTAssertEqual(review.run?.ending, .lastStep)
    }

    func testTamperedRevisionAndProductionCatalogueRemainBlocked() async throws {
        XCTAssertTrue(SkillFormCatalogue.production.profiles.isEmpty, "Production catalogue must stay empty")
        let prodLibrary = SkillLibrary(store: store, studioMode: studio, offscreen: true, reviewSetup: nil)
        let prodLauncher = SkillCommandLauncher(library: prodLibrary, panel: panel)
        XCTAssertFalse(prodLauncher.isEnabled)
        let prodHandled = await prodLauncher.handleRawInput("/any-skill", source: .typed)
        XCTAssertTrue(prodHandled)
        XCTAssertTrue(sessions.isEmpty)

        // Tamper approved file after loading list -> rejected as changed.
        let approved = try await approveSkill(name: "tampered-skill", description: "OK")
        let stale = SkillSlashCandidate(
            name: approved.document.name,
            description: approved.document.description,
            revision: approved.revision.revision,
            combinedDigest: approved.revision.combinedDigest
        )
        let mdPath = root.appendingPathComponent("items/tampered-skill/SKILL.md")
        try Data("zmieniono".utf8).write(to: mdPath)
        let reopened = await launcher.openVerified(stale, args: "", rawInput: "/tampered-skill")
        XCTAssertFalse(reopened)
        XCTAssertNil(library.review?.model)
    }

    func testPunctuationWithoutASpaceNeverForwardsTheCommand() async throws {
        _ = try await approveSkill(name: "demo", description: "Test")
        for words in ["Uruchom skill.demo", "Uruchom skill—demo", "Uruchom skill/demo", "Uruchom, skill demo",
                      "Hej, Hyperglide! Uruchom skill demo", "Run skill.demo", "Run skill—demo", "Run skill/demo",
                      "Run, skill demo", "Hey, Hyperglide! Run skill demo"] {
            let input = words + ": PRIVATE"
            let handled = await launcher.handleRawInput(input, source: .voice)
            XCTAssertTrue(handled, words)
            XCTAssertTrue(agentSubmitted.isEmpty, words)
            library.review?.closeNow()
        }
        XCTAssertFalse(launcher.interceptExplicitCommand("Otwórz skill-creator w edytorze", source: .voice))
        XCTAssertFalse(launcher.interceptExplicitCommand("Open skill-creator in the editor", source: .voice))
        XCTAssertTrue(sessions.isEmpty)
    }

    func testImmediateReturnWaitsForTheListAndStopCancelsTheSelection() async throws {
        _ = try await approveSkill(name: "demo", description: "Test")
        panel.show()
        panel.model.input = "/demo first"
        panel.model.onReturn()
        XCTAssertTrue(launcher.hasStoppableWork)
        panel.stopFromOutside()
        try await eventually { !self.panel.model.skillSlash.items.isEmpty }
        XCTAssertNil(library.review?.model)
        panel.model.onEscape()
        panel.model.input = "/demo second"
        panel.model.onReturn()
        XCTAssertTrue(launcher.hasStoppableWork)
        panel.hide()
        try await eventually { self.library.review?.model != nil }
        XCTAssertEqual(library.review?.model?.request.goal, "second")
        XCTAssertTrue(sessions.isEmpty)
    }

    func testSettlingCommandHidesTheQuestionAndUpdatesItsBadge() async throws {
        studio.showCommandBarInCapture = true
        studio.showConfirmationInCapture = true
        panel.show()
        let confirmation = Task { await self.panel.agentConfirm("Test?") }
        try await eventually { self.panel.model.confirmationID != nil }
        panel.model.settlingTranscript = "regular"
        panel.model.settlingTranscript = "Run skill.demo: PRIVATE"
        XCTAssertEqual(panel.panelSharingTypeForTesting, .none)
        XCTAssertTrue(panel.model.confirmationPrivateInCapture)
        panel.stopFromOutside()
        _ = await confirmation.value
    }

    func testPunctuationAfterSkillStaysLocalAndStopInvalidatesPendingVoiceChoice() async throws {
        _ = try await approveSkill(name: "demo", description: "Test")
        for words in ["Uruchom skill.", "Uruchom skill!", "Run skill…"] {
            let handled = await launcher.handleRawInput(words, source: .voice)
            XCTAssertTrue(handled)
            XCTAssertNil(library.review?.model)
        }
        XCTAssertTrue(launcher.interceptExplicitCommand("Uruchom skill. Demo: PRIVATE", source: .voice))
        XCTAssertTrue(launcher.hasStoppableWork)
        XCTAssertEqual(launcher.interceptPriority("stop", source: .voice), .stopped)
        await settle(30)
        XCTAssertNil(library.review?.model)
        XCTAssertTrue(agentSubmitted.isEmpty)
        let handled = await launcher.handleRawInput("Run skill! Demo: PRIVATE", source: .voice)
        XCTAssertTrue(handled)
        XCTAssertEqual(library.review?.model?.request.goal, "PRIVATE")
    }

    /// This version ships without starting skills. Then everything that has nothing to do with them works as before.
    func testWithoutStartingSkillsPathsAndSpokenChangesGoWhereTheyAlwaysWent() async throws {
        let plain = SkillCommandLauncher(library: SkillLibrary(store: store, studioMode: studio, offscreen: true, reviewSetup: nil), panel: panel)
        let task = "/Users/test/raport.pdf streść to"
        XCTAssertFalse(plain.interceptExplicitCommand(task, source: .typed))
        XCTAssertFalse(plain.isSkillCommand(task))
        XCTAssertTrue(launcher.isSkillCommand(task), "with skills a path is refused, not run")
        for words in ["/demo", "/demo to: tamto", "uruchom skill demo"] { XCTAssertTrue(plain.isSkillCommand(words), words) }

        plain.attachToPanel()
        panel.show()
        func ask() async throws -> Task<Bool, Never> {
            let before = panel.model.confirmationID
            let question = Task { await self.panel.agentConfirm("Wysłać?") }
            try await eventually { self.panel.model.confirmationID != nil && self.panel.model.confirmationID != before }
            return question
        }
        var question = try await ask()
        let id = panel.model.confirmationID
        XCTAssertEqual(plain.interceptPriority("wyślij to jednak do Ani", source: .voice), .pass)
        XCTAssertEqual(launcher.interceptPriority("wyślij to jednak do Ani", source: .voice), .held)
        for yes in ["tak", "Tak.", "OK", "yes", "Okej.", "tak, tak"] { XCTAssertEqual(plain.interceptPriority(yes, source: .voice), .held, yes) }
        XCTAssertEqual(plain.interceptPriority("uruchom skill demo", source: .voice), .held)
        XCTAssertEqual(panel.model.confirmationID, id, "nothing approved or declined it")
        XCTAssertEqual(plain.interceptPriority("nie", source: .voice), .held)
        var answer = await question.value
        XCTAssertFalse(answer)

        let withSkills = launcher
        launcher = plain
        question = try await ask()
        panel.model.input = task
        panel.model.onReturn()
        answer = await question.value
        XCTAssertFalse(answer, "typed words answer the card as a change")
        XCTAssertEqual(panel.model.input, "")
        try await eventually { !self.agentSubmitted.isEmpty }
        XCTAssertEqual(agentSubmitted, [task])
        launcher = withSkills
    }

    /// Words that open nothing are never lost without a word about it.
    func testRefusedVoiceCommandsKeepTheirWordsOrSaySo() async throws {
        let skill = try await approveSkill(name: "demo", description: "Test")
        let words = "Uruchom skill demo: PRIVATE"

        // A question opens while the library is being read.
        XCTAssertTrue(launcher.interceptExplicitCommand(words, source: .voice, preserveDraft: panel.preserveDraftIfEmpty))
        let question = Task { await panel.askSkillStartConsent(summary: SkillPublicSummary(source: .agent, materials: 0)) }
        await settle(30)
        XCTAssertTrue(panel.hasPendingConfirmation)
        XCTAssertNil(library.review?.model)
        XCTAssertEqual(panel.model.input, words)
        panel.cancelSkillStartConsent()
        _ = await question.value

        // Another review holds typed data and asks in its own window. The field is taken, too.
        XCTAssertEqual(library.review?.open(skill, request: SkillReviewRequest(origin: .library, goal: "moje dane")), true)
        panel.model.input = "mój szkic"
        let handled = await launcher.handleRawInput(words, source: .voice, preserveDraft: panel.preserveDraftIfEmpty)
        XCTAssertTrue(handled)
        XCTAssertEqual(library.review?.confirmsDiscard, true)
        XCTAssertEqual(panel.model.input, "mój szkic")
        let message = L10n.tr("skills.slash.error.other_review") + " " + L10n.tr("skills.slash.error.repeat")
        XCTAssertTrue(panel.model.messages.contains { $0.text == message })
        XCTAssertFalse(panel.model.messages.contains { $0.text.contains("PRIVATE") })
        XCTAssertTrue(agentSubmitted.isEmpty)
    }

    func testExplicitCommandDoesNotEnterBusyAgentHistory() async throws {
        panel.model.phase = .thinking
        isBusyElsewhere = true
        panel.model.input = "Uruchom skill. demo: PRIVATE"
        panel.model.onReturn()
        await settle()
        XCTAssertFalse(panel.model.messages.contains { $0.text.contains("PRIVATE") })
        XCTAssertTrue(agentSubmitted.isEmpty)
    }

    func testB1VoiceQuestionNeverFallsThroughToAgent() async throws {
        _ = try await approveSkill(name: "youtube-studio", description: "Opis testowy")
        // 1. Bare voice question must be intercepted locally, never passed to agent.
        let slashHandled = await launcher.handleRawInput("Uruchom skill youtube-studio?", source: .voice)
        XCTAssertTrue(slashHandled, "Bare voice question must be intercepted locally, never passed to agent")
        XCTAssertTrue(agentSubmitted.isEmpty)
        XCTAssertNil(library.review?.model)

        // 2. Question mark inside args opens review with literal `?`, never falling through to agent.
        let argHandled = await launcher.handleRawInput("Uruchom skill youtube-studio: Jak zacząć?", source: .voice)
        XCTAssertTrue(argHandled)
        XCTAssertTrue(agentSubmitted.isEmpty)
        XCTAssertEqual(library.review?.model?.request.goal, "Jak zacząć?")
        library.review?.closeNow()
        await settle()
    }

    func testW1WiringBarStartCardAndExplicitCommandBeforeAliases() async throws {
        let approved = try await approveSkill(name: "youtube-studio", description: "Opis testowy")
        // Conflicting alias with exact explicit voice command must NOT override explicit skill launch.
        let overrideAlias = CommandAlias(phrase: "uruchom skill youtube-studio", targetID: CommandAlias.agent, instruction: "Coś innego")
        settings.saveAlias(overrideAlias)

        let handled = launcher.interceptExplicitCommand("Uruchom skill youtube studio: SEKRET-VOICE-ARG", source: .voice)
        XCTAssertTrue(handled)
        for _ in 0..<40 where library.review?.model == nil { await Task.yield() }
        let review = try XCTUnwrap(library.review?.model)
        XCTAssertEqual(review.skill.revision.revision, approved.revision.revision)
        XCTAssertEqual(review.request.goal, "SEKRET-VOICE-ARG")
        XCTAssertTrue(sessions.isEmpty)
        library.review?.closeNow()
        await settle()

        // Verify barStartCard was wired by `SkillCommandLauncher.wiringBarStartCard`.
        XCTAssertTrue(library.review?.model == nil)
        XCTAssertFalse(launcher.interceptExplicitCommand("zapisz na półce: uruchom skill youtube-studio", source: .voice))
        XCTAssertFalse(launcher.interceptExplicitCommand("youtube-studio", source: .voice))
    }

    func testRendersSlashListAndStartCardInPolishAndEnglishBothBars() async throws {
        _ = try await approveSkill(name: "youtube-studio", description: "Opis testowy")
        _ = try await approveSkill(name: "youtube-shorts", description: "Krótki film")

        var savedPaths: [String] = []
        for (lang, selection) in [("pl", InterfaceLanguage.polish), ("en", .english)] {
            AppLocalization.shared.setSelection(selection)
            for hybrid in [false, true] {
                let barKind = hybrid ? "hybrid" : "classic"
                settings.hybridBar = hybrid
                panel.model.hybridBar = hybrid
                panel.model.panelIsKey = true

                // 1. Slash list (always .none)
                panel.model.input = "/you"
                try await eventually { !self.panel.model.skillSlash.items.isEmpty }
                XCTAssertEqual(panel.panelSharingTypeForTesting, .none, "Slash list must stay .none (\(lang)/\(barKind))")
                XCTAssertTrue(panel.moveSkillSlashSelection(by: 1))
                let slashAX = try await accessibleTexts(in: CommandPanelView(model: panel.model, meter: panel.meter, pointer: CommandBarPointer()))
                XCTAssertFalse(slashAX.contains("bar.confirm.private_in_capture"), "Raw localization key leaked in slash list (\(lang)/\(barKind))")
                if let url = try renderPNG(
                    of: CommandPanelView(model: panel.model, meter: panel.meter, pointer: CommandBarPointer()),
                    size: NSSize(width: 520, height: 260),
                    filename: "slash-\(barKind)-\(lang).png"
                ) {
                    savedPaths.append(url.path)
                }

                // 2. Public start card (only fixed metadata, Cancel & Start buttons, no Return badge)
                studio.isManual = true
                studio.showConfirmationInCapture = false
                panel.model.input = ""
                panel.model.skillSlash = SkillSlashListState()
                panel.model.skillStartCard = SkillStartConsentCard(
                    id: UUID(),
                    summary: SkillPublicSummary(source: .library, materials: 2),
                    attemptRefused: true,
                    privateInCapture: true
                )
                let cardAX = try await accessibleTexts(in: CommandPanelView(model: panel.model, meter: panel.meter, pointer: CommandBarPointer()))
                XCTAssertTrue(cardAX.contains(L10n.tr("bar.confirm.cancel")), "Missing Cancel button (\(lang)/\(barKind))")
                XCTAssertTrue(cardAX.contains(L10n.tr("skills.run.start")), "Missing Start button (\(lang)/\(barKind))")
                XCTAssertTrue(cardAX.contains(L10n.tr("skills.start_card.title")), "Missing title (\(lang)/\(barKind))")
                XCTAssertTrue(cardAX.contains(L10n.tr("bar.confirm.private_badge")), "Missing hidden badge (\(lang)/\(barKind))")
                XCTAssertFalse(cardAX.contains("bar.confirm.private_in_capture"), "Raw localization key leaked in start card (\(lang)/\(barKind))")
                if let url = try renderPNG(
                    of: CommandPanelView(model: panel.model, meter: panel.meter, pointer: CommandBarPointer()),
                    size: NSSize(width: 520, height: 290),
                    filename: "start-card-\(barKind)-\(lang).png"
                ) {
                    savedPaths.append(url.path)
                }
                studio.isManual = false
                panel.model.skillStartCard = nil
            }
        }
        if !savedPaths.isEmpty {
            print("HG14_RENDERED_PNGS=\(savedPaths.joined(separator: ","))")
        }
    }
}
