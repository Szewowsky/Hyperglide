import AppKit
import SwiftUI

/// Preferred side of the anchor for an in-window tooltip.
enum InWindowHintEdge: Equatable {
    case top
    case bottom
}

/// Pure placement math for in-window tooltips: never covers the anchor when another side fits,
/// flips to the opposite edge when clipped, falls back to horizontal placement in short bars,
/// and always stays inside the window bounds.
enum InWindowHintPlacement {
    static let defaultGap: CGFloat = 6
    static let defaultMargin: CGFloat = 6
    static let defaultMaxWidth: CGFloat = 260

    static func maxTipWidth(for bounds: CGSize, margin: CGFloat = defaultMargin, cap: CGFloat = defaultMaxWidth) -> CGFloat {
        max(0, min(cap, bounds.width - 2 * margin))
    }

    static func rect(
        anchor: CGRect,
        tipSize: CGSize,
        bounds: CGSize,
        preferredEdge: InWindowHintEdge = .top,
        gap: CGFloat = defaultGap,
        margin: CGFloat = defaultMargin
    ) -> CGRect? {
        let usableWidth = bounds.width - 2 * margin
        let usableHeight = bounds.height - 2 * margin
        guard usableWidth >= tipSize.width, usableHeight >= tipSize.height else { return nil }
        let width = tipSize.width
        let height = tipSize.height

        let topY = anchor.minY - gap - height
        let bottomY = anchor.maxY + gap
        let fitsTop = topY >= margin && (topY + height) <= (bounds.height - margin)
        let fitsBottom = bottomY >= margin && (bottomY + height) <= (bounds.height - margin)

        let leadingX = anchor.minX - gap - width
        let trailingX = anchor.maxX + gap
        let fitsLeading = leadingX >= margin && (leadingX + width) <= (bounds.width - margin)
        let fitsTrailing = trailingX >= margin && (trailingX + width) <= (bounds.width - margin)

        let maxX = max(margin, bounds.width - margin - width)
        let maxY = max(margin, bounds.height - margin - height)
        let centeredX = clamp(anchor.midX - width / 2, min: margin, max: maxX)
        let centeredY = clamp(anchor.midY - height / 2, min: margin, max: maxY)

        if preferredEdge == .top && fitsTop {
            return CGRect(x: centeredX, y: topY, width: width, height: height)
        }
        if preferredEdge == .bottom && fitsBottom {
            return CGRect(x: centeredX, y: bottomY, width: width, height: height)
        }
        if fitsBottom {
            return CGRect(x: centeredX, y: bottomY, width: width, height: height)
        }
        if fitsTop {
            return CGRect(x: centeredX, y: topY, width: width, height: height)
        }
        // Only fall back to horizontal placement when the tooltip fits completely beside the control.
        let spaceLeft = anchor.minX - margin
        let spaceRight = (bounds.width - margin) - anchor.maxX
        if spaceLeft >= spaceRight {
            if fitsLeading { return CGRect(x: leadingX, y: centeredY, width: width, height: height) }
            if fitsTrailing { return CGRect(x: trailingX, y: centeredY, width: width, height: height) }
        } else {
            if fitsTrailing { return CGRect(x: trailingX, y: centeredY, width: width, height: height) }
            if fitsLeading { return CGRect(x: leadingX, y: centeredY, width: width, height: height) }
        }
        // Never show a tooltip that would clip or cover the control.
        return nil
    }

    private static func clamp(_ value: CGFloat, min low: CGFloat, max high: CGFloat) -> CGFloat {
        Swift.min(Swift.max(value, low), high)
    }
}

/// Manages a single tooltip drawn strictly inside its owning window, replacing system `.help()` windows
/// that can leak onto recordings when the owning window asks macOS to be hidden.
@MainActor
final class InWindowHintHost: ObservableObject {
    nonisolated static let coordinateSpaceName = "inWindowHintSpace"
    static let defaultDelay: TimeInterval = 0.45

    nonisolated static let defaultDelayValue: TimeInterval = 0.45

    struct ActiveHint: Equatable {
        let id: AnyHashable
        let text: String
        let anchor: CGRect
        let preferredEdge: InWindowHintEdge
    }

    let delay: TimeInterval
    @Published private(set) var active: ActiveHint?
    @Published var windowSize: CGSize = .zero

    private var pendingID: AnyHashable?
    private var delayTask: Task<Void, Never>?
    nonisolated(unsafe) private var dismissMonitor: Any?

    init(delay: TimeInterval = InWindowHintHost.defaultDelayValue) {
        self.delay = delay
    }

    deinit {
        if let dismissMonitor {
            NSEvent.removeMonitor(dismissMonitor)
        }
    }

    func hoverChanged(id: AnyHashable, text: String, anchor: CGRect, edge: InWindowHintEdge, inside: Bool) {
        guard inside else {
            if pendingID == id {
                delayTask?.cancel()
                delayTask = nil
                pendingID = nil
            }
            if active?.id == id {
                active = nil
            }
            updateMonitor()
            return
        }
        guard !text.isEmpty, !anchor.isEmpty else {
            hoverChanged(id: id, text: text, anchor: anchor, edge: edge, inside: false)
            return
        }
        if active?.id == id {
            let updated = ActiveHint(id: id, text: text, anchor: anchor, preferredEdge: edge)
            if active != updated { active = updated }
            return
        }
        if pendingID == id, delayTask != nil { return }
        delayTask?.cancel()
        delayTask = nil
        pendingID = id
        if delay <= 0 {
            pendingID = nil
            active = ActiveHint(id: id, text: text, anchor: anchor, preferredEdge: edge)
            updateMonitor()
            return
        }
        updateMonitor()
        let wait = delay
        delayTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(wait))
            } catch {
                return
            }
            guard let self, self.pendingID == id else { return }
            self.delayTask = nil
            self.pendingID = nil
            self.active = ActiveHint(id: id, text: text, anchor: anchor, preferredEdge: edge)
            self.updateMonitor()
        }
    }

    func updateAnchor(id: AnyHashable, text: String, anchor: CGRect, edge: InWindowHintEdge) {
        guard active?.id == id else { return }
        guard !text.isEmpty, !anchor.isEmpty else {
            dismiss()
            return
        }
        let next = ActiveHint(id: id, text: text, anchor: anchor, preferredEdge: edge)
        if active != next { active = next }
    }

    func dismiss() {
        delayTask?.cancel()
        delayTask = nil
        pendingID = nil
        if active != nil { active = nil }
        updateMonitor()
    }

    func showNow(id: AnyHashable, text: String, anchor: CGRect, edge: InWindowHintEdge = .top) {
        guard !text.isEmpty, !anchor.isEmpty else {
            dismiss()
            return
        }
        delayTask?.cancel()
        delayTask = nil
        pendingID = nil
        active = ActiveHint(id: id, text: text, anchor: anchor, preferredEdge: edge)
        updateMonitor()
    }

    private func updateMonitor() {
        let needed = active != nil || pendingID != nil
        if needed, dismissMonitor == nil {
            let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
            dismissMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                MainActor.assumeIsolated { self?.dismiss() }
                return event
            }
        } else if !needed, let monitor = dismissMonitor {
            NSEvent.removeMonitor(monitor)
            dismissMonitor = nil
        }
    }
}

private struct InWindowHintHostKey: EnvironmentKey {
    static let defaultValue: InWindowHintHost? = nil
}

private struct InWindowHintPointerKey: EnvironmentKey {
    static let defaultValue: CommandBarPointer? = nil
}

private struct InWindowHintEnabledKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var inWindowHintHost: InWindowHintHost? {
        get { self[InWindowHintHostKey.self] }
        set { self[InWindowHintHostKey.self] = newValue }
    }

    var inWindowHintPointer: CommandBarPointer? {
        get { self[InWindowHintPointerKey.self] }
        set { self[InWindowHintPointerKey.self] = newValue }
    }

    var inWindowHintEnabled: Bool {
        get { self[InWindowHintEnabledKey.self] }
        set { self[InWindowHintEnabledKey.self] = newValue }
    }
}

extension View {
    /// Installs an in-window tooltip host and overlay on a hidden-surface window root.
    func inWindowHintHost(host: InWindowHintHost? = nil, pointer: CommandBarPointer? = nil) -> some View {
        modifier(InWindowHintHostModifier(providedHost: host, pointer: pointer))
    }

    /// Shows a small tooltip drawn inside the same window after hovering briefly.
    /// Does not alter layout or VoiceOver properties; keep explicit `.accessibilityLabel` / `.accessibilityHint`.
    func inWindowHint(_ text: String, edge: InWindowHintEdge = .top) -> some View {
        modifier(InWindowHintTriggerModifier(text: text, edge: edge))
    }

    /// Disables in-window tooltips in a subtree (e.g. the 220×36 resting command bar) while keeping VoiceOver properties.
    func inWindowHintsDisabled(_ disabled: Bool = true) -> some View {
        environment(\.inWindowHintEnabled, !disabled)
    }
}

private struct InWindowHintHostModifier: ViewModifier {
    let providedHost: InWindowHintHost?
    let pointer: CommandBarPointer?
    @Environment(\.inWindowHintEnabled) private var hintsEnabled
    @StateObject private var ownedHost = InWindowHintHost()

    private var activeHost: InWindowHintHost { providedHost ?? ownedHost }

    func body(content: Content) -> some View {
        let host = activeHost
        content
            .coordinateSpace(name: InWindowHintHost.coordinateSpaceName)
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
                if host.windowSize != size { host.windowSize = size }
            }
            .overlay(alignment: .topLeading) {
                InWindowHintOverlay(host: host)
            }
            .environment(\.inWindowHintHost, host)
            .environment(\.inWindowHintPointer, pointer)
            .onAppear { if !hintsEnabled { host.dismiss() } }
            .onChange(of: hintsEnabled) { _, enabled in
                if !enabled { host.dismiss() }
            }
            .onDisappear { host.dismiss() }
    }
}

private struct InWindowHintTriggerModifier: ViewModifier {
    let text: String
    let edge: InWindowHintEdge

    @Environment(\.inWindowHintHost) private var host
    @Environment(\.inWindowHintPointer) private var pointer
    @Environment(\.inWindowHintEnabled) private var hintsEnabled
    @State private var id = UUID()
    @State private var frame: CGRect = .zero
    @State private var isHovered = false

    func body(content: Content) -> some View {
        Group {
            if let pointer {
                content
                    .background(InWindowHintPointerObserver(
                        pointer: pointer,
                        frame: frame,
                        onChange: { inside in setHover(inside) }
                    ))
            } else {
                content
                    .onHover { inside in setHover(inside) }
            }
        }
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(InWindowHintHost.coordinateSpaceName)) }) { next in
            frame = next
            if hintsEnabled {
                host?.updateAnchor(id: id, text: text, anchor: next, edge: edge)
            }
        }
        .onChange(of: hintsEnabled) { _, enabled in
            if !enabled {
                isHovered = false
                host?.hoverChanged(id: id, text: text, anchor: frame, edge: edge, inside: false)
            }
        }
        .onChange(of: text) { _, next in
            if isHovered, hintsEnabled {
                host?.hoverChanged(id: id, text: next, anchor: frame, edge: edge, inside: !next.isEmpty)
            }
        }
        .onDisappear {
            isHovered = false
            host?.hoverChanged(id: id, text: text, anchor: frame, edge: edge, inside: false)
        }
    }

    private func setHover(_ inside: Bool) {
        guard hintsEnabled else {
            if isHovered {
                isHovered = false
                host?.hoverChanged(id: id, text: text, anchor: frame, edge: edge, inside: false)
            }
            return
        }
        guard inside != isHovered else { return }
        isHovered = inside
        host?.hoverChanged(id: id, text: text, anchor: frame, edge: edge, inside: inside)
    }
}

/// Observes `CommandBarPointer` only inside non-activating command-bar windows where SwiftUI `.onHover`
/// may be missed when the app is inactive.
private struct InWindowHintPointerObserver: View {
    @ObservedObject var pointer: CommandBarPointer
    let frame: CGRect
    let onChange: (Bool) -> Void

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: pointer.location) { _, location in
                let inside = location.map { frame.contains($0) } ?? false
                onChange(inside)
            }
    }
}

private struct InWindowHintOverlay: View {
    @ObservedObject var host: InWindowHintHost
    @Environment(\.inWindowHintEnabled) private var hintsEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var measuredSize: CGSize = .zero

    private static let font = NSFont.systemFont(ofSize: 11, weight: .medium)
    private static let hPad: CGFloat = 8
    private static let vPad: CGFloat = 4

    var body: some View {
        ZStack(alignment: .topLeading) {
            if hintsEnabled, let hint = host.active, !host.windowSize.width.isZero, !host.windowSize.height.isZero {
                let maxWidth = InWindowHintPlacement.maxTipWidth(for: host.windowSize)
                let innerMax = max(0, maxWidth - 2 * Self.hPad)
                let natural = Self.estimateSize(hint.text, maxWidth: .greatestFiniteMagnitude)
                let wraps = natural.width > maxWidth
                let estimate = wraps ? Self.estimateSize(hint.text, maxWidth: maxWidth) : natural
                let tipSize = measuredSize.width > 0 && measuredSize.width <= maxWidth + 1 ? measuredSize : estimate
                if let placement = InWindowHintPlacement.rect(
                    anchor: hint.anchor,
                    tipSize: tipSize,
                    bounds: host.windowSize,
                    preferredEdge: hint.preferredEdge
                ) {
                    Text(hint.text)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(SettingsTheme.ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(width: wraps ? innerMax : nil, alignment: .leading)
                        .fixedSize(horizontal: !wraps, vertical: true)
                        .padding(.horizontal, Self.hPad)
                        .padding(.vertical, Self.vPad)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(SettingsTheme.elevated)
                                .shadow(color: .black.opacity(0.32), radius: 6, y: 2)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6)
                        )
                        .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
                            if measuredSize != size { measuredSize = size }
                        }
                        .offset(x: placement.minX, y: placement.minY)
                        .transition(.opacity)
                        .id(hint.id)
                }
            }
        }
        .frame(width: host.windowSize.width, height: host.windowSize.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: host.active?.id)
        .onChange(of: host.active?.id) { _, _ in
            measuredSize = .zero
        }
    }

    private static func estimateSize(_ text: String, maxWidth: CGFloat) -> CGSize {
        let innerMax = max(24, maxWidth - 2 * hPad)
        let box = (text as NSString).boundingRect(
            with: NSSize(width: innerMax, height: 48),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        return CGSize(
            width: min(maxWidth, ceil(box.width) + 2 * hPad),
            height: ceil(box.height) + 2 * vPad
        )
    }
}
