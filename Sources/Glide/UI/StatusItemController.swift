import AppKit
import Combine
import GlideCore

/// The menu bar item: open the panel, stop the task, start over, presentation controls, settings, setup, quit.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private static let brandTitle = Brand.name

    private let statusItem: NSStatusItem
    /// Where the update is; hidden without one.
    private let updateItem: StatusMenuItem
    private let updateSeparator = NSMenuItem.separator()
    private var update: UpdateState = .none
    private let openItem: StatusMenuItem
    private let notesItem: StatusMenuItem
    private let stopItem: StatusMenuItem
    /// Says whether the microphone is on; nothing to press.
    private let microphoneItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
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
         onShowUpdate: @escaping () -> Void = {}) {
        let activeLoginItem = loginItem ?? LoginItemController(service: InertLoginItemService())
        self.loginItem = activeLoginItem
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateItem = StatusMenuItem(title: "", handler: onShowUpdate)
        updateItem.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: nil)
        openItem = StatusMenuItem(title: L10n.tr("menu.open"), handler: onShowPanel)
        notesItem = StatusMenuItem(title: L10n.tr("menu.notes"), handler: onShowNotes)
        stopItem = StatusMenuItem(title: L10n.tr("menu.stop_task"), handler: onStopTask)
        stopItem.isEnabled = false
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
        menu.addItem(openItem)
        menu.addItem(notesItem)
        menu.addItem(stopItem)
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
        statusItem.menu = menu

        settings.$hybridBar.removeDuplicates().sink { [weak self] enabled in
            self?.classicBarItem.state = enabled ? .off : .on
            self?.hybridBarItem.state = enabled ? .on : .off
        }.store(in: &cancellables)

        settings.$appearance.map(\.showsOrb).removeDuplicates().sink { [weak self] shown in
            self?.isOrbShown = shown
            self?.applyOrbTitle()
        }.store(in: &cancellables)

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

        refreshLocalizedStrings()
    }

    var menuForTesting: NSMenu? { statusItem.menu }
    var buttonToolTipForTesting: String? { statusItem.button?.toolTip }

    func removeStatusItemForTesting() {
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    /// While a task runs (even with the bar minimized) the icon shows motion and Stop Task is enabled.
    func setBusy(_ busy: Bool) {
        guard busy != isBusy else { return }
        isBusy = busy
        stopItem.isEnabled = busy || isListening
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

    private func applyUpdate() {
        let title = update.menuTitle
        updateItem.title = title ?? ""
        updateItem.isHidden = title == nil
        updateSeparator.isHidden = title == nil
    }

    private func applyMicrophone() {
        microphoneItem.title = L10n.tr(isListening ? "orb.menu.mic_on" : "orb.menu.mic_off")
        microphoneItem.image = NSImage(systemSymbolName: isListening ? "mic.fill" : "mic.slash", accessibilityDescription: nil)
        stopItem.isEnabled = isBusy || isListening
    }

    private func applyOrbTitle() { orbItem.title = L10n.tr(isOrbShown ? "orb.menu.hide" : "orb.menu.show") }

    func refreshLocalizedStrings() {
        applyUpdate()
        applyMicrophone()
        applyOrbTitle()
        notesItem.title = L10n.tr("menu.notes")
        stopItem.title = L10n.tr("menu.stop_task")
        newConversationItem.title = L10n.tr("menu.new_thread")
        newConversationItem.toolTip = L10n.tr(isBusy ? "menu.new_thread.busy_tooltip" : "menu.new_thread.tooltip")
        presentationItem.title = L10n.tr("menu.presentation_mode")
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
        setupItem.title = L10n.tr("menu.setup")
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
        stopItem.isEnabled = isBusy || isListening || hasOtherStoppableWork()
    }

    private func applySymbol() {
        guard let button = statusItem.button else { return }
        let name = isListening ? "mic.fill" : isBusy ? "cursorarrow.motionlines" : "waveform"
        let description: String
        if isListening {
            description = L10n.tr("orb.menu.mic_on")
        } else if isBusy {
            description = L10n.tr("menu.status.working")
        } else if isPresentationActive {
            description = L10n.tr("menu.status.presentation")
        } else {
            description = Self.brandTitle
        }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description)
            ?? NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: Self.brandTitle)
        image?.isTemplate = true
        button.image = image
        button.toolTip = description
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
