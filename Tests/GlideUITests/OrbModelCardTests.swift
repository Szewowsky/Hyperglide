import AppKit
import SwiftUI
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

/// The card under the orb: which pairs it offers, when a waiting level is applied and what it hands to the bar's
/// callbacks. With HG_PICTURES set to a folder it also saves pictures of the card there.
@MainActor
final class OrbModelCardTests: XCTestCase {
    private let astra = "codex/gpt-6.3-astra"
    private var suites: [String] = []

    override func tearDown() async throws {
        AppearanceStore.shared.set(AppearanceStyle())
        for suite in suites { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suites = []
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "app.glide.tests.orb-model-card-\(UUID().uuidString)"
        suites.append(suite)
        return InMemoryDefaults(suiteName: suite)!
    }

    private func section(_ id: String, _ title: String, _ models: [String]) -> ModelMenuSection {
        ModelMenuSection(id: id, title: title, choices: models.map(ModelChoice.named))
    }

    private func makeModel() -> CommandPanelModel {
        let model = CommandPanelModel(modelID: "sonnet")
        model.modelSections = [section("claude", "Claude Code", ["haiku", "sonnet", "opus"]),
                               section("codex", "Codex", [astra, "codex/gpt-6.2-sol"])]
        model.effortOptions = ["low", "medium", "high"]
        model.effort = "medium"
        return model
    }

    // MARK: - The waiting level

    func testALevelWaitsUntilItsModelIsActiveAndOffersIt() {
        let pending = PendingModelPair(pair: ModelPair(modelID: astra, effort: "high"), origin: "sonnet")
        func step(_ model: String, _ checking: String? = nil, _ levels: [String] = ["low", "high"]) -> PendingModelPair.Step {
            pending.step(.init(modelID: model, checkingModelID: checking, effortOptions: levels))
        }
        XCTAssertEqual(step("sonnet", astra), .wait, "being checked, the old model's levels don't count")
        XCTAssertEqual(step(astra, astra), .wait, "active, but checked again")
        XCTAssertEqual(step(astra), .apply("high"))
        XCTAssertEqual(step(astra, nil, ["low"]), .settle, "a level the model doesn't take")
        XCTAssertEqual(step("sonnet"), .settle, "the check failed, or its end came before the activation")
        XCTAssertEqual(step("sonnet", "opus"), .drop, "another model is checked")
        XCTAssertEqual(step("opus"), .drop, "another model became active")
        let plain = PendingModelPair(pair: ModelPair(modelID: "x/y", effort: ""), origin: "sonnet")
        XCTAssertEqual(plain.step(.init(modelID: "x/y", checkingModelID: nil, effortOptions: [])), .drop)
    }

    /// A model whose callbacks behave like the bar's: a pick starts a check, a level is refused during one.
    private func wired() -> (CommandPanelModel, RecentModelPairs, levels: () -> [String]) {
        let model = makeModel()
        let log = Log()
        model.onSelectModel = { [unowned model] in model.checkingModelID = $0 }
        model.onSelectEffort = { [unowned model] in
            log.levels.append($0)
            if model.checkingModelID == nil { model.effort = $0 }
        }
        return (model, RecentModelPairs(defaults: nil, settleTime: .milliseconds(60)), { log.levels })
    }
    private final class Log { var levels: [String] = [] }

    private func pause(_ milliseconds: Int = 30) async throws { try await Task.sleep(for: .milliseconds(milliseconds)) }

    func testPickingAPairSetsTheModelAndThenItsLevel() async throws {
        let (model, recents, levels) = wired()
        recents.pick(ModelPair(modelID: astra, effort: "xhigh"), on: model)
        try await pause()
        XCTAssertEqual(model.checkingModelID, astra)
        XCTAssertEqual(levels(), [])
        model.checkingModelID = nil
        model.modelID = astra
        model.effortOptions = ["low", "high", "xhigh"]
        model.effort = "high"
        try await pause()
        XCTAssertEqual(levels(), ["xhigh"])
        XCTAssertEqual(model.effort, "xhigh")
        XCTAssertNil(recents.pending)
    }

    func testAFailedCheckOrAnotherChoiceForgetsTheLevel() async throws {
        let (model, recents, levels) = wired()
        recents.pick(ModelPair(modelID: astra, effort: "high"), on: model)
        try await pause()
        model.checkingModelID = nil // Failed: the old model stays.
        try await pause(150)
        XCTAssertNil(recents.pending)
        XCTAssertEqual(levels(), [])

        recents.pick(ModelPair(modelID: astra, effort: "high"), on: model)
        try await pause()
        model.checkingModelID = "opus" // Picked in the bar meanwhile.
        try await pause()
        XCTAssertNil(recents.pending)
        model.checkingModelID = nil
        model.modelID = astra
        try await pause(150)
        XCTAssertEqual(levels(), [], "an old level never comes back")
    }

    func testAPairOfTheActiveModelOnlySetsItsLevel() {
        let (model, recents, levels) = wired()
        recents.pick(ModelPair(modelID: "sonnet", effort: "high"), on: model)
        XCTAssertNil(model.checkingModelID)
        XCTAssertEqual(levels(), ["high"])
        recents.pick(ModelPair(modelID: "sonnet", effort: "ultra"), on: model)
        XCTAssertEqual(levels(), ["high"], "a level the model doesn't take is never sent")
    }

    // MARK: - Recent pairs

    func testRecentPairsAreNewestFirstWithoutDuplicatesAndSaved() {
        let defaults = makeDefaults()
        let recents = RecentModelPairs(defaults: defaults)
        recents.note(model: "sonnet", effort: "low")
        recents.note(model: astra, effort: "high")
        recents.note(model: "gone/model", effort: "")
        recents.note(model: "sonnet", effort: "low")
        recents.note(model: AppSettings.unselectedModelID, effort: "")
        recents.note(model: " ", effort: "low")
        XCTAssertEqual(recents.pairs.map(\.modelID), ["sonnet", "gone/model", astra])
        XCTAssertEqual(RecentModelPairs(defaults: defaults).pairs, recents.pairs)

        let sections = makeModel().modelSections
        XCTAssertEqual(recents.shown(in: sections).map(\.modelID), ["sonnet", astra], "only models that can be picked")
        for level in ["low", "medium", "high", "max"] { recents.note(model: "opus", effort: level) }
        XCTAssertEqual(recents.shown(in: sections).map(\.effort), ["max", "high", "medium"])
        for index in 0..<30 { recents.note(model: "m/\(index)", effort: "") }
        XCTAssertEqual(recents.pairs.count, RecentModelPairs.storedLimit)
    }

    func testDamagedSavedPairsAreIgnored() {
        let defaults = makeDefaults()
        defaults.set(Data("nonsense".utf8), forKey: RecentModelPairs.defaultsKey)
        XCTAssertEqual(RecentModelPairs(defaults: defaults).pairs, [])
    }

    // MARK: - Names, keyboard, lock

    func testChipNamesAreShortUnlessTwoModelsWouldReadTheSame() {
        XCTAssertEqual(OrbModelCard.shortName("GPT-6.3 Astra"), "Astra")
        XCTAssertEqual(OrbModelCard.shortName("Sonnet 5.5"), "Sonnet")
        XCTAssertEqual(OrbModelCard.shortName("GPT-5.4"), "GPT-5.4")
        XCTAssertEqual(OrbModelCard.shortName("DeepSeek Flash"), "DeepSeek Flash")
        let chip = [ModelPair(modelID: astra, effort: "high")]
        XCTAssertEqual(OrbModelCard.chipNames(chip, in: [section("codex", "Codex", [astra])])[astra], "Astra")
        XCTAssertEqual(OrbModelCard.chipNames(chip, in: [section("codex", "Codex", [astra, "codex/gpt-6.2-astra"])])[astra],
                       "GPT-6.3 Astra")
    }

    func testArrowKeysGoThroughEverythingAndAround() {
        let sections = [section("claude", "Claude Code", ["haiku"]), section("codex", "Codex", [])]
        let stops = OrbModelCard.stops(chips: 2, sections: sections)
        XCTAssertEqual(stops, [.recent(0), .recent(1), .model("haiku"), .setup("codex"), .add])
        XCTAssertEqual(OrbModelCard.stop(from: nil, delta: 1, in: stops), .recent(0))
        XCTAssertEqual(OrbModelCard.stop(from: nil, delta: -1, in: stops), .add)
        XCTAssertEqual(OrbModelCard.stop(from: .add, delta: 1, in: stops), .recent(0))
        XCTAssertEqual(OrbModelCard.stop(from: .model("gone"), delta: 1, in: stops), .recent(0))
    }

    func testARunningTaskLocksTheCardAsItHidesTheBarsPills() {
        let model = makeModel()
        XCTAssertFalse(OrbModelCard.isLocked(model))
        model.phase = .thinking
        XCTAssertTrue(OrbModelCard.isLocked(model))
    }

    func testEveryKnownLevelHasItsOwnWordsInBothLanguages() {
        usePolishInterface()
        for level in ["low", "medium", "high", "xhigh", "max", "ultra", "persistent"] {
            XCTAssertFalse(OrbModelCard.levelDetail(level).isEmpty, level)
            XCTAssertFalse(OrbModelCard.levelName(level).contains("orb.model"), level)
        }
        XCTAssertEqual(OrbModelCard.levelName("high"), "Wysoki")
        XCTAssertEqual(OrbModelCard.levelName("turbo"), "Turbo")
        XCTAssertEqual(OrbModelCard.levelDetail("turbo"), "")
    }

    // MARK: - Clicks and keys, sent to a window nobody sees

    private final class KeyWindow: NSWindow { override var canBecomeKey: Bool { true } }

    private func open(_ model: CommandPanelModel, _ recents: RecentModelPairs, onClose: @escaping () -> Void) async throws -> NSWindow {
        let host = NSHostingView(rootView: OrbModelCard(model: model, recents: recents, onClose: onClose))
        host.frame.size = host.fittingSize
        let window = KeyWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        for _ in 0..<30 { try await pause(12); host.layoutSubtreeIfNeeded() }
        return window
    }

    private func press(_ code: UInt16, _ characters: String, in window: NSWindow) async throws {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                                                       windowNumber: window.windowNumber, context: nil, characters: characters,
                                                       charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }
        try await pause()
    }

    func testKeysChangeTheLevelPickAModelAndClose() async throws {
        let (model, recents, levels) = wired()
        var closed = 0
        let window = try await open(model, recents) { closed += 1 }
        let right = String(UnicodeScalar(NSRightArrowFunctionKey)!), up = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        try await press(124, right, in: window)
        XCTAssertEqual(levels(), ["high"])
        try await press(124, right, in: window)
        XCTAssertEqual(levels(), ["high"], "already the highest")
        for _ in 0..<2 { try await press(126, up, in: window) } // From the end: "Add model…", then the last model.
        try await press(36, "\r", in: window)
        XCTAssertEqual(model.checkingModelID, "codex/gpt-6.2-sol")
        try await press(124, right, in: window)
        XCTAssertEqual(levels(), ["high"], "no level while a model is checked")
        try await press(53, "\u{1B}", in: window)
        XCTAssertEqual(closed, 1)
        window.contentView = nil
    }

    private func click(_ point: NSPoint, in window: NSWindow) async throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                              clickCount: 1, pressure: 1)))
            try await pause()
        }
        try await pause(300)
    }

    func testOneClickPicksAPairAndTheCrossCancelsItsCheck() async throws {
        let (model, recents, levels) = wired()
        var cancels = 0
        model.onCancelModelSelection = { [unowned model] in cancels += 1; model.checkingModelID = nil }
        recents.note(model: astra, effort: "xhigh")
        let window = try await open(model, recents) {}
        // SwiftUI takes clicks only in a window that is on: far off every screen.
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await pause(200)
        try await click(NSPoint(x: 230, y: window.frame.height - 53), in: window) // The second of two chips.
        XCTAssertEqual(model.checkingModelID, astra)
        XCTAssertEqual(recents.pending?.pair.effort, "xhigh")
        try await click(NSPoint(x: 290, y: 95), in: window) // The cross in the last row but one.
        XCTAssertEqual(cancels, 1)
        XCTAssertNil(recents.pending)
        XCTAssertEqual(levels(), [])
        try await click(NSPoint(x: 200, y: 65), in: window) // The empty part of the last model's row.
        XCTAssertEqual(model.checkingModelID, "codex/gpt-6.2-sol")
        window.contentView = nil
    }

    // MARK: - Drawing

    private func render(_ model: CommandPanelModel, _ recents: RecentModelPairs, name: String,
                        desktop: Color = Color(red: 0.16, green: 0.11, blue: 0.30)) async throws -> CGSize {
        let host = NSHostingView(rootView: OrbModelCard(model: model, recents: recents, onClose: {})
            .padding(OrbModelCard.shadowMargin).background(desktop).followsLook())
        host.frame.size = host.fittingSize
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        for _ in 0..<60 { try await pause(12); host.layoutSubtreeIfNeeded() }
        let size = host.fittingSize
        XCTAssertEqual(size.height, host.frame.height, accuracy: 0.5, "\(name): opens at its full height")
        if let folder = ProcessInfo.processInfo.environment["HG_PICTURES"] {
            let scale = 2
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale,
                                                     pixelsHigh: Int(size.height) * scale, bitsPerSample: 8,
                                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = size
            host.cacheDisplay(in: host.bounds, to: rep)
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
        window.contentView = nil
        return CGSize(width: size.width - 2 * OrbModelCard.shadowMargin, height: size.height - 2 * OrbModelCard.shadowMargin)
    }

    private func usedPairs() -> RecentModelPairs {
        let recents = RecentModelPairs(defaults: nil)
        recents.note(model: "opus", effort: "low")
        recents.note(model: astra, effort: "xhigh")
        return recents
    }

    func testTheCardFitsWhatItShows() async throws {
        usePolishInterface()
        let normal = try await render(makeModel(), usedPairs(), name: "1-zwykla")
        XCTAssertEqual(normal.width, OrbModelCard.width)

        let plain = makeModel()
        plain.modelSections.append(section("minimax", "MiniMax", ["minimax/DeepSeek-Flash"]))
        plain.modelID = "minimax/DeepSeek-Flash"
        plain.effortOptions = []
        plain.effort = ""
        let withoutLevels = try await render(plain, usedPairs(), name: "2-bez-poziomow")
        XCTAssertLessThan(withoutLevels.height, normal.height)

        let checking = makeModel(), waiting = usedPairs()
        checking.onSelectModel = { [unowned checking] in checking.checkingModelID = $0 }
        waiting.pick(ModelPair(modelID: astra, effort: "xhigh"), on: checking)
        _ = try await render(checking, waiting, name: "3-sprawdzanie")

        let busy = makeModel()
        busy.phase = .thinking
        _ = try await render(busy, usedPairs(), name: "4-zadanie-trwa")

        let many = makeModel()
        many.modelSections.append(section("openrouter", "OpenRouter", (1...9).map {
            "openrouter/moonshotai/kimi-k3-thinking-preview-extended-context-\($0)"
        }))
        many.modelSections.append(ModelMenuSection(id: "codex2", title: "Mistral", choices: []))
        many.modelID = astra
        many.effortOptions = ["low", "medium", "high", "xhigh", "max", "ultra", "persistent"]
        many.effort = "persistent"
        let recents = usedPairs()
        recents.note(model: "openrouter/moonshotai/kimi-k3-thinking-preview-extended-context-1", effort: "")
        let long = try await render(many, recents, name: "5-pietnascie-modeli")
        XCTAssertLessThan(long.height, 520, "the list scrolls instead of growing")

        let single = CommandPanelModel(modelID: "sonnet")
        single.modelSections = [section("claude", "Claude Code", ["sonnet"])]
        single.effortOptions = ["low", "medium", "high"]
        single.effort = "low"
        _ = try await render(single, RecentModelPairs(defaults: nil), name: "6-jeden-model", desktop: Color(white: 0.93))

        let none = try await render(CommandPanelModel(modelID: AppSettings.unselectedModelID), RecentModelPairs(defaults: nil),
                                    name: "7-bez-modeli")
        XCTAssertLessThan(none.height, 120)
    }

    func testTheCardTakesTheLookAndTheLanguage() async throws {
        AppLocalization.shared.setSelection(.english)
        addTeardownBlock { await MainActor.run { AppLocalization.shared.resetToSystem() } }
        for (palette, name) in [(AppearanceStyle.Palette.flamingo, "8-flamingo-en"), (.graphite, "9-graphite-en")] {
            var style = AppearanceStyle()
            style.palette = palette
            AppearanceStore.shared.set(style)
            let model = makeModel()
            model.effort = "high"
            _ = try await render(model, usedPairs(), name: name, desktop: Color(white: 0.93))
        }
    }
}
