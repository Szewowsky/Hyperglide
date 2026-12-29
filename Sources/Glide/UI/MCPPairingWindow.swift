import AppKit
import Combine
import GlideCore
import SwiftUI

extension MCPGrant {
    @MainActor var title: String {
        switch self {
        case .shelf: L10n.tr("mcp.grant.shelf.title")
        case .skills: L10n.tr("mcp.grant.skills.title")
        case .recording: L10n.tr("mcp.grant.recording.title")
        case .tasks: L10n.tr("mcp.grant.tasks.title")
        }
    }

    @MainActor var detail: String {
        switch self {
        case .shelf: L10n.tr("mcp.grant.shelf.detail")
        case .skills: L10n.tr("mcp.grant.skills.detail")
        case .recording: L10n.tr("mcp.grant.recording.detail")
        case .tasks: L10n.tr("mcp.grant.tasks.detail")
        }
    }
}

@MainActor
final class MCPPairingModel: ObservableObject {
    /// The code, then the access, then the question. Only the last one can be approved.
    enum Step: Int, CaseIterable {
        case code, access, consent

        var key: String {
            switch self {
            case .code: "mcp.card.step.code"
            case .access: "mcp.card.step.access"
            case .consent: "mcp.card.step.consent"
            }
        }
    }

    enum Control: Hashable {
        case grant(MCPGrant), decline, back, next, approve
        /// A finished step in the rail.
        case step(Step)
    }

    @Published fileprivate(set) var card: MCPPairingCard?
    fileprivate(set) var separateFromT3 = false
    @Published fileprivate(set) var step = Step.code
    /// What the user turned on. Empty on every new card.
    @Published fileprivate(set) var allowed: Set<MCPGrant> = []
    var duration: String { L10n.tr(card?.isPermanent == true ? "mcp.card.scope.permanent" : "mcp.card.scope.channel") }
    /// Approving or going on came to nothing. The window then only says so.
    enum Failure {
        case notSaved, expired

        var title: String { L10n.tr(self == .notSaved ? "mcp.card.not_saved.title" : "mcp.card.expired.title") }
        var detail: String { L10n.tr(self == .notSaved ? "mcp.card.not_saved.detail" : "mcp.card.expired.detail") }
    }
    @Published fileprivate(set) var failure: Failure?
    /// The control of the last press that didn't count.
    @Published fileprivate(set) var refused: Control?
    @Published fileprivate(set) var focus: Control?
    @Published var maxHeight: CGFloat = .infinity
    /// How many times the user changed the step of this card.
    @Published fileprivate(set) var moves = 0
    /// The step just changed, and motion isn't reduced.
    fileprivate(set) var opensClasp = false
    /// Falls together with the full seconds left.
    fileprivate(set) var tick = Date()

    fileprivate(set) var onToggle: (MCPGrant) -> Void = { _ in }
    fileprivate(set) var onPress: (Control) -> Void = { _ in }
    fileprivate(set) var onHeight: (CGFloat) -> Void = { _ in }
    fileprivate(set) var cardNow: () -> UInt64 = MCPClock.now

    var isAttemptRefused: Bool { refused != nil }

    var title: String {
        if let failure { return failure.title }
        return card?.clientName.map { L10n.format("mcp.card.title", $0) } ?? L10n.tr("mcp.card.title.unnamed")
    }

    /// What the current step asks. The window keeps `title` the whole time.
    var heading: String {
        guard failure == nil, step != .consent else { return title }
        let key = step == .code ? "mcp.card.code.title" : "mcp.card.access.title"
        return card?.clientName.map { L10n.format(key, $0) } ?? L10n.tr(key + ".unnamed")
    }

    /// Of the one deadline that came with the code. No step starts it again.
    var secondsLeft: Int {
        guard let deadline = card?.deadline, case let now = cardNow(), deadline > now else { return 0 }
        return Int((deadline - now + NSEC_PER_SEC - 1) / NSEC_PER_SEC)
    }

    func names(of grants: Set<MCPGrant>) -> String {
        let names = (card?.offered ?? []).filter(grants.contains).map(\.title)
        return names.isEmpty ? L10n.tr("mcp.card.no_access") : names.joined(separator: ", ")
    }

    var accessAfter: String { "\(L10n.tr("mcp.card.after")): \(names(of: allowed))" }

    var primary: Control { step == .consent ? .approve : .next }

    func label(of control: Control) -> String {
        switch control {
        case .grant(let grant): grant.title
        case .decline: L10n.tr(failure != nil ? "mcp.card.close" : "mcp.card.decline")
        case .back: L10n.tr("mcp.card.back")
        case .next: L10n.tr(step == .code ? "mcp.card.code.next" : "mcp.card.next")
        case .approve: L10n.tr("mcp.card.approve")
        case .step(let step): L10n.tr(step.key)
        }
    }

    fileprivate var grantControls: [Control] {
        step == .access ? (card?.offered ?? []).map(Control.grant) : []
    }

    /// In the order of Tab, which is the order on screen.
    fileprivate var controls: [Control] {
        if failure != nil { return [.decline] }
        return Step.allCases.filter { $0.rawValue < step.rawValue }.map(Control.step) + grantControls
            + [.decline] + (step == .code ? [] : [.back]) + [primary]
    }

    /// Where the keyboard starts in a step: never on what goes on or approves.
    fileprivate var landing: Control { failure != nil ? .decline : grantControls.first ?? .decline }
}

/// The card with the code to compare: by itself in a corner, never in a recording, never with the user's keyboard.
/// A click in it or `takeKeyboard` gives it the keyboard; Return never approves. Three steps share the code's 60 s.
@MainActor
final class MCPPairingWindowController {
    /// The bar, the orb and other small windows on the screen the card is about to open on.
    var taken: @MainActor (NSRect) -> [CGRect] = { _ in [] }
    var currentInputEvent: @MainActor () -> NSEvent? = { NSApp?.currentEvent }
    var isVoiceOverRunning: @MainActor () -> Bool = { NSWorkspace.shared.isVoiceOverEnabled }
    var uptime: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var announce: @MainActor (String) -> Void = { AccessibilityNotification.Announcement($0).post() }
    var reduceMotion: @MainActor () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// The clock of `MCPPairingCard.deadline`.
    var cardNow: @MainActor () -> UInt64 = { MCPClock.now() }

    let model = MCPPairingModel()
    private let connections: MCPConnections
    private let surface: OrbSurface
    private let offscreen: Bool
    private var corner = UpdatePlacement.topRight
    private var visible = CGRect.zero
    private var height: CGFloat = 300
    /// When the question on screen became what it is now.
    private var shownAt: TimeInterval = 0
    private var observation: AnyCancellable?

    var isOpen: Bool { surface.isShown }
    var panelForTesting: OrbPanel { surface.panel }

    init(connections: MCPConnections, offscreen: Bool = false) {
        self.connections = connections
        self.offscreen = offscreen
        let host = OrbHostingView(rootView: MCPPairingView(model: model).followsLook())
        host.sizingOptions = []
        // `OrbPanel` asks macOS to leave it out of recordings from its first moment, whatever the presentation settings are.
        surface = OrbSurface(content: host, size: CGSize(width: MCPPairingView.width, height: 300), offscreen: offscreen, hasShadow: true)
        surface.panel.level = .floating
        surface.panel.setAccessibilitySubrole(.dialog)
        surface.panel.onEvent = { [weak self] event in self?.handle(event) ?? false }
        model.cardNow = { [weak self] in self?.cardNow() ?? 0 }
        model.onHeight = { [weak self] height in self?.fit(height) }
        model.onToggle = { [weak self] grant in self?.toggle(grant) }
        model.onPress = { [weak self] control in self?.press(control) }
        observation = connections.$card.sink { [weak self] card in self?.show(card) }
    }

    /// From the menu, for whoever doesn't use the mouse.
    func takeKeyboard() {
        guard isOpen else { return }
        if model.focus == nil { model.focus = model.landing }
        if !offscreen { surface.panel.makeKeyAndOrderFront(nil) }
    }

    private func show(_ card: MCPPairingCard?) {
        guard card != model.card else { return }
        // What went wrong stays until the user has seen it, unless there is a new question.
        if card == nil, model.failure != nil { return }
        // The server takes the card away right on time. Whoever was on their way to "Connect" must not take that for a yes.
        if card == nil, let old = model.card, model.moves > 0, old.deadline <= cardNow() { return fail(.expired) }
        guard let card else { return close() }
        model.failure = nil
        model.refused = nil
        model.allowed = []
        model.focus = nil
        model.step = .code
        model.moves = 0
        model.opensClasp = false
        model.separateFromT3 = !card.isPermanent && connections.connections.contains {
            guard case .permanent = $0.id else { return false }
            return $0.projects == .all && $0.name == T3Connection.name
        }
        model.card = card
        let now = cardNow(), left = card.deadline > now ? card.deadline - now : 0
        model.tick = Date(timeIntervalSinceNow: Double(left % NSEC_PER_SEC) / Double(NSEC_PER_SEC) - 1)
        shownAt = uptime()
        if !isOpen {
            let screen = offscreen ? nil : (NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main)
            visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            corner = .best(width: MCPPairingView.width, in: visible, avoiding: taken(visible))
            model.maxHeight = visible.height - 2 * UpdatePlacement.edge
        }
        surface.panel.setAccessibilityTitle(model.title)
        surface.panel.contentView?.layoutSubtreeIfNeeded()
        place()
        surface.show(fade: reduceMotion() ? 0 : 0.18)
        // Only a click makes it the key window: it opened without the user.
        surface.panel.takesKeyboard = true
        announce("\(model.title) \(MCPPairingView.spoken(card.code))")
    }

    private func close() {
        model.card = nil
        model.failure = nil
        surface.hide(fade: reduceMotion() ? 0 : 0.12)
    }

    // MARK: Answers

    private func toggle(_ grant: MCPGrant) {
        guard let card = model.card, model.failure == nil, model.step == .access, card.offered.contains(grant) else { return }
        // Off works at once, on is part of the approval.
        guard model.allowed.contains(grant) || isDeliberate(currentInputEvent()) else { return refuse(.grant(grant)) }
        model.allowed.formSymmetricDifference([grant])
    }

    /// The choices stay. So does the deadline.
    private func go(to step: MCPPairingModel.Step) {
        guard step != model.step else { return }
        model.opensClasp = !reduceMotion()
        model.step = step
        model.moves += 1
        model.refused = nil
        // Only for whoever uses the keyboard: a click leaves no ring behind.
        if model.focus != nil { model.focus = model.landing }
        shownAt = uptime()
        surface.panel.contentView?.layoutSubtreeIfNeeded()
        surface.panel.invalidateShadow()
        announce(step == .consent ? "\(model.heading) \(model.accessAfter). \(model.duration)" : model.heading)
    }

    /// Declining and going back work at once. Going on and approving need a deliberate press on their button, 0.4 s after
    /// the step came up.
    private func press(_ control: MCPPairingModel.Control) {
        guard let card = model.card else { return }
        let event = currentInputEvent()
        if let event, UISyntheticInputFilter.isSynthetic(event) { return refuse(control) }
        switch control {
        case .grant(let grant): toggle(grant)
        case .decline:
            if model.failure == nil { _ = connections.answer(card.id, approve: false) }
            close()
        case .back:
            if model.failure == nil, let previous = MCPPairingModel.Step(rawValue: model.step.rawValue - 1) { go(to: previous) }
        case .step(let step):
            if model.failure == nil, step.rawValue < model.step.rawValue { go(to: step) }
        case .next:
            guard model.failure == nil, let next = MCPPairingModel.Step(rawValue: model.step.rawValue + 1) else { return }
            guard card.deadline > cardNow() else { return fail(.expired) }
            guard isDeliberate(event) else { return refuse(.next) }
            go(to: next)
        case .approve:
            guard model.failure == nil, model.step == .consent else { return }
            guard isDeliberate(event) else { return refuse(.approve) }
            switch connections.answer(card.id, approve: true, grants: model.allowed) {
            case .accepted: close()
            case .tooLate: fail(.expired)
            case .notSaved: fail(.notSaved)
            }
        }
    }

    private func fail(_ failure: MCPPairingModel.Failure) {
        model.failure = failure
        model.focus = nil
        surface.panel.setAccessibilityTitle(model.title)
        announce("\(model.title). \(failure.detail)")
    }

    private func isDeliberate(_ event: NSEvent?) -> Bool {
        DeliberateDecisionInput.admits(event.map(DeliberateDecisionInput.init(event:)), shownAt: shownAt, now: uptime(),
                                       voiceOver: isVoiceOverRunning(), minimumAge: CommandPanelController.confirmReturnDelay)
    }

    /// Said every time: whoever doesn't see the card would take silence for an answer.
    private func refuse(_ control: MCPPairingModel.Control) {
        guard model.failure == nil else { return }
        if model.refused != control { model.refused = control }
        announce(L10n.format("bar.confirm.attempt_refused_no_return", model.label(of: control)))
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, model.card != nil else { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch (event.keyCode, flags) {
        case (125, []), (126, []), (121, []), (116, []):
            func scroll(_ view: NSView?) -> NSScrollView? { view as? NSScrollView ?? view?.subviews.lazy.compactMap(scroll).first }
            guard let list = scroll(surface.panel.contentView), let document = list.documentView else { return false }
            var point = list.documentVisibleRect.origin
            let down = event.keyCode == 125 || event.keyCode == 121
            point.y += (down == document.isFlipped ? 1 : -1) * max(1, list.documentVisibleRect.height - 16)
            document.scroll(point)
        case (53, []): press(.decline)
        case (48, []): moveFocus(by: 1)
        case (48, .shift): moveFocus(by: -1)
        case (49, []):
            if let focus = model.focus, !event.isARepeat { press(focus) }
        case (36, []), (76, []):
            // On "Deny" and on a way back Return can only mean that. It never goes on or approves.
            switch model.focus {
            case .decline, .back, .step: if !event.isARepeat, let focus = model.focus { press(focus) }
            default: if !event.isARepeat { refuse(model.focus ?? model.primary) }
            }
        default: return false
        }
        return true
    }

    private func moveFocus(by step: Int) {
        let controls = model.controls
        guard let current = model.focus.flatMap(controls.firstIndex(of:)) else {
            model.focus = step > 0 ? controls.first : controls.last
            return
        }
        model.focus = controls[(current + step + controls.count) % controls.count]
    }

    // MARK: Place

    private func fit(_ height: CGFloat) {
        guard height > 0, height != self.height else { return }
        self.height = height
        place()
    }

    private func place() {
        guard !visible.isEmpty else { return }
        surface.setFrame(corner.frame(size: CGSize(width: MCPPairingView.width, height: ceil(height)), in: visible))
        surface.panel.invalidateShadow()
    }
}

// MARK: - View

struct MCPPairingView: View {
    static let width: CGFloat = 372
    private static let inset: CGFloat = 20

    @ObservedObject var model: MCPPairingModel
    @ObservedObject private var l10n = AppLocalization.shared
    @AccessibilityFocusState private var isHeadingFocused: Bool

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 16, style: .continuous) }

    /// Digit by digit, not as a number.
    static func spoken(_ code: String) -> String { code.map(String.init).joined(separator: " ") }

    var body: some View {
        VStack(spacing: 10) {
            if model.card != nil, model.failure == nil { MCPPairingRail(model: model) }
            VStack(alignment: .leading, spacing: 14) {
                if let failure = model.failure {
                    failed(failure)
                } else if let card = model.card {
                    question(card)
                }
            }
            .padding(Self.inset)
            .frame(width: Self.width, alignment: .leading)
            .background(OrbSurfaceFill(shape: shape))
            .clipShape(shape)
        }
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { model.onHeight($0) }
        .frame(maxHeight: .infinity, alignment: .top)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.title)
        // The button that was pressed is gone or means something else now.
        .onChange(of: model.moves) { if model.moves > 0 { isHeadingFocused = true } }
    }

    private func question(_ card: MCPPairingCard) -> some View {
        MCPPairingColumn(maxHeight: model.maxHeight - MCPPairingRail.height - 10 - 2 * Self.inset) {
            header(card)
            ViewThatFits(in: .vertical) {
                content(card)
                ScrollViewReader { reader in
                    ScrollView { content(card).padding(.bottom, 12) }
                        .onChange(of: model.focus) { if let focus = model.focus, case .grant = focus { reader.scrollTo(focus, anchor: .center) } }
                }
                .mask {
                    VStack(spacing: 0) {
                        Rectangle()
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 12)
                    }
                }
                .overlay(alignment: .bottom) { Rectangle().fill(SettingsTheme.hairline).frame(height: 1) }
            }
            // Every step starts at its top.
            .id(model.step)
            // Room for the focus ring, which a scroll view would cut off.
            .padding(.horizontal, -6)
            footer
        }
    }

    private func content(_ card: MCPPairingCard) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            switch model.step {
            case .code: comparison(card)
            case .access: choices(card)
            case .consent: summary(card)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 6)
    }

    @ViewBuilder
    private func header(_ card: MCPPairingCard) -> some View {
        if model.step == .consent {
            title("questionmark.circle.fill", tint: .uiNotice)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                heading
                note(l10n.tr(model.step == .code ? "mcp.card.code.detail" : "mcp.card.access.detail"))
            }
        }
    }

    // MARK: Steps

    @ViewBuilder
    private func comparison(_ card: MCPPairingCard) -> some View {
        HStack(spacing: 16) {
            Text(card.code.prefix(3))
            Text(card.code.dropFirst(3))
        }
        .font(.system(size: 34, weight: .semibold))
        .tracking(3)
        .monospacedDigit()
        .foregroundStyle(SettingsTheme.ink)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(SettingsTheme.well))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(l10n.tr("mcp.card.code"))
        .accessibilityValue(Self.spoken(card.code))
        aside("info.circle", l10n.tr(card.isPermanent ? "mcp.card.code_note" : "mcp.card.name_note"))
        if model.separateFromT3 { aside("link", l10n.tr("mcp.card.separate_t3")) }
        aside("lock", l10n.tr("mcp.card.code.no_access"))
    }

    @ViewBuilder
    private func choices(_ card: MCPPairingCard) -> some View {
        MCPPairingAccess(model: model)
        if card.isPermanent { aside("folder", l10n.tr("t3.scope")) }
        VStack(alignment: .leading, spacing: 10) {
            ForEach(card.offered, id: \.self) { grant in
                if grant != card.offered.first { Rectangle().fill(SettingsTheme.hairline).frame(height: 1) }
                row(grant, wasOn: card.lastGrants.contains(grant)).id(MCPPairingModel.Control.grant(grant))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(SettingsTheme.well))
    }

    @ViewBuilder
    private func summary(_ card: MCPPairingCard) -> some View {
        MCPPairingAccess(model: model)
        fact(l10n.tr("mcp.card.step.code")) {
            Text("\(card.code.prefix(3)) \(card.code.dropFirst(3))").fontWeight(.semibold).monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(l10n.tr("mcp.card.code"))
        .accessibilityValue(Self.spoken(card.code))
        if card.isPermanent { aside("folder", l10n.tr("t3.scope")) }
        aside("link", model.duration)
        if !model.allowed.isDisjoint(with: [.shelf, .skills]) { aside("exclamationmark.circle", l10n.tr("mcp.card.provider")) }
    }

    // MARK: Parts

    private var heading: some View {
        Text(model.heading)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(SettingsTheme.ink)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($isHeadingFocused)
    }

    private func fact(_ name: String, @ViewBuilder _ value: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(name).foregroundStyle(SettingsTheme.inkSecondary)
            value().foregroundStyle(SettingsTheme.ink)
        }
        .font(.system(size: 13))
        .accessibilityElement(children: .combine)
    }

    private func aside(_ symbol: String, _ text: String, tint: Color = SettingsTheme.inkSecondary, ink: Color = SettingsTheme.inkSecondary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).font(.system(size: 11.5)).foregroundStyle(tint).frame(width: 14).accessibilityHidden(true)
            note(text, ink: ink)
        }
    }

    private func title(_ symbol: String, tint: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).font(.system(size: 16)).foregroundStyle(tint).accessibilityHidden(true)
            heading
        }
    }

    private func row(_ grant: MCPGrant, wasOn: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(grant.title).font(.system(size: 13, weight: .medium)).foregroundStyle(SettingsTheme.ink)
                    if wasOn { Text(l10n.tr("mcp.card.last_time")).font(.system(size: 11)).foregroundStyle(SettingsTheme.inkSecondary) }
                }
                note(grant.detail)
            }
            .accessibilityHidden(true)
            Toggle(grant.title, isOn: Binding(get: { model.allowed.contains(grant) }, set: { _ in model.onToggle(grant) }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .tint(Color.uiAccent)
                .accessibilityHint([wasOn ? l10n.tr("mcp.card.last_time") + "." : nil, grant.detail].compactMap { $0 }.joined(separator: " "))
        }
        .overlay(ring(.grant(grant), radius: 7).padding(.horizontal, -8).padding(.vertical, -5))
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.step == .consent { note(l10n.tr("mcp.card.timeout")) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    timeLeft
                    Spacer(minLength: 0)
                    hiddenBadge
                }
                VStack(alignment: .leading, spacing: 4) {
                    timeLeft
                    hiddenBadge
                }
            }
            .font(.system(size: 11.5))
            .foregroundStyle(SettingsTheme.inkSecondary)
            // Its place is kept from the start, for the longest name in this step, so the buttons never move.
            ZStack(alignment: .topLeading) {
                ForEach(model.grantControls + [model.primary], id: \.self) { refusal(of: $0).hidden() }
                if let refused = model.refused { refusal(of: refused).foregroundStyle(SettingsTheme.ink) }
            }
            HStack(spacing: 8) {
                button(.decline)
                Spacer(minLength: 0)
                if model.step != .code { button(.back) }
                button(model.primary, isPrimary: true)
                    .accessibilityHint(model.step == .consent ? l10n.tr("mcp.card.approve.hint") : "")
            }
        }
    }

    private var timeLeft: some View {
        HStack(spacing: 5) {
            Image(systemName: "clock").accessibilityHidden(true)
            TimelineView(.periodic(from: model.tick, by: 1)) { _ in
                Text(l10n.format("mcp.card.expires", String(model.secondsLeft))).monospacedDigit()
            }
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private var hiddenBadge: some View {
        HStack(spacing: 5) {
            Image(systemName: "eye.slash.fill").font(.system(size: 11)).accessibilityHidden(true)
            Text(l10n.tr("bar.confirm.private_badge"))
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    private func refusal(of control: MCPPairingModel.Control) -> some View {
        Text(l10n.format("bar.confirm.attempt_refused_no_return", model.label(of: control)))
            .font(.system(size: 11.5))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func failed(_ failure: MCPPairingModel.Failure) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            title("exclamationmark.triangle.fill", tint: .red)
            note(failure.detail)
            HStack {
                Spacer(minLength: 0)
                button(.decline)
            }
        }
    }

    private func button(_ control: MCPPairingModel.Control, isPrimary: Bool = false) -> some View {
        Button(model.label(of: control)) { model.onPress(control) }
            .buttonStyle(UpdateButtonStyle(isPrimary: isPrimary))
            .overlay(ring(control, radius: 11).padding(-2))
    }

    @ViewBuilder
    private func ring(_ control: MCPPairingModel.Control, radius: CGFloat) -> some View {
        if model.focus == control {
            RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color.white.opacity(0.9), lineWidth: 2).accessibilityHidden(true)
        }
    }

    private func note(_ text: String, ink: Color = SettingsTheme.inkSecondary) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(ink)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
