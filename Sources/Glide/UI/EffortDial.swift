import AppKit
import GlideCore
import SwiftUI

/// Native SwiftUI popover content for picking a model's reasoning effort across its supported stops (1–7).
///
/// Supports click and continuous drag with live label preview, committing once on release, plus keyboard
/// arrow/Home/End navigation, VoiceOver adjustable actions, and Reduce Motion fallback.
struct EffortDial: View {
    let options: [String]
    let selected: String
    let onCommit: (String) -> Void

    static let preferredWidth: CGFloat = 304
    static let trackHeight: CGFloat = 28
    static let knobDiameter: CGFloat = 34
    static let sliderHeight: CGFloat = 38

    /// Value-type state machine backing drag preview, release-only commit, and keyboard/VoiceOver stepping.
    struct InteractionModel: Equatable {
        private(set) var committedIndex: Int
        private(set) var previewIndex: Int
        private(set) var dragPosition: CGFloat?
        private(set) var isDragging = false

        init(options: [String], selected: String) {
            let initial = EffortDial.resolvedIndex(selected: selected, in: options)
            self.committedIndex = initial
            self.previewIndex = initial
        }

        mutating func syncExternal(options: [String], selected: String) {
            guard !isDragging else { return }
            let resolved = EffortDial.resolvedIndex(selected: selected, in: options)
            committedIndex = resolved
            previewIndex = resolved
        }

        mutating func updateDrag(x: CGFloat, trackWidth: CGFloat, options: [String]) {
            isDragging = true
            let pos = EffortDial.normalizedPosition(
                forDragX: x,
                trackWidth: trackWidth,
                knobDiameter: EffortDial.knobDiameter
            )
            dragPosition = options.count <= 1 ? 0.5 : pos
            previewIndex = EffortDial.nearestIndex(forNormalizedPosition: pos, count: options.count)
        }

        mutating func endDrag(
            x: CGFloat,
            trackWidth: CGFloat,
            options: [String],
            originalSelected: String
        ) -> String? {
            let pos = EffortDial.normalizedPosition(
                forDragX: x,
                trackWidth: trackWidth,
                knobDiameter: EffortDial.knobDiameter
            )
            let target = EffortDial.nearestIndex(forNormalizedPosition: pos, count: options.count)
            isDragging = false
            dragPosition = nil
            previewIndex = target
            return commitTarget(target, options: options, originalSelected: originalSelected)
        }

        mutating func step(delta: Int, options: [String], originalSelected: String) -> String? {
            let target = EffortDial.stepIndex(from: previewIndex, delta: delta, count: options.count)
            return jump(to: target, options: options, originalSelected: originalSelected)
        }

        mutating func jump(to index: Int, options: [String], originalSelected: String) -> String? {
            guard !options.isEmpty else { return nil }
            let target = EffortDial.clampedIndex(index, count: options.count)
            dragPosition = nil
            previewIndex = target
            return commitTarget(target, options: options, originalSelected: originalSelected)
        }

        private mutating func commitTarget(
            _ target: Int,
            options: [String],
            originalSelected: String
        ) -> String? {
            guard options.indices.contains(target) else { return nil }
            let chosen = options[target]
            guard target != committedIndex || chosen != originalSelected else { return nil }
            committedIndex = target
            return chosen
        }
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var session: InteractionModel
    @State private var isHoveringSlider = false
    @State private var peakBurstDate: Date?
    @FocusState private var isSliderFocused: Bool
    @ObservedObject private var l10n = AppLocalization.shared

    init(options: [String], selected: String, onCommit: @escaping (String) -> Void) {
        self.options = options
        self.selected = selected
        self.onCommit = onCommit
        _session = State(initialValue: InteractionModel(options: options, selected: selected))
    }

    // MARK: - Pure Geometry & Clamping

    static func clampedIndex(_ index: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(count - 1, max(0, index))
    }

    static func resolvedIndex(selected: String, in options: [String]) -> Int {
        guard !options.isEmpty else { return 0 }
        if let exact = options.firstIndex(of: selected) {
            return exact
        }
        let needle = selected.trimmingCharacters(in: .whitespacesAndNewlines)
        if let folded = options.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(needle) == .orderedSame
        }) {
            return folded
        }
        return 0
    }

    static func normalizedPosition(forIndex index: Int, count: Int) -> CGFloat {
        guard count > 1 else { return 0.5 }
        let clamped = clampedIndex(index, count: count)
        return CGFloat(clamped) / CGFloat(count - 1)
    }

    static func nearestIndex(forNormalizedPosition position: CGFloat, count: Int) -> Int {
        guard count > 1 else { return 0 }
        let safe = position.isFinite ? min(1, max(0, position)) : 0
        let raw = Int((safe * CGFloat(count - 1)).rounded())
        return clampedIndex(raw, count: count)
    }

    static func normalizedPosition(
        forDragX x: CGFloat,
        trackWidth: CGFloat,
        knobDiameter: CGFloat = knobDiameter
    ) -> CGFloat {
        let span = trackWidth - knobDiameter
        guard span > 0, x.isFinite else { return 0 }
        return min(1, max(0, (x - knobDiameter / 2) / span))
    }

    static func knobCenterX(
        forNormalizedPosition position: CGFloat,
        trackWidth: CGFloat,
        knobDiameter: CGFloat = knobDiameter
    ) -> CGFloat {
        let safe = position.isFinite ? min(1, max(0, position)) : 0
        let minX = knobDiameter / 2
        let span = max(0, trackWidth - knobDiameter)
        return minX + safe * span
    }

    static func tickPositions(
        count: Int,
        trackWidth: CGFloat,
        knobDiameter: CGFloat = knobDiameter
    ) -> [CGFloat] {
        guard count > 0 else { return [] }
        return (0..<count).map { idx in
            let pos = normalizedPosition(forIndex: idx, count: count)
            return knobCenterX(forNormalizedPosition: pos, trackWidth: trackWidth, knobDiameter: knobDiameter)
        }
    }

    static func stepIndex(from index: Int, delta: Int, count: Int) -> Int {
        clampedIndex(index + delta, count: count)
    }

    static func isIntenseOption(_ option: String, index: Int, count: Int) -> Bool {
        let key = option.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if key == "ultra" || key == "persistent" { return true }
        return count >= 5 && index == count - 1
    }

    static func accessibilityValue(for option: String) -> String {
        let label = ReasoningEffortLevel.label(option)
        let detail = ReasoningEffortLevel.detail(option)
        return detail == label ? label : "\(label) — \(detail)"
    }

    // MARK: - Body

    private var activeIndex: Int {
        Self.clampedIndex(session.previewIndex, count: options.count)
    }

    private var activeOption: String {
        guard options.indices.contains(activeIndex) else { return "" }
        return options[activeIndex]
    }

    private var effectivePosition: CGFloat {
        if let dragPosition = session.dragPosition {
            return options.count <= 1 ? 0.5 : min(1, max(0, dragPosition))
        }
        return Self.normalizedPosition(forIndex: activeIndex, count: options.count)
    }

    private var isIntense: Bool {
        Self.isIntenseOption(activeOption, index: activeIndex, count: options.count)
    }

    var body: some View {
        let dark = colorScheme == .dark
        VStack(alignment: .leading, spacing: 10) {
            if options.isEmpty {
                Text(l10n.tr("effort.dial.none_available"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                headerRow(dark: dark)
                sliderControl(dark: dark)
                footerRow(dark: dark)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(width: Self.preferredWidth)
        .onChange(of: selected) { _, newValue in
            session.syncExternal(options: options, selected: newValue)
        }
        .onChange(of: options) { _, newOptions in
            session.syncExternal(options: newOptions, selected: selected)
        }
        .task(id: peakBurstDate) {
            // Its timeline would go on ticking after the burst is over.
            guard peakBurstDate != nil else { return }
            try? await Task.sleep(for: .milliseconds(320))
            if !Task.isCancelled { peakBurstDate = nil }
        }
    }

    // MARK: - Subviews

    @ViewBuilder
    private func headerRow(dark: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: ReasoningEffortLevel.symbol(activeOption))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.uiAccent)
                .frame(width: 15, height: 15)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))

            Text(ReasoningEffortLevel.label(activeOption))
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(isIntense ? AnyShapeStyle(Self.intenseTextGradient(dark: dark)) : AnyShapeStyle(.primary))
                .lineLimit(1)

            Spacer(minLength: 8)

            headerTrailingHint(dark: dark)
        }
        .frame(height: 20)
    }

    @ViewBuilder
    private func headerTrailingHint(dark: Bool) -> some View {
        if isIntense {
            Text(l10n.tr("effort.dial.higher_usage"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Self.intenseTextGradient(dark: dark))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(Color.uiAccent.opacity(dark ? 0.18 : 0.12))
                )
                .transition(.opacity)
        } else if options.count >= 2 && (isHoveringSlider || session.isDragging) {
            Text(l10n.tr("effort.dial.faster_smarter"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .transition(.opacity)
        } else if options.count >= 2 {
            Text(l10n.format("effort.dial.step_of", String(activeIndex + 1), String(options.count)))
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(dark ? SettingsTheme.inkSecondary : Color.secondary)
                .transition(.opacity)
        }
    }

    @ViewBuilder
    private func sliderControl(dark: Bool) -> some View {
        GeometryReader { geo in
            let width = max(Self.knobDiameter + 4, geo.size.width)
            let centerX = Self.knobCenterX(
                forNormalizedPosition: effectivePosition,
                trackWidth: width,
                knobDiameter: Self.knobDiameter
            )
            let fillWidth = max(Self.trackHeight, centerX + Self.knobDiameter / 2)
            let ticks = Self.tickPositions(
                count: options.count,
                trackWidth: width,
                knobDiameter: Self.knobDiameter
            )

            ZStack(alignment: .leading) {
                // Track capsule + ticks + animated fill particles
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(dark ? 0.12 : 0.08))
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.primary.opacity(dark ? 0.14 : 0.08), lineWidth: 0.5)
                        )

                    ForEach(ticks.indices, id: \.self) { idx in
                        let tickX = ticks[idx]
                        let covered = tickX <= fillWidth - 4
                        Circle()
                            .fill(covered ? Color.white.opacity(0.42) : Color.primary.opacity(dark ? 0.28 : 0.22))
                            .frame(width: 5, height: 5)
                            .position(x: tickX, y: Self.trackHeight / 2)
                            .accessibilityHidden(true)
                    }

                    // Active fill with warm orange gradient + soft flowing particle stream
                    Capsule()
                        .fill(Self.fillGradient(isIntense: isIntense))
                        .overlay(
                            EffortTrackSparkles(
                                trackWidth: width,
                                trackHeight: Self.trackHeight,
                                isIntense: isIntense,
                                reduceMotion: reduceMotion
                            )
                            .frame(width: width, height: Self.trackHeight),
                            alignment: .leading
                        )
                        .frame(width: min(width, fillWidth), height: Self.trackHeight)
                        .clipShape(Capsule())
                }
                .frame(width: width, height: Self.trackHeight)

                // Peak ember burst overlay (does not affect hit testing)
                if let burstDate = peakBurstDate, !reduceMotion {
                    EffortPeakBurst(
                        originX: centerX,
                        originY: Self.sliderHeight / 2,
                        startDate: burstDate
                    )
                    .frame(width: width, height: Self.sliderHeight)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }

                // Draggable knob
                Circle()
                    .fill(Color.white)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.black.opacity(dark ? 0.20 : 0.07), lineWidth: 0.5)
                    )
                    .shadow(
                        color: .black.opacity(session.isDragging ? (dark ? 0.42 : 0.22) : (dark ? 0.30 : 0.14)),
                        radius: session.isDragging ? 6 : 3,
                        y: session.isDragging ? 2 : 1
                    )
                    .scaleEffect(session.isDragging && !reduceMotion ? 1.05 : 1.0)
                    .frame(width: Self.knobDiameter, height: Self.knobDiameter)
                    .position(x: centerX, y: Self.sliderHeight / 2)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: session.isDragging)
            }
            .frame(width: width, height: Self.sliderHeight)
            .overlay(
                Capsule()
                    .strokeBorder(Color.uiAccent, lineWidth: 2)
                    .padding(-3)
                    .opacity(isSliderFocused ? 1 : 0)
            )
            .contentShape(Rectangle())
            .onHover { hovering in
                isHoveringSlider = hovering
            }
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        session.updateDrag(x: value.location.x, trackWidth: width, options: options)
                    }
                    .onEnded { value in
                        let committed: String?
                        if reduceMotion {
                            committed = session.endDrag(
                                x: value.location.x,
                                trackWidth: width,
                                options: options,
                                originalSelected: selected
                            )
                        } else {
                            var result: String?
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
                                result = session.endDrag(
                                    x: value.location.x,
                                    trackWidth: width,
                                    options: options,
                                    originalSelected: selected
                                )
                            }
                            committed = result
                        }
                        if let chosen = committed {
                            triggerBurstIfIntense(chosen: chosen, index: activeIndex)
                            onCommit(chosen)
                        }
                    }
            )
        }
        .frame(height: Self.sliderHeight)
        .focusable()
        .focused($isSliderFocused)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { stepBy(-1); return .handled }
        .onKeyPress(.downArrow) { stepBy(-1); return .handled }
        .onKeyPress(.rightArrow) { stepBy(1); return .handled }
        .onKeyPress(.upArrow) { stepBy(1); return .handled }
        .onKeyPress(.home) { jumpTo(0); return .handled }
        .onKeyPress(.end) { jumpTo(options.count - 1); return .handled }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(l10n.tr("effort.dial.a11y_label"))
        .accessibilityValue(Self.accessibilityValue(for: activeOption))
        .accessibilityHint(l10n.tr("effort.dial.a11y_hint"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: stepBy(1)
            case .decrement: stepBy(-1)
            @unknown default: break
            }
        }
    }

    @ViewBuilder
    private func footerRow(dark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if options.count >= 2 {
                HStack {
                    Text(l10n.tr("effort.dial.faster"))
                    Spacer()
                    Text(l10n.tr("effort.dial.smarter"))
                }
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(dark ? SettingsTheme.inkSecondary : Color.secondary)
            }

            Text(ReasoningEffortLevel.detail(activeOption))
                .font(.system(size: 11.5))
                .foregroundStyle(dark ? Color.primary.opacity(0.72) : Color.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 30, alignment: .topLeading)
        }
    }

    // MARK: - Actions

    private func stepBy(_ delta: Int) {
        if let chosen = session.step(delta: delta, options: options, originalSelected: selected) {
            triggerBurstIfIntense(chosen: chosen, index: activeIndex)
            onCommit(chosen)
        }
    }

    private func jumpTo(_ index: Int) {
        if let chosen = session.jump(to: index, options: options, originalSelected: selected) {
            triggerBurstIfIntense(chosen: chosen, index: activeIndex)
            onCommit(chosen)
        }
    }

    private func triggerBurstIfIntense(chosen: String, index: Int) {
        if Self.isIntenseOption(chosen, index: index, count: options.count), !reduceMotion {
            peakBurstDate = Date()
        }
    }

    // MARK: - Palette

    private static func fillGradient(isIntense: Bool) -> LinearGradient {
        if isIntense {
            return LinearGradient(
                colors: [
                    Color.uiDeep,
                    Color.uiAccent,
                    Color.uiSoft,
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
        return LinearGradient(
            colors: [
                Color.uiDeep,
                Color.uiAccent,
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    private static func intenseTextGradient(dark: Bool) -> LinearGradient {
        LinearGradient(
            colors: dark
                ? [Color.uiLight, Color.uiAccent]
                : [Color.uiDeep, Color.uiAccent],
            startPoint: .leading,
            endPoint: .trailing
        )
    }
}

// MARK: - Track Particles

/// Soft leftward-flowing sparkles inside the filled track, pausing on a static varied frame under Reduce Motion.
private struct EffortTrackSparkles: View {
    let trackWidth: CGFloat
    let trackHeight: CGFloat
    let isIntense: Bool
    let reduceMotion: Bool

    private struct Particle {
        let seedX: Double
        let y: Double
        let radius: Double
        let phase: Double
        let twinkle: Double
        let flow: Double
    }

    private var particles: [Particle] {
        let count = max(6, Int((trackWidth / 22).rounded()))
        return (0..<count).map { index in
            let s1 = fract(sin(Double(index + 1) * 12.9898) * 43758.5453)
            let s2 = fract(sin(Double(index + 1) * 78.233) * 24634.6345)
            let s3 = fract(sin(Double(index + 1) * 37.719) * 15973.317)
            return Particle(
                seedX: s1 * Double(max(1, trackWidth)),
                y: 5.0 + s2 * Double(max(4, trackHeight - 10)),
                radius: 0.85 + s3 * 0.85,
                phase: s1 * .pi * 2,
                twinkle: 2.4 + s2 * 4.2,
                flow: 72.0 + s3 * 46.0
            )
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion)) { context in
            let elapsed = reduceMotion ? 0.0 : context.date.timeIntervalSinceReferenceDate
            Canvas { graphics, size in
                let w = max(1.0, Double(size.width))
                let wrap = w + 10.0
                for p in particles {
                    let rawX = p.seedX - elapsed * p.flow
                    let modX = ((rawX.truncatingRemainder(dividingBy: wrap)) + wrap)
                        .truncatingRemainder(dividingBy: wrap) - 5.0
                    let wave = 0.5 + 0.5 * sin(reduceMotion ? p.phase * 3.0 : elapsed * p.twinkle + p.phase)
                    let alpha = (isIntense ? 0.10 : 0.06) + (isIntense ? 0.72 : 0.54) * wave * wave
                    let rect = CGRect(
                        x: modX - p.radius,
                        y: p.y - p.radius,
                        width: p.radius * 2,
                        height: p.radius * 2
                    )
                    graphics.fill(
                        Path(ellipseIn: rect),
                        with: .color(Color.white.opacity(alpha))
                    )
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func fract(_ value: Double) -> Double {
        value - floor(value)
    }
}

/// Short ember ring burst around the knob when settling on the highest effort tier.
private struct EffortPeakBurst: View {
    let originX: CGFloat
    let originY: CGFloat
    let startDate: Date

    private static let palette: [Color] = [
        Color.uiLight,
        Color.uiSoft,
        Color.uiAccent,
    ]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
            let age = max(0, context.date.timeIntervalSince(startDate))
            if age < 0.28 {
                Canvas { graphics, _ in
                    let count = 12
                    let rim = Double(EffortDial.knobDiameter / 2)
                    let progress = age / 0.28
                    let alpha = pow(1.0 - progress, 1.5)
                    for i in 0..<count {
                        let angle = (Double(i) / Double(count)) * .pi * 2.0
                        let speed = 26.0 + Double((i * 7) % 5) * 4.0
                        let distance = rim + speed * progress
                        let px = Double(originX) + cos(angle) * distance
                        let py = Double(originY) + sin(angle) * distance - progress * 4.0
                        let diameter = 4.0 * (1.0 - progress * 0.35)
                        let color = Self.palette[i % Self.palette.count].opacity(alpha)
                        let rect = CGRect(
                            x: px - diameter / 2,
                            y: py - diameter / 2,
                            width: diameter,
                            height: diameter
                        )
                        graphics.fill(Path(ellipseIn: rect), with: .color(color))
                    }
                }
            }
        }
    }
}
