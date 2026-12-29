import AppKit
import Combine
import GlideCore

/// The menu bar item: open the panel, stop the task, start over, presentation controls, settings, setup, quit.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private static let brandTitle = Brand.name

    private let settings: AppSettings
    private let statusItem: NSStatusItem
    /// Remote access with its time and the way to end it. In the menu only while it is on.
    private let accessItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let accessOffItem: StatusMenuItem
    private let accessSeparator = NSMenuItem.separator()
    private var access: RemoteAccess.Status?
    /// Where the update is; hidden without one.
    private let updateItem: StatusMenuItem
    private let updateSeparator = NSMenuItem.separator()
    private var update: UpdateState = .none
    /// Shown when settings failed to save or privacy markers were damaged; hidden otherwise.
    private let settingsSaveItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let settingsSaveAdviceItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let settingsSaveSeparator = NSMenuItem.separator()
    /// Gives the keyboard to the card with an agent's code. Only while that card waits.
    private let pairingItem: StatusMenuItem
    private let saveStatus: SettingsSaveStatus
    private let openItem: StatusMenuItem
    private let notesItem: StatusMenuItem
    private let stopItem: StatusMenuItem
    /// Standby status line (hidden when standby is off; disabled info row when on).
    private let standbyStatusItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    /// Single action item toggling standby ("Turn On Standby" / "Turn Off Standby").
    private let standbyToggleItem: StatusMenuItem
    /// Says whether the microphone is on; nothing to press.
    private let microphoneItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let standby: StandbyUIState
    private let orbItem: StatusMenuItem
    private let newConversationItem: StatusMenuItem
    private let presentationItem: StatusMenuItem
    private let soundsItem: StatusMenuItem
    private let clearAnnotationsItem: StatusMenuItem
    private let appearanceSubmenu: NSMenu
    private let appearanceMenuItem: NSMenuItem
    private let classicBarItem: StatusMenuItem
    private let hybridBarItem: StatusMenuItem
    private let launchAtLoginItem: StatusMenuItem
    private let settingsItem: StatusMenuItem
    private let setupItem: StatusMenuItem
    private let licensesItem: StatusMenuItem
    private let quitItem: StatusMenuItem
    private let loginItem: LoginItemController
    private var isBusy = false
    private var isPresentationActive = false
    private var isListening = false
    private var isOrbShown = true
    private var currentHotKeyName = ""
    private var cancellables: Set<AnyCancellable> = []

    init(settings: AppSettings,
         hotKeyName: String,
         onShowNotes: @escaping () -> Void = {},
         onShowPanel: @escaping () -> Void,
         onStopTask: @escaping () -> Void,
         onNewConversation: @escaping () -> Void,
         onSettings: @escaping () -> Void,
         onSetup: @escaping () -> Void,
         onLicenses: @escaping () -> Void = {},
         onQuit: @escaping () -> Void,
         studioMode: GlideStudioMode,
         loginItem: LoginItemController? = nil,
         onLoginItemNeedsAttention: @escaping () -> Void = {},
         onShowUpdate: @escaping () -> Void = {},
         onShowPairing: @escaping () -> Void = {},
         onTurnOffAccess: @escaping () -> Void = {},
         saveStatus: SettingsSaveStatus? = nil,
         standby: StandbyUIState? = nil) {
        let activeLoginItem = loginItem ?? LoginItemController(service: InertLoginItemService())
        let activeStandby = standby ?? StandbyUIState()
        self.settings = settings
        self.loginItem = activeLoginItem
        self.saveStatus = saveStatus ?? .clean
        self.standby = activeStandby
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        accessItem.isEnabled = false
        accessItem.image = NSImage(systemSymbolName: RemoteAccessSign.symbol, accessibilityDescription: nil)
        accessOffItem = StatusMenuItem(title: "", handler: onTurnOffAccess)
        updateItem = StatusMenuItem(title: "", handler: onShowUpdate)
        updateItem.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: nil)
        pairingItem = StatusMenuItem(title: L10n.tr("menu.pairing"), handler: onShowPairing)
        pairingItem.image = NSImage(systemSymbolName: "questionmark.circle.fill", accessibilityDescription: nil)
        pairingItem.isHidden = true
        settingsSaveItem.isEnabled = false
        settingsSaveItem.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        settingsSaveAdviceItem.isEnabled = false
        openItem = StatusMenuItem(title: L10n.tr("menu.open"), handler: onShowPanel)
        notesItem = StatusMenuItem(title: L10n.tr("menu.notes"), handler: onShowNotes)
        stopItem = StatusMenuItem(title: L10n.tr("menu.stop_task"), handler: onStopTask)
        stopItem.isEnabled = false
        standbyStatusItem.isEnabled = false
        standbyStatusItem.isHidden = true
        standbyToggleItem = StatusMenuItem(title: activeStandby.menuToggleTitle) { [weak activeStandby] in
            guard let activeStandby else { return }
            activeStandby.requestToggle(!activeStandby.isEnabled)
        }
        microphoneItem.isEnabled = false
        orbItem = StatusMenuItem(title: L10n.tr("orb.menu.hide")) { settings.appearance.showsOrb.toggle() }
        newConversationItem = StatusMenuItem(title: L10n.tr("menu.new_thread"), handler: onNewConversation)
        presentationItem = StatusMenuItem(title: L10n.tr("menu.presentation_mode")) { [weak studioMode] in
            studioMode?.isManual.toggle()
        }
        soundsItem = StatusMenuItem(title: L10n.tr("menu.ptt_sounds")) { [weak studioMode] in
            studioMode?.soundsEnabled.toggle()
        }
        clearAnnotationsItem = StatusMenuItem(title: L10n.tr("menu.clear_annotations")) { [weak studioMode] in
            studioMode?.onClearDrawings?()
        }
        appearanceSubmenu = NSMenu(title: L10n.tr("menu.bar_appearance"))
        classicBarItem = StatusMenuItem(title: L10n.tr("menu.bar.classic")) { settings.hybridBar = false }
        hybridBarItem = StatusMenuItem(title: L10n.tr("menu.bar.hybrid")) { settings.hybridBar = true }
        appearanceSubmenu.addItem(classicBarItem)
        appearanceSubmenu.addItem(hybridBarItem)
        appearanceMenuItem = NSMenuItem(title: appearanceSubmenu.title, action: nil, keyEquivalent: "")
        appearanceMenuItem.submenu = appearanceSubmenu

        launchAtLoginItem = StatusMenuItem(title: L10n.tr("menu.launch_at_login")) { [weak activeLoginItem] in
            guard let activeLoginItem else { return }
            activeLoginItem.setEnabled(!activeLoginItem.isEnabled)
            if activeLoginItem.needsApproval || activeLoginItem.errorMessage != nil {
                onLoginItemNeedsAttention()
            }
        }
        settingsItem = StatusMenuItem(title: L10n.tr("menu.settings"), keyEquivalent: ",", handler: onSettings)
        setupItem = StatusMenuItem(title: L10n.tr("menu.setup"), handler: onSetup)
        licensesItem = StatusMenuItem(title: L10n.tr("menu.licenses"), handler: onLicenses)
        quitItem = StatusMenuItem(title: L10n.tr("menu.quit"), keyEquivalent: "q", handler: onQuit)

        let menu = NSMenu(title: Self.brandTitle)
        menu.autoenablesItems = false
        menu.addItem(NSMenuItem.sectionHeader(title: Self.brandTitle))
        menu.addItem(updateItem)
        menu.addItem(updateSeparator)
        menu.addItem(settingsSaveItem)
        menu.addItem(settingsSaveAdviceItem)
        menu.addItem(settingsSaveSeparator)
        menu.addItem(pairingItem)
        menu.addItem(openItem)
        menu.addItem(notesItem)
        menu.addItem(stopItem)
        menu.addItem(standbyStatusItem)
        menu.addItem(standbyToggleItem)
        menu.addItem(microphoneItem)
        menu.addItem(newConversationItem)
        menu.addItem(.separator())
        menu.addItem(presentationItem)
        menu.addItem(soundsItem)
        menu.addItem(clearAnnotationsItem)
        menu.addItem(.separator())
        menu.addItem(appearanceMenuItem)
        menu.addItem(orbItem)
        menu.addItem(launchAtLoginItem)
        menu.addItem(settingsItem)
        menu.addItem(setupItem)
        menu.addItem(licensesItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)
        super.init()
        menu.delegate = self
        CaptureMenuVisibility.shared.alwaysShow(menu)
        statusItem.menu = menu

        settings.$hybridBar.removeDuplicates().sink { [weak self] enabled in
            self?.classicBarItem.state = enabled ? .off : .on
            self?.hybridBarItem.state = enabled ? .on : .off
        }.store(in: &cancellables)

        settings.$appearance.map(\.showsOrb).removeDuplicates().sink { [weak self] shown in
            self?.isOrbShown = shown
            self?.applyOrbTitle()
        }.store(in: &cancellables)

        Publishers.Merge4(
            settings.$hasCompletedOnboarding.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            settings.$onboardingOutcome.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            settings.$onboardingStep.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            settings.$onboardingUpdatedIncomplete.dropFirst().map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.applySetupTitle()
        }
        .store(in: &cancellables)

        updateHotKeyName(hotKeyName)
        applyPresentationState(active: studioMode.isActive)
        applySoundsState(enabled: studioMode.soundsEnabled)
        applyLaunchAtLoginState(enabled: activeLoginItem.isEnabled)

        activeLoginItem.$status
            .sink { [weak self] status in
                self?.applyLaunchAtLoginState(enabled: status == .enabled)
            }
            .store(in: &cancellables)

        studioMode.isActivePublisher
            .dropFirst()
            .sink { [weak self] active in
                self?.applyPresentationState(active: active)
            }
            .store(in: &cancellables)

        studioMode.$soundsEnabled
            .dropFirst()
            .sink { [weak self] enabled in
                self?.applySoundsState(enabled: enabled)
            }
            .store(in: &cancellables)

        AppLocalization.shared.$revision
            .sink { [weak self] _ in
                self?.refreshLocalizedStrings()
            }
            .store(in: &cancellables)

        self.saveStatus.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.applySaveStatus()
            }
            .store(in: &cancellables)

        activeStandby.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.applyStandby()
            }
            .store(in: &cancellables)

        refreshLocalizedStrings()
    }

    var menuForTesting: NSMenu? { statusItem.menu }
    var buttonToolTipForTesting: String? { statusItem.button?.toolTip }

    func removeStatusItemForTesting() {
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    private var isStoppableListening: Bool {
        guard isListening else { return false }
        // Passive standby watching keeps the microphone indicator on, but has no running task or active dictation to stop.
        if standby.isEnabled && standby.isMicrophoneOpen && standby.phase != .listeningCommand {
            return false
        }
        return true
    }

    private var canStop: Bool {
        isBusy || isStoppableListening || hasOtherStoppableWork()
    }

    /// While a task runs (even with the bar minimized) the icon shows motion and Stop Task is enabled.
    func setBusy(_ busy: Bool) {
        guard busy != isBusy else { return }
        isBusy = busy
        stopItem.isEnabled = canStop
        newConversationItem.isEnabled = !busy
        newConversationItem.toolTip = L10n.tr(busy ? "menu.new_thread.busy_tooltip" : "menu.new_thread.tooltip")
        applySymbol()
    }

    /// The microphone's state stays visible here when the orb is hidden.
    func setListening(_ listening: Bool) {
        guard listening != isListening else { return }
        isListening = listening
        applyMicrophone()
        applySymbol()
    }

    /// The line stays after "Later" and while the window waits: it follows the state alone.
    func setUpdate(_ state: UpdateState) {
        update = state
        applyUpdate()
    }

    var buttonImageForTesting: NSImage? { statusItem.button?.image }

    /// nil while remote access is off. Here it can also be turned off when the orb is hidden.
    func setAccess(_ status: RemoteAccess.Status?) {
        guard status != access else { return }
        access = status
        applyAccess()
        applySymbol()
    }

    private func applyAccess() {
        accessItem.title = access.map { $0.minutesLeft.map { L10n.format("menu.remote.left", String($0)) } ?? L10n.tr("menu.remote.until_off") } ?? ""
        accessOffItem.title = L10n.tr("menu.remote.turn_off")
        guard let menu = statusItem.menu, (accessItem.menu == nil) != (access == nil) else { return }
        // At the top, right under the name.
        for (index, item) in [accessItem, accessOffItem, accessSeparator].enumerated() {
            if access == nil { menu.removeItem(item) } else { menu.insertItem(item, at: 1 + index) }
        }
    }

    func setPairing(_ waits: Bool) { pairingItem.isHidden = !waits }

    private func applyUpdate() {
        let title = update.menuTitle
        updateItem.title = title ?? ""
        updateItem.isHidden = title == nil
        updateSeparator.isHidden = title == nil
    }

    private func applySaveStatus() {
        let title = saveStatus.title
        let advice = saveStatus.advice
        settingsSaveItem.title = title ?? ""
        settingsSaveItem.isHidden = title == nil
        settingsSaveAdviceItem.title = advice ?? ""
        settingsSaveAdviceItem.isHidden = title == nil || advice == nil || advice?.isEmpty == true
        settingsSaveSeparator.isHidden = title == nil
    }

    private func applyMicrophone() {
        microphoneItem.title = L10n.tr(isListening ? "orb.menu.mic_on" : "orb.menu.mic_off")
        microphoneItem.image = NSImage(systemSymbolName: isListening ? "mic.fill" : "mic.slash", accessibilityDescription: nil)
        stopItem.isEnabled = canStop
    }

    private func applyStandby() {
        if let status = standby.menuStatusLine {
            standbyStatusItem.title = status.title
            standbyStatusItem.image = NSImage(systemSymbolName: status.symbol, accessibilityDescription: nil)
            standbyStatusItem.isHidden = false
        } else {
            standbyStatusItem.title = ""
            standbyStatusItem.image = nil
            standbyStatusItem.isHidden = true
        }
        standbyToggleItem.title = standby.menuToggleTitle
        stopItem.isEnabled = canStop
    }

    private func applyOrbTitle() { orbItem.title = L10n.tr(isOrbShown ? "orb.menu.hide" : "orb.menu.show") }

    private func applySetupTitle() {
        switch OnboardingLaunchPolicy.menuAction(for: settings).label {
        case .setup:
            setupItem.title = L10n.tr("menu.setup")
        case .finishStep(let step, let total):
            setupItem.title = L10n.format("menu.setup.finish_step", String(step), String(total))
        case .finish:
            setupItem.title = L10n.tr("menu.setup.finish")
        }
    }

    func refreshLocalizedStrings() {
        applyAccess()
        applySaveStatus()
        applyUpdate()
        applyStandby()
        applyMicrophone()
        applyOrbTitle()
        applySetupTitle()
        pairingItem.title = L10n.tr("menu.pairing")
        notesItem.title = L10n.tr("menu.notes")
        stopItem.title = L10n.tr("menu.stop_task")
        newConversationItem.title = L10n.tr("menu.new_thread")
        newConversationItem.toolTip = L10n.tr(isBusy ? "menu.new_thread.busy_tooltip" : "menu.new_thread.tooltip")
        if #available(macOS 14.4, *) {
            presentationItem.title = L10n.tr("menu.presentation_mode")
            presentationItem.subtitle = L10n.tr("menu.presentation_mode.until_quit")
        } else {
            presentationItem.title = "\(L10n.tr("menu.presentation_mode")) (\(L10n.tr("menu.presentation_mode.until_quit")))"
        }
        presentationItem.toolTip = L10n.tr("menu.presentation_mode.tooltip")
        soundsItem.title = L10n.tr("menu.ptt_sounds")
        soundsItem.toolTip = L10n.tr("menu.ptt_sounds.tooltip")
        clearAnnotationsItem.title = L10n.tr("menu.clear_annotations")
        clearAnnotationsItem.toolTip = L10n.tr("menu.clear_annotations.tooltip")
        let appearanceTitle = L10n.tr("menu.bar_appearance")
        appearanceSubmenu.title = appearanceTitle
        appearanceMenuItem.title = appearanceTitle
        classicBarItem.title = L10n.tr("menu.bar.classic")
        hybridBarItem.title = L10n.tr("menu.bar.hybrid")
        launchAtLoginItem.title = L10n.tr("menu.launch_at_login")
        launchAtLoginItem.toolTip = L10n.tr("menu.launch_at_login.tooltip")
        settingsItem.title = L10n.tr("menu.settings")
        applySetupTitle()
        licensesItem.title = L10n.tr("menu.licenses")
        quitItem.title = L10n.tr("menu.quit")
        updateHotKeyName(currentHotKeyName)
        applySymbol()
    }

    private func applyPresentationState(active: Bool) {
        isPresentationActive = active
        presentationItem.state = active ? .on : .off
        applySymbol()
    }

    private func applySoundsState(enabled: Bool) {
        soundsItem.state = enabled ? .on : .off
    }

    private func applyLaunchAtLoginState(enabled: Bool) {
        launchAtLoginItem.state = enabled ? .on : .off
    }

    /// Something besides the task can be stopped (a local command or its question), read when the menu opens: Stop Task
    /// is offered for it too.
    var hasOtherStoppableWork: () -> Bool = { false }

    func menuWillOpen(_ menu: NSMenu) {
        loginItem.refresh()
        refreshLocalizedStrings()
        stopItem.isEnabled = canStop
    }

    private func applySymbol() {
        guard let button = statusItem.button else { return }
        let name = isListening ? "mic.fill" : isBusy ? "cursorarrow.motionlines" : "waveform"
        var description: String
        if isListening {
            description = L10n.tr("orb.menu.mic_on")
        } else if isBusy {
            description = L10n.tr("menu.status.working")
        } else if isPresentationActive {
            description = L10n.tr("menu.status.presentation")
        } else {
            description = Self.brandTitle
        }
        if access != nil { description = L10n.format("menu.remote.a11y", description) }
        var image = NSImage(systemSymbolName: name, accessibilityDescription: description)
            ?? NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: Self.brandTitle)
        if access != nil { image = image.map { Self.withAccessSign($0, description) } }
        image?.isTemplate = true
        let length = access == nil ? NSStatusItem.squareLength : NSStatusItem.variableLength
        if statusItem.length != length { statusItem.length = length }
        button.image = image
        button.toolTip = description
    }

    /// The usual icon and the sign of remote access beside it, as one template image.
    private static func withAccessSign(_ icon: NSImage, _ description: String) -> NSImage {
        guard let sign = NSImage(systemSymbolName: RemoteAccessSign.symbol, accessibilityDescription: nil) else { return icon }
        let gap: CGFloat = 4
        let size = NSSize(width: icon.size.width + gap + sign.size.width, height: max(icon.size.height, sign.size.height))
        let both = NSImage(size: size, flipped: false) { _ in
            icon.draw(in: NSRect(x: 0, y: (size.height - icon.size.height) / 2, width: icon.size.width, height: icon.size.height))
            sign.draw(in: NSRect(x: icon.size.width + gap, y: (size.height - sign.size.height) / 2, width: sign.size.width, height: sign.size.height))
            return true
        }
        both.accessibilityDescription = description
        return both
    }

    /// Shows the current global shortcut next to "Open Hyperglide".
    func updateHotKeyName(_ name: String) {
        currentHotKeyName = name
        let title = L10n.tr("menu.open")
        guard !name.isEmpty else {
            openItem.attributedTitle = nil
            openItem.title = title
            return
        }
        let font = NSFont.menuFont(ofSize: 0)
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = [NSTextTab(textAlignment: .right, location: 200)]
        let attributed = NSMutableAttributedString(string: title, attributes: [.font: font, .paragraphStyle: paragraph])
        attributed.append(NSAttributedString(string: "\t\(name)", attributes: [
            .font: font,
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph,
        ]))
        openItem.title = title
        openItem.attributedTitle = attributed
    }
}

/// A menu item that runs a closure.
final class StatusMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, keyEquivalent: String = "", handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: keyEquivalent)
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func run() {
        handler()
    }
}
