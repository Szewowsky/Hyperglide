import AppKit
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

/// Records registrations instead of touching Carbon. Combinations in `taken` fail, like a shortcut
/// another app holds.
@MainActor
final class FakeRegistrar: HotKeyRegistrar {
    final class Registration: HotKeyRegistration {
        let combo: HotKeyCombo
        let onPress: @MainActor () -> Void
        weak var owner: FakeRegistrar?
        var isActive = true
        init(combo: HotKeyCombo, onPress: @escaping @MainActor () -> Void, owner: FakeRegistrar) {
            self.combo = combo
            self.onPress = onPress
            self.owner = owner
        }
        func unregister() {
            guard isActive else { return }
            isActive = false
            owner?.log.append("-\(combo.displayName)")
        }
    }

    var taken: Set<HotKeyCombo> = []
    var log: [String] = []
    private(set) var all: [Registration] = []

    var active: [HotKeyCombo] { all.filter(\.isActive).map(\.combo) }

    func register(_ combo: HotKeyCombo, onPress: @escaping @MainActor () -> Void,
                  onRelease: @escaping @MainActor () -> Void) -> HotKeyRegistration? {
        // Carbon refuses a combination this app already holds, too.
        guard !taken.contains(combo), !active.contains(combo) else {
            log.append("!\(combo.displayName)")
            return nil
        }
        log.append("+\(combo.displayName)")
        let registration = Registration(combo: combo, onPress: onPress, owner: self)
        all.append(registration)
        return registration
    }

    func press(_ combo: HotKeyCombo) {
        all.last { $0.isActive && $0.combo == combo }?.onPress()
    }
}

@MainActor
final class ShortcutTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for suite in suites { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suites = []
        L10n.setSelection(.system)
        super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "app.glide.tests.shortcuts-\(UUID().uuidString)"
        suites.append(suite)
        return InMemoryDefaults(suiteName: suite)!
    }

    private func makeCenter(astraWanted: Bool = false, defaults: UserDefaults? = nil)
        -> (ShortcutCenter, AppSettings, FakeRegistrar) {
        let settings = AppSettings(defaults: defaults ?? makeDefaults(), preferredLanguages: ["en-US"])
        settings.conversationHotKey = nil // These are about the other two; see ConversationShortcutTests.
        let registrar = FakeRegistrar()
        let center = ShortcutCenter(settings: settings, registrar: registrar)
        center.astraClipWanted = { astraWanted }
        return (center, settings, registrar)
    }

    private func makeRecorder(astraWanted: Bool = true,
                              notificationCenter: NotificationCenter = NotificationCenter())
        -> (ShortcutCenter, AppSettings, FakeRegistrar, UIShortcutRecorder, FakeMonitor, NotificationCenter) {
        let (center, settings, registrar) = makeCenter(astraWanted: astraWanted)
        center.refresh()
        let monitor = FakeMonitor()
        let recorder = UIShortcutRecorder(center: center,
                                          monitorHooks: monitor.hooks,
                                          notificationCenter: notificationCenter)
        center.setRecorder(recorder)
        return (center, settings, registrar, recorder, monitor, notificationCenter)
    }

    private func makeWindow() -> NSWindow {
        NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                 styleMask: [.titled, .closable],
                 backing: .buffered,
                 defer: false)
    }

    private func keyDownEvent(keyCode: UInt16, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown,
                         location: .zero,
                         modifierFlags: flags,
                         timestamp: 0,
                         windowNumber: 0,
                         context: nil,
                         characters: "",
                         charactersIgnoringModifiers: "",
                         isARepeat: false,
                         keyCode: keyCode)!
    }

    private func flagsChangedEvent(flags: NSEvent.ModifierFlags, keyCode: UInt16 = 58) -> NSEvent {
        NSEvent.keyEvent(with: .flagsChanged,
                         location: .zero,
                         modifierFlags: flags,
                         timestamp: 0,
                         windowNumber: 0,
                         context: nil,
                         characters: "",
                         charactersIgnoringModifiers: "",
                         isARepeat: false,
                         keyCode: keyCode)!
    }

    private let controlOptionG = HotKeyCombo(keyCode: 5, modifiers: [.control, .option])

    // MARK: Combos and storage

    func testLegacyPresetsKeepTheirSavedNamesAndLabels() {
        let defaults = makeDefaults()
        defaults.set("optionSpace", forKey: "hotKey")
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.hotKey, .optionSpace)
        XCTAssertEqual(settings.hotKey.displayName, "⌥Space")
        XCTAssertEqual(HotKeyCombo.controlOptionSpace.displayName, "⌃⌥Space")
        XCTAssertEqual(HotKeyCombo.commandShiftSpace.displayName, "⇧⌘Space")
        XCTAssertEqual(HotKeyCombo.controlSpace.displayName, "⌃Space")

        settings.hotKey = .commandShiftSpace
        XCTAssertEqual(defaults.string(forKey: "hotKey"), "commandShiftSpace", "older builds still read it")
        for (name, combo) in HotKeyCombo.legacyPresets {
            XCTAssertEqual(combo.storageString, name)
            XCTAssertEqual(HotKeyCombo(storageString: name), combo)
        }
    }

    func testCustomCombosRoundTripAndBadValuesFallBack() {
        let defaults = makeDefaults()
        let settings = AppSettings(defaults: defaults)
        let combo = HotKeyCombo(keyCode: 9, modifiers: [.control, .option, .shift])
        settings.hotKey = combo
        XCTAssertEqual(defaults.string(forKey: "hotKey"), "9:6656")
        XCTAssertEqual(AppSettings(defaults: defaults).hotKey, combo)
        XCTAssertEqual(combo.displayName, "⌃⌥⇧V")

        defaults.set("not a shortcut", forKey: "hotKey")
        XCTAssertEqual(AppSettings(defaults: defaults).hotKey, .controlOptionSpace)
        XCTAssertNil(HotKeyCombo(storageString: "9999:4096"), "unknown key")
        XCTAssertNil(HotKeyCombo(storageString: "9:1"), "unknown modifier bits")
        XCTAssertEqual(HotKeyCombo(storageString: "105:0")?.displayName, "F13")
    }

    func testAstraClipShortcutDefaultsToControlOptionVAndCanBeOff() {
        let defaults = makeDefaults()
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.astraClipHotKey, .controlOptionV)
        XCTAssertEqual(settings.astraClipHotKey?.displayName, "⌃⌥V")
        XCTAssertFalse(settings.astraClipConsent, "sending clips needs an explicit opt-in")

        settings.astraClipHotKey = nil
        XCTAssertNil(AppSettings(defaults: defaults).astraClipHotKey)
        settings.astraClipHotKey = HotKeyCombo(keyCode: 105, modifiers: [])
        XCTAssertEqual(AppSettings(defaults: defaults).astraClipHotKey?.displayName, "F13")
    }

    func testModifierFlagsMatchTheCombination() {
        let combo = HotKeyCombo(keyCode: 9, modifiers: [.control, .option, .shift, .command])
        XCTAssertEqual(combo.cgModifierFlags, [.maskControl, .maskAlternate, .maskShift, .maskCommand])
        XCTAssertEqual(combo.nsModifierFlags, [.control, .option, .shift, .command])
        XCTAssertEqual(combo.carbonModifiers, 0x1000 | 0x0800 | 0x0200 | 0x0100)
        XCTAssertEqual(HotKeyModifiers(carbonFlags: combo.carbonModifiers), combo.modifiers)
        XCTAssertEqual(HotKeyCombo(keyCode: 9, eventFlags: [.control, .option, .capsLock]), .controlOptionV)
    }

    func testValidationRefusesShortcutsThatBreakTypingOrMacOS() {
        XCTAssertNil(HotKeyCombo.controlOptionV.validationProblem)
        XCTAssertNil(HotKeyCombo.controlOptionSpace.validationProblem)
        XCTAssertNil(HotKeyCombo(keyCode: 105, modifiers: []).validationProblem, "F13 alone is fine")
        XCTAssertNil(HotKeyCombo(keyCode: 9, modifiers: [.option, .command]).validationProblem)

        XCTAssertNotNil(HotKeyCombo(keyCode: 9, modifiers: []).validationProblem, "a bare letter")
        XCTAssertNotNil(HotKeyCombo(keyCode: 9, modifiers: [.shift]).validationProblem, "⇧ alone")
        XCTAssertNotNil(HotKeyCombo(keyCode: 9, modifiers: [.command]).validationProblem, "⌘V")
        XCTAssertNotNil(HotKeyCombo(keyCode: 49, modifiers: [.command]).validationProblem, "Spotlight")
        XCTAssertNotNil(HotKeyCombo(keyCode: 21, modifiers: [.shift, .command]).validationProblem, "⇧⌘4")
        XCTAssertNotNil(HotKeyCombo(keyCode: 53, modifiers: [.control]).validationProblem, "Esc cancels")
        XCTAssertNotNil(HotKeyCombo(keyCode: 200, modifiers: [.control]).validationProblem, "unknown key")
    }

    // MARK: ShortcutCenter

    func testRefreshHoldsGlideAlwaysAndTheClipShortcutOnlyWhenWanted() {
        var wanted = false
        let (center, _, registrar) = makeCenter()
        center.astraClipWanted = { wanted }
        XCTAssertEqual(center.refresh(), [])
        XCTAssertEqual(registrar.active, [.controlOptionSpace])

        wanted = true
        center.refresh()
        XCTAssertEqual(Set(registrar.active), [.controlOptionSpace, .controlOptionV])
        XCTAssertEqual(center.registered[.astraClip], .controlOptionV)

        wanted = false
        center.refresh()
        XCTAssertEqual(registrar.active, [.controlOptionSpace], "the clip key goes back to other apps")
        XCTAssertNil(center.registered[.astraClip])
    }

    func testTakenShortcutKeepsTheWorkingOneAndShowsWhy() {
        let (center, settings, registrar) = makeCenter()
        center.refresh()
        registrar.taken = [.optionSpace] // e.g. another app's ⌥Space, as in the logs

        let problem = center.change(.glide, to: .optionSpace)
        XCTAssertNotNil(problem)
        XCTAssertTrue(problem?.contains("⌥Space") == true)
        XCTAssertTrue(problem?.contains("Kept ⌃⌥Space") == true)
        XCTAssertEqual(center.problems[.glide], problem)
        XCTAssertEqual(settings.hotKey, .controlOptionSpace, "the refused shortcut is not saved")
        XCTAssertEqual(registrar.active, [.controlOptionSpace], "the old shortcut still works")
        XCTAssertFalse(registrar.log.contains("-⌃⌥Space"), "the old one was never released")
    }

    func testChangeRegistersTheNewShortcutBeforeReleasingTheOld() {
        let (center, settings, registrar) = makeCenter()
        center.refresh()
        registrar.log = []
        var changes: [ShortcutRole] = []
        center.onRegistrationChanged = { changes.append($0) }

        XCTAssertNil(center.change(.glide, to: controlOptionG))
        XCTAssertEqual(registrar.log, ["+⌃⌥G", "-⌃⌥Space"])
        XCTAssertEqual(registrar.active, [controlOptionG])
        XCTAssertEqual(settings.hotKey, controlOptionG)
        XCTAssertNil(center.problems[.glide])
        XCTAssertEqual(changes, [.glide])
    }

    func testTheTwoShortcutsCanNeverBeTheSame() {
        let (center, settings, registrar) = makeCenter(astraWanted: true)
        center.refresh()
        registrar.log = []

        XCTAssertNotNil(center.change(.astraClip, to: .controlOptionSpace))
        XCTAssertNotNil(center.change(.glide, to: .controlOptionV))
        XCTAssertEqual(registrar.log, [], "a duplicate never reaches the system")
        XCTAssertEqual(settings.hotKey, .controlOptionSpace)
        XCTAssertEqual(settings.astraClipHotKey, .controlOptionV)
        XCTAssertTrue(center.problems[.glide]?.contains("Astra clip") == true)
    }

    func testInvalidShortcutIsRefusedWithoutRegistering() {
        let (center, settings, registrar) = makeCenter()
        center.refresh()
        registrar.log = []
        XCTAssertNotNil(center.change(.glide, to: HotKeyCombo(keyCode: 9, modifiers: [])))
        XCTAssertEqual(registrar.log, [])
        XCTAssertEqual(settings.hotKey, .controlOptionSpace)
    }

    func testClipShortcutChangedWhileUnusedIsSavedAndRegisteredLater() {
        var wanted = false
        let (center, settings, registrar) = makeCenter()
        center.astraClipWanted = { wanted }
        center.refresh()
        let f13 = HotKeyCombo(keyCode: 105, modifiers: [])

        XCTAssertNil(center.change(.astraClip, to: f13))
        XCTAssertEqual(settings.astraClipHotKey, f13)
        XCTAssertFalse(registrar.active.contains(f13), "not taken from other apps while unused")

        wanted = true
        XCTAssertEqual(center.refresh(), [])
        XCTAssertTrue(registrar.active.contains(f13))

        registrar.taken = [.controlOptionV]
        center.change(.astraClip, to: .controlOptionV)
        XCTAssertEqual(settings.astraClipHotKey, f13)
        XCTAssertTrue(registrar.active.contains(f13))
    }

    func testClipShortcutCanBeSwitchedOffButGlideCannot() {
        let (center, settings, registrar) = makeCenter(astraWanted: true)
        center.refresh()
        XCTAssertNil(center.change(.astraClip, to: nil))
        XCTAssertNil(settings.astraClipHotKey)
        XCTAssertEqual(registrar.active, [.controlOptionSpace])

        XCTAssertNotNil(center.change(.glide, to: nil))
        XCTAssertEqual(registrar.active, [.controlOptionSpace])
    }

    func testRecordingReleasesShortcutsAndRestoresThem() {
        let (center, _, registrar) = makeCenter(astraWanted: true)
        center.refresh()
        center.beginRecording()
        XCTAssertTrue(center.isRecording)
        XCTAssertEqual(registrar.active, [], "keys reach the recorder, not the shortcuts")
        center.endRecording()
        XCTAssertEqual(Set(registrar.active), [.controlOptionSpace, .controlOptionV])

        center.beginRecording()
        XCTAssertNil(center.change(.glide, to: controlOptionG), "a recorded change ends recording")
        XCTAssertFalse(center.isRecording)
        XCTAssertEqual(Set(registrar.active), [controlOptionG, .controlOptionV])
    }

    func testLaunchWithATakenShortcutReportsIt() {
        let defaults = makeDefaults()
        defaults.set("optionSpace", forKey: "hotKey")
        let (center, _, registrar) = makeCenter(defaults: defaults)
        registrar.taken = [.optionSpace]
        XCTAssertEqual(center.refresh(), [.glide])
        XCTAssertNotNil(center.problems[.glide])

        registrar.taken = []
        XCTAssertEqual(center.change(.glide, to: .controlOptionSpace), nil)
        XCTAssertEqual(registrar.active, [.controlOptionSpace])
    }

    func testPressesReachTheRoleHandlers() {
        let (center, _, registrar) = makeCenter(astraWanted: true)
        var presses: [ShortcutRole] = []
        center.setHandlers(for: .glide, press: { presses.append(.glide) }, release: {})
        center.setHandlers(for: .astraClip, press: { presses.append(.astraClip) }, release: {})
        center.refresh()
        registrar.press(.controlOptionV)
        registrar.press(.controlOptionSpace)
        XCTAssertEqual(presses, [.astraClip, .glide])
    }

    // MARK: Settings

    func testCodexModelsDescribeTheChatGPTSignIn() {
        L10n.setSelection(.english)
        let choice = ModelChoice.named(AppSettings.astraClipModelID)
        XCTAssertTrue(choice.detail.contains("ChatGPT sign-in"), choice.detail)
        XCTAssertFalse(choice.detail.contains("API key"), choice.detail)
        XCTAssertTrue(ModelChoice.named("openai/gpt-5.4-mini").detail.contains("uses your API key"))
    }

    func testAstraClipNeedsConsentTheAstraModelAndScreenshots() {
        let settings = AppSettings(defaults: makeDefaults())
        XCTAssertNotNil(settings.astraClipBlocker)
        settings.astraClipConsent = true
        XCTAssertNotNil(settings.astraClipBlocker, "another model is selected")
        settings.model = AppSettings.astraClipModelID
        XCTAssertTrue(settings.isAstraClipModelSelected)
        XCTAssertNil(settings.astraClipBlocker)
        settings.screenshotPolicy = .never
        XCTAssertNotNil(settings.astraClipBlocker)
        settings.screenshotPolicy = .auto
        settings.astraClipHotKey = nil
        XCTAssertNotNil(settings.astraClipBlocker)
    }

    // MARK: UIShortcutRecorder

    func testRecorderUsesSingleMonitorWhenSwitchingBetweenRows() {
        let (center, settings, registrar, recorder, monitor, _) = makeRecorder()
        let window = makeWindow()

        recorder.toggle(role: .glide, window: window)
        XCTAssertTrue(center.isRecording)
        XCTAssertEqual(center.recordingRole, .glide)
        XCTAssertEqual(registrar.active, [])
        XCTAssertEqual(monitor.installCount, 1)
        XCTAssertEqual(monitor.activeCount, 1)

        XCTAssertNotNil(monitor.dispatch(flagsChangedEvent(flags: .option)))
        XCTAssertEqual(center.heldModifiers, [.option])

        // Clicking the second row before entering a key switches the single recorder cleanly.
        recorder.toggle(role: .astraClip, window: window)
        XCTAssertTrue(center.isRecording)
        XCTAssertEqual(center.recordingRole, .astraClip)
        XCTAssertEqual(center.heldModifiers, [])
        XCTAssertEqual(registrar.active, [])
        XCTAssertEqual(monitor.installCount, 1, "must reuse the single local monitor instead of adding a second")
        XCTAssertEqual(monitor.activeCount, 1)

        // Pressing a shortcut updates only the second row and restores both shortcuts.
        XCTAssertNil(monitor.dispatch(keyDownEvent(keyCode: 5, flags: [.control, .option])))
        XCTAssertEqual(settings.hotKey, .controlOptionSpace)
        XCTAssertEqual(settings.astraClipHotKey, controlOptionG)
        XCTAssertFalse(center.isRecording)
        XCTAssertNil(center.recordingRole)
        XCTAssertEqual(monitor.activeCount, 0)
        XCTAssertEqual(Set(registrar.active), [.controlOptionSpace, controlOptionG])
    }

    func testRecorderTogglingSameRowStopsAndRestoresShortcuts() {
        let (center, _, registrar, recorder, monitor, _) = makeRecorder()
        let window = makeWindow()

        recorder.toggle(role: .glide, window: window)
        XCTAssertEqual(monitor.activeCount, 1)
        XCTAssertEqual(registrar.active, [])

        recorder.toggle(role: .glide, window: window)
        XCTAssertFalse(center.isRecording)
        XCTAssertNil(center.recordingRole)
        XCTAssertEqual(monitor.activeCount, 0)
        XCTAssertEqual(Set(registrar.active), [.controlOptionSpace, .controlOptionV])
    }

    func testRecorderEscCancelsRestoresShortcutsAndSwallowsKey() {
        let (center, settings, registrar, recorder, monitor, _) = makeRecorder()
        let window = makeWindow()

        recorder.toggle(role: .glide, window: window)
        _ = monitor.dispatch(flagsChangedEvent(flags: .option))
        XCTAssertEqual(center.heldModifiers, [.option])

        XCTAssertNil(monitor.dispatch(keyDownEvent(keyCode: UInt16(HotKeyKeys.escape))), "Esc must be swallowed")
        XCTAssertFalse(center.isRecording)
        XCTAssertNil(center.recordingRole)
        XCTAssertEqual(center.heldModifiers, [])
        XCTAssertEqual(monitor.activeCount, 0)
        XCTAssertEqual(settings.hotKey, .controlOptionSpace)
        XCTAssertEqual(Set(registrar.active), [.controlOptionSpace, .controlOptionV])

        // Esc with a modifier is refused as an invalid shortcut, not treated as a bare Esc cancel,
        // and still releases the monitor and restores the old shortcut.
        recorder.toggle(role: .glide, window: window)
        XCTAssertNil(monitor.dispatch(keyDownEvent(keyCode: UInt16(HotKeyKeys.escape), flags: .control)))
        XCTAssertNotNil(center.problems[.glide])
        XCTAssertFalse(center.isRecording)
        XCTAssertEqual(monitor.activeCount, 0)
        XCTAssertEqual(Set(registrar.active), [.controlOptionSpace, .controlOptionV])
    }

    func testRecorderResignKeyReleasesMonitorAndRestoresShortcuts() {
        let (center, _, registrar, recorder, monitor, nc) = makeRecorder()
        let settingsWindow = makeWindow()
        let otherWindow = makeWindow()

        recorder.toggle(role: .glide, window: settingsWindow)
        XCTAssertEqual(monitor.activeCount, 1)
        XCTAssertEqual(registrar.active, [])

        // An unrelated window losing key status does not interrupt recording.
        nc.post(name: NSWindow.didResignKeyNotification, object: otherWindow)
        XCTAssertTrue(center.isRecording)
        XCTAssertEqual(monitor.activeCount, 1)

        // When the Settings window loses focus, the monitor stops and shortcuts are restored.
        nc.post(name: NSWindow.didResignKeyNotification, object: settingsWindow)
        XCTAssertFalse(center.isRecording)
        XCTAssertNil(center.recordingRole)
        XCTAssertEqual(monitor.activeCount, 0)
        XCTAssertEqual(Set(registrar.active), [.controlOptionSpace, .controlOptionV])
    }

    func testRecorderWindowCloseMiniaturizeAndAppResignActiveRestoreShortcuts() {
        let (center, _, registrar, recorder, monitor, nc) = makeRecorder()
        let window = makeWindow()

        recorder.toggle(role: .glide, window: window)
        nc.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertFalse(center.isRecording)
        XCTAssertNil(center.recordingRole)
        XCTAssertEqual(monitor.activeCount, 0)
        XCTAssertEqual(Set(registrar.active), [.controlOptionSpace, .controlOptionV])

        recorder.toggle(role: .astraClip, window: window)
        XCTAssertEqual(monitor.activeCount, 1)
        nc.post(name: NSWindow.didMiniaturizeNotification, object: window)
        XCTAssertFalse(center.isRecording)
        XCTAssertEqual(monitor.activeCount, 0)
        XCTAssertEqual(Set(registrar.active), [.controlOptionSpace, .controlOptionV])

        recorder.toggle(role: .glide, window: window)
        XCTAssertEqual(monitor.activeCount, 1)
        nc.post(name: NSApplication.didResignActiveNotification, object: nil)
        XCTAssertFalse(center.isRecording)
        XCTAssertEqual(monitor.activeCount, 0)
        XCTAssertEqual(Set(registrar.active), [.controlOptionSpace, .controlOptionV])
    }

    func testRecorderStopIfRecordingOnlyStopsMatchingRole() {
        let (center, _, registrar, recorder, monitor, _) = makeRecorder()
        let window = makeWindow()

        recorder.toggle(role: .astraClip, window: window)
        recorder.stop(ifRecording: .glide)
        XCTAssertTrue(center.isRecording)
        XCTAssertEqual(center.recordingRole, .astraClip)
        XCTAssertEqual(monitor.activeCount, 1)

        recorder.stop(ifRecording: .astraClip)
        XCTAssertFalse(center.isRecording)
        XCTAssertNil(center.recordingRole)
        XCTAssertEqual(monitor.activeCount, 0)
        XCTAssertEqual(Set(registrar.active), [.controlOptionSpace, .controlOptionV])
    }

    func testRecorderFlagsChangedPassesEventThroughAndUpdatesHeldModifiers() {
        let (center, _, _, recorder, monitor, _) = makeRecorder()
        recorder.toggle(role: .glide)

        let down = flagsChangedEvent(flags: [.control, .option])
        XCTAssertTrue(monitor.dispatch(down) === down, "modifier changes are passed through")
        XCTAssertEqual(center.heldModifiers, [.control, .option])

        let up = flagsChangedEvent(flags: [])
        XCTAssertTrue(monitor.dispatch(up) === up)
        XCTAssertEqual(center.heldModifiers, [])
    }

    func testRecorderDeleteClearsAstraClipButNotGlide() {
        let (center, settings, registrar, recorder, monitor, _) = makeRecorder()

        recorder.toggle(role: .astraClip)
        XCTAssertNil(monitor.dispatch(keyDownEvent(keyCode: 51)))
        XCTAssertNil(settings.astraClipHotKey)
        XCTAssertFalse(center.isRecording)
        XCTAssertEqual(monitor.activeCount, 0)
        XCTAssertEqual(registrar.active, [.controlOptionSpace])

        recorder.toggle(role: .glide)
        XCTAssertNil(monitor.dispatch(keyDownEvent(keyCode: 117)))
        XCTAssertNotNil(center.problems[.glide])
        XCTAssertEqual(settings.hotKey, .controlOptionSpace)
        XCTAssertFalse(center.isRecording)
        XCTAssertEqual(monitor.activeCount, 0)
        XCTAssertEqual(registrar.active, [.controlOptionSpace])
    }

    func testRecorderMonitorCleansUpWhenCenterEndsOrChangesOrReleasesAllOrDeinits() {
        let (center, settings, registrar, recorder, monitor, _) = makeRecorder()

        recorder.toggle(role: .glide)
        XCTAssertEqual(monitor.activeCount, 1)
        center.endRecording()
        XCTAssertEqual(monitor.activeCount, 0)
        XCTAssertEqual(Set(registrar.active), [.controlOptionSpace, .controlOptionV])

        // Applying a preset on another row ends recording and removes the active monitor.
        recorder.toggle(role: .glide)
        XCTAssertEqual(monitor.activeCount, 1)
        recorder.apply(controlOptionG, for: .astraClip)
        XCTAssertEqual(monitor.activeCount, 0)
        XCTAssertFalse(center.isRecording)
        XCTAssertEqual(settings.astraClipHotKey, controlOptionG)
        XCTAssertEqual(Set(registrar.active), [.controlOptionSpace, controlOptionG])

        // App quit (`releaseAll`) cleans up the monitor without re-registering shortcuts.
        recorder.toggle(role: .glide)
        XCTAssertEqual(monitor.activeCount, 1)
        center.releaseAll()
        XCTAssertEqual(monitor.activeCount, 0)
        XCTAssertFalse(center.isRecording)
        XCTAssertEqual(registrar.active, [])

        // Deallocating the center/recorder removes any dangling monitor.
        let scopedMonitor = FakeMonitor()
        do {
            let (scopedCenter, _, _) = makeCenter()
            let scopedRecorder = UIShortcutRecorder(center: scopedCenter, monitorHooks: scopedMonitor.hooks)
            scopedCenter.setRecorder(scopedRecorder)
            scopedRecorder.toggle(role: .glide)
            XCTAssertEqual(scopedMonitor.activeCount, 1)
        }
        XCTAssertEqual(scopedMonitor.activeCount, 0)
    }
}

@MainActor
private final class FakeMonitor {
    private final class Token {
        let id = UUID()
    }

    private var handlers: [UUID: (NSEvent) -> NSEvent?] = [:]
    private var order: [UUID] = []
    private(set) var installCount = 0

    var activeCount: Int { handlers.count }

    var hooks: UIShortcutRecorder.MonitorHooks {
        UIShortcutRecorder.MonitorHooks(
            add: { [weak self] handler in
                guard let self else { return nil }
                let token = Token()
                self.installCount += 1
                self.handlers[token.id] = handler
                self.order.append(token.id)
                return token
            },
            remove: { [weak self] raw in
                guard let self, let token = raw as? Token else { return }
                self.handlers.removeValue(forKey: token.id)
                self.order.removeAll { $0 == token.id }
            }
        )
    }

    func dispatch(_ event: NSEvent) -> NSEvent? {
        var current: NSEvent? = event
        for id in order {
            guard let event = current, let handler = handlers[id] else { break }
            current = handler(event)
        }
        return current
    }
}
