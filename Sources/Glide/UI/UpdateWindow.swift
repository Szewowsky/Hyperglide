import AppKit
import GlideCore
import SwiftUI

/// Which corner the update window takes, so that it covers neither the bar nor the orb.
enum UpdatePlacement: CaseIterable {
    /// In order of preference: near the menu bar icon first.
    case topRight, bottomRight, topLeft, bottomLeft

    static let edge: CGFloat = 16
    /// Room kept for the tallest state, so a window that grows later stays clear too.
    static let reserve: CGFloat = 400

    func frame(size: CGSize, in visible: CGRect) -> CGRect {
        let isRight = self == .topRight || self == .bottomRight, isTop = self == .topRight || self == .topLeft
        return CGRect(x: isRight ? visible.maxX - Self.edge - size.width : visible.minX + Self.edge,
                      y: isTop ? visible.maxY - Self.edge - size.height : visible.minY + Self.edge,
                      width: size.width, height: size.height)
    }

    /// The bar and the orb with the room they grow into: the bar downward from where it opens, the orb's bubble under it.
    @MainActor
    static func taken(in visible: CGRect, bar: CGRect?, anchor: CommandBarAnchor, orb: CGRect?) -> [CGRect] {
        var taken = [bar ?? .null, anchor.frame(size: CGSize(width: CommandBarSurface.expandedWidth, height: 420), in: visible)]
        if let orb {
            let width = OrbBubbleCard.widest
            taken.append(CGRect(x: orb.midX - width / 2, y: orb.minY - OrbPlacement.bubbleReserve, width: width,
                                height: orb.height + OrbPlacement.bubbleReserve))
        }
        return taken.filter { !$0.isNull }
    }

    static func best(width: CGFloat, in visible: CGRect, avoiding taken: [CGRect]) -> UpdatePlacement {
        func covered(_ corner: UpdatePlacement) -> CGFloat {
            let frame = corner.frame(size: CGSize(width: width, height: reserve), in: visible)
            return taken.reduce(0) { sum, other in
                let shared = frame.intersection(other)
                return shared.isNull ? sum : sum + shared.width * shared.height
            }
        }
        var best = allCases[0]
        for corner in allCases.dropFirst() where covered(corner) < covered(best) { best = corner }
        return best
    }
}

/// The update window: small, in a corner, never in a recording (as the orb asks macOS). It takes the keyboard only when
/// the user opens it or clicks it.
@MainActor
final class UpdateWindowController {
    /// The bar and the orb, with the room they grow into, on the screen the window is about to open on.
    var taken: @MainActor (NSRect) -> [CGRect] = { _ in [] }
    /// Escape and ⌘W.
    var onDismiss: () -> Void = {}
    var reduceMotion: @MainActor () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private let model: UpdateModel
    private let surface: OrbSurface
    private let offscreen: Bool
    private var corner = UpdatePlacement.topRight
    private var visible = CGRect.zero
    private var height: CGFloat = 200
    private(set) var hasKeyboardFromUser = false

    var isOpen: Bool { surface.isShown }
    var panelForTesting: OrbPanel { surface.panel }

    init(model: UpdateModel, offscreen: Bool = false) {
        self.model = model
        self.offscreen = offscreen
        let host = OrbHostingView(rootView: UpdateWindowView(model: model).followsLook())
        host.sizingOptions = []
        surface = OrbSurface(content: host, size: CGSize(width: UpdateWindowView.width, height: 200), offscreen: offscreen, hasShadow: true)
        let panel = surface.panel
        // Below the bar and the orb, should they ever come to the same place.
        panel.level = .floating
        panel.setAccessibilitySubrole(.dialog)
        panel.onEvent = { [weak self] event in self?.handle(event) ?? false }
        model.onHeight = { [weak self] height in self?.fit(height) }
    }

    /// - Parameter byUser: opened from the menu or Settings. Then it takes the keyboard, and shows over full-screen apps.
    func open(byUser: Bool) {
        let panel = surface.panel
        if !isOpen {
            let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
            visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            corner = .best(width: UpdateWindowView.width, in: visible, avoiding: taken(visible))
        }
        hasKeyboardFromUser = byUser || (isOpen && hasKeyboardFromUser)
        panel.collectionBehavior = byUser ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.canJoinAllSpaces]
        updateTitle()
        panel.contentView?.layoutSubtreeIfNeeded()
        place()
        surface.show(fade: reduceMotion() ? 0 : 0.18)
        panel.takesKeyboard = true
        if byUser, !offscreen { panel.makeKeyAndOrderFront(nil) }
    }

    func close() {
        hasKeyboardFromUser = false
        surface.hide(fade: reduceMotion() ? 0 : 0.12)
    }

    /// After a click in a window that opened by itself, typing goes on in the user's app.
    func giveBackKeyboard() {
        guard isOpen, !hasKeyboardFromUser, !offscreen, surface.panel.isKeyWindow else { return }
        surface.panel.orderOut(nil)
        surface.panel.orderFrontRegardless()
    }

    /// VoiceOver names the window after what it says now.
    func updateTitle() { surface.panel.setAccessibilityTitle(model.state.title) }

    private func fit(_ height: CGFloat) {
        guard height > 0, height != self.height else { return }
        self.height = height
        place()
    }

    private func place() {
        guard !visible.isEmpty else { return }
        surface.setFrame(corner.frame(size: CGSize(width: UpdateWindowView.width, height: ceil(height)), in: visible))
        surface.panel.invalidateShadow()
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch (event.keyCode, flags) {
        case (53, []): onDismiss()
        case (_, .command) where event.charactersIgnoringModifiers?.lowercased() == "w": onDismiss()
        case (36, []), (76, []):
            // With Tab on another control, Return must not restart the app.
            guard !model.isFocusElsewhere else { return false }
            if !event.isARepeat { model.primaryAction?() }
        default: return false
        }
        return true
    }
}

// MARK: - View

struct UpdateWindowView: View {
    static let width: CGFloat = 356
    private static let inset: CGFloat = 18

    private enum Control: Hashable { case close, link, secondary, primary }

    @ObservedObject var model: UpdateModel
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.look) private var look
    @FocusState private var focus: Control?

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 18, style: .continuous) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let update = model.state.manifest {
                if case let .failed(_, failure) = model.state {
                    text(failure.message)
                    // The release page holds the file that was refused.
                    if model.showsBrowser { changesLink }
                } else {
                    notes(update)
                }
                footer
            }
        }
        .padding(Self.inset)
        .frame(width: Self.width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(OrbSurfaceFill(shape: shape))
        .clipShape(shape)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { model.onHeight($0) }
        .frame(maxHeight: .infinity, alignment: .top)
        .inWindowHintHost()
        .environment(\.colorScheme, .dark)
        .onChange(of: focus) { model.isFocusElsewhere = focus != nil && focus != .primary }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.state.title)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            OrbView(style: look, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.state.title)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                Text("Hyperglide \(model.state.manifest?.displayVersion ?? "")")
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            if !isInstalling { UpdateCloseButton(title: l10n.tr(isRefused ? "update.button.close" : "update.button.later"), action: model.onLater).focused($focus, equals: .close) }
        }
        // The X lines up with the corner, not with the text.
        .padding(.trailing, -6)
    }

    private func notes(_ update: UpdateManifest) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(l10n.tr("update.notes.title"))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(update.shownNotes.enumerated()), id: \.offset) { _, note in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle().fill(Color.uiAccent).frame(width: 4, height: 4).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 2.5 }
                        .accessibilityHidden(true)
                    // The manifest allows long points; the link has the rest, and VoiceOver reads all of it.
                    text(note).lineLimit(2)
                }
            }
            if model.showsBrowser { changesLink.padding(.top, 1) }
        }
    }

    private var changesLink: some View {
        Button(action: model.onChanges) {
            HStack(spacing: 4) {
                Text(l10n.tr("update.notes.all"))
                Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold))
            }
        }
        .buttonStyle(UpdateLinkStyle())
        .focused($focus, equals: .link)
        .accessibilityHint(l10n.tr("update.notes.all.hint"))
        .accessibilityAddTraits(.isLink)
    }

    private func text(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12.5))
            .foregroundStyle(Color.white.opacity(0.82))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var isRefused: Bool { if case .failed(_, .package) = model.state { true } else { false } }
    private var isInstalling: Bool { if case .installing = model.state { true } else { false } }

    // MARK: Footer

    @ViewBuilder
    private var footer: some View {
        switch model.state {
        case .none: EmptyView()
        case .available:
            buttons {
                Button(l10n.tr("update.button.later"), action: model.onLater).buttonStyle(UpdateButtonStyle()).focused($focus, equals: .secondary)
                Button(l10n.tr("update.button.download"), action: model.onDownload).buttonStyle(UpdateButtonStyle(isPrimary: true)).focused($focus, equals: .primary)
            }
        case let .downloading(_, progress): downloading(progress)
        case .ready: ready
        case .installing:
            // Nothing here moves: the last second before the restart keeps the main thread busy.
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "arrow.clockwise").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Color.uiSoft)
                    .accessibilityHidden(true)
                text(l10n.tr("update.installing.detail"))
            }
            .frame(minHeight: UpdateButtonStyle.height)
        case let .failed(_, failure):
            buttons {
                if !model.showsBrowser {
                    Button(l10n.tr("update.button.close"), action: model.onLater).buttonStyle(UpdateButtonStyle()).focused($focus, equals: .secondary)
                } else if failure.canRetry {
                    Button(l10n.tr("update.button.browser"), action: model.onBrowser).buttonStyle(UpdateButtonStyle()).focused($focus, equals: .secondary)
                } else {
                    Button(l10n.tr("update.button.later"), action: model.onLater).buttonStyle(UpdateButtonStyle()).focused($focus, equals: .secondary)
                }
                if failure.canRetry {
                    Button(l10n.tr("update.button.retry"), action: model.onDownload).buttonStyle(UpdateButtonStyle(isPrimary: true)).focused($focus, equals: .primary)
                } else if model.showsBrowser {
                    Button(l10n.tr("update.button.browser"), action: model.onBrowser).buttonStyle(UpdateButtonStyle(isPrimary: true)).focused($focus, equals: .primary)
                }
            }
        }
    }

    private func buttons(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            content()
        }
    }

    private func downloading(_ progress: Double) -> some View {
        let isChecking = progress >= 1
        let label = isChecking ? l10n.tr("update.downloading.moment") : "\(UpdateState.percent(progress))%"
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(SettingsTheme.inkSecondary)
                Capsule().fill(Color.white.opacity(0.1))
                    .overlay(alignment: .leading) {
                        GeometryReader { area in
                            Capsule().fill(Color.uiAccent).frame(width: max(4, area.size.width * min(1, max(0, progress))))
                        }
                    }
                    .frame(height: 4)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(model.state.title)
            .accessibilityValue(label)
            Button(l10n.tr("update.button.cancel"), action: model.onCancel).buttonStyle(UpdateButtonStyle()).focused($focus, equals: .secondary)
        }
    }

    private var ready: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let blocker = model.waitingFor {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "hourglass").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color.uiNotice)
                        .accessibilityHidden(true)
                    text(blocker.message)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    text(l10n.tr("update.ready.detail"))
                    if model.endsConversation { text(l10n.tr("update.ready.conversation")).fontWeight(.semibold) }
                }
            }
            buttons {
                Button(l10n.tr("update.button.later"), action: model.onLater).buttonStyle(UpdateButtonStyle()).focused($focus, equals: .secondary)
                Button(l10n.tr("update.button.restart"), action: model.onRestart).buttonStyle(UpdateButtonStyle(isPrimary: true)).focused($focus, equals: .primary)
                    .disabled(model.waitingFor != nil)
            }
        }
    }
}

private struct UpdateButtonStyle: ButtonStyle {
    static let height: CGFloat = 30
    var isPrimary = false
    @State private var hovered = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        configuration.label
            .font(.system(size: 12.5, weight: isPrimary ? .semibold : .medium))
            .foregroundStyle(isPrimary ? Color.uiOnAccent : SettingsTheme.ink)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 13)
            .frame(height: Self.height)
            .background {
                if isPrimary {
                    shape.fill(Color.uiAccent).overlay(shape.fill(Color.black.opacity(hovered ? 0.12 : 0)))
                } else {
                    shape.fill(Color.white.opacity(configuration.isPressed ? 0.2 : hovered ? 0.14 : 0.08))
                }
            }
            .opacity(!isEnabled ? 0.4 : configuration.isPressed ? 0.85 : 1)
            .contentShape(shape)
            .onHover { hovered = $0 }
    }
}

private struct UpdateLinkStyle: ButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Color.uiSoft)
            .underline(hovered)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

private struct UpdateCloseButton: View {
    let title: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 10.5, weight: .semibold))
        }
        .buttonStyle(CommandBarIconButtonStyle(diameter: 26, hovered: hovered))
        .onHover { hovered = $0 }
        .frame(maxHeight: .infinity, alignment: .top)
        .inWindowHint(title, edge: .bottom)
        .accessibilityLabel(title)
    }
}
