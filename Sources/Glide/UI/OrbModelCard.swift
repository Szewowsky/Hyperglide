import AppKit
import GlideCore
import SwiftUI

/// The card under the orb: the pairs used lately, the reasoning level and the usable models. It changes them only
/// through the bar's callbacks (`CommandPanelModel`), so a pick here is checked, refused and cancelled as in the bar.
struct OrbModelCard: View {
    @ObservedObject var model: CommandPanelModel
    @ObservedObject var recents: RecentModelPairs
    let onClose: () -> Void

    static let width: CGFloat = 312
    /// Room the window leaves around the card for its shadow.
    static let shadowMargin: CGFloat = 44

    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var opened = false
    /// Taken when the card opens: the chips keep their places while it is open.
    @State private var chips: [ModelPair]
    /// Where the arrow keys are; nil until one is used.
    @State private var cursor: Stop?

    init(model: CommandPanelModel, recents: RecentModelPairs, onClose: @escaping () -> Void) {
        self.model = model
        self.recents = recents
        self.onClose = onClose
        // Known before the first frame, so the card opens at its full height.
        let current = ModelPair(modelID: model.modelID, effort: model.effort)
        _chips = State(initialValue: recents.shown(in: model.modelSections, current: current))
    }

    var body: some View {
        let locked = Self.isLocked(model)
        let shownChips = visibleChips
        let substitution = model.substitutionText()
        VStack(alignment: .leading, spacing: 0) {
            if locked || substitution != nil {
                VStack(alignment: .leading, spacing: 4) {
                    if locked {
                        Text(l10n.tr("orb.model.busy"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(CardInk.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let substitution {
                        Text(substitution)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(CardInk.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, Self.inset)
                .padding(.top, 7)
                .padding(.bottom, 9)
                .transition(.opacity)
            }
            VStack(alignment: .leading, spacing: 0) {
                if !shownChips.isEmpty {
                    OrbCardCaption(text: l10n.tr("orb.model.recent"))
                    OrbRecentRow(chips: shownChips, names: Self.chipNames(shownChips, in: model.modelSections),
                                 sections: model.modelSections, current: currentPair, pending: recents.pending?.pair,
                                 cursor: cursor) { recents.pick($0, on: model) }
                    OrbCardLine()
                }
                if showsEffort {
                    OrbEffortSection(model: model, onCommit: setEffort)
                        .disabled(model.checkingModelID != nil)
                        .opacity(model.checkingModelID != nil ? 0.65 : 1)
                        .transition(.opacity)
                    OrbCardLine().transition(.opacity)
                }
                OrbModelList(model: model, cursor: cursor, onSelect: selectModel, onCancel: cancelCheck)
                OrbCardLine()
                OrbAddRow(marked: cursor == .add) { model.onOpenAISetup() }
            }
            .disabled(locked)
            .opacity(locked ? 0.62 : 1)
        }
        .padding(Self.padding)
        .frame(width: Self.width)
        .clipShape(OrbCardMaterial.shape)
        .background(OrbCardMaterial().shadow(color: .black.opacity(0.4), radius: 18, y: 10))
        .overlay(OrbCardMaterial.shape.strokeBorder(.white.opacity(0.15), lineWidth: 0.75).allowsHitTesting(false))
        .environment(\.colorScheme, .dark)
        .scaleEffect(opened || reduceMotion ? 1 : 0.965, anchor: .top)
        .opacity(opened ? 1 : 0)
        .animation(OrbCardMotion.settle(reduceMotion), value: model.effortOptions.count > 1)
        .animation(OrbCardMotion.settle(reduceMotion), value: shownChips)
        .animation(OrbCardMotion.fade, value: model.checkingModelID)
        .animation(OrbCardMotion.fade, value: locked)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { stepEffort(-1) }
        .onKeyPress(.rightArrow) { stepEffort(1) }
        .onKeyPress(.upArrow) { moveCursor(-1) }
        .onKeyPress(.downArrow) { moveCursor(1) }
        .onKeyPress(keys: [.tab]) { moveCursor($0.modifiers.contains(.shift) ? -1 : 1) }
        .onKeyPress(.return) { activateCursor() }
        .onKeyPress(.space) { activateCursor() }
        .onKeyPress(.escape) { onClose(); return .handled }
        .onExitCommand(perform: onClose)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.tr("orb.model.a11y"))
        .accessibilityAction(.escape, onClose)
        .onAppear(perform: open)
    }

    static let padding: CGFloat = 7
    /// From the card's padding to its text.
    static let inset: CGFloat = 9

    private var showsEffort: Bool { model.effortOptions.count > 1 }
    private var currentPair: ModelPair { ModelPair(modelID: model.modelID, effort: model.effort) }

    /// One chip that is already in use offers nothing.
    private var visibleChips: [ModelPair] {
        let usable = Set(model.modelSections.flatMap { $0.choices.map(\.id) })
        let left = chips.filter { usable.contains($0.modelID) }
        return left.count > 1 || left.contains { $0 != currentPair } ? left : []
    }

    private func open() {
        // Still on it when the card opens: that is the way back after a change.
        recents.note(model: model.modelID, effort: model.effort)
        focused = true
        withAnimation(reduceMotion ? OrbCardMotion.fade : .spring(response: 0.3, dampingFraction: 0.76)) { opened = true }
    }

    // MARK: - Choices

    /// A running task or a clip: the bar takes its pills away then, and a pick would only be refused.
    static func isLocked(_ model: CommandPanelModel) -> Bool { model.phase.isBusy || model.clipStatus != nil }

    private func selectModel(_ id: String) {
        guard id != model.modelID || model.checkingModelID != nil else { return }
        recents.dropPending()
        model.onSelectModel(id)
    }

    private func cancelCheck() {
        recents.dropPending()
        model.onCancelModelSelection()
    }

    private func setEffort(_ level: String) {
        recents.dropPending()
        model.onSelectEffort(level)
    }

    // MARK: - Keyboard

    enum Stop: Hashable {
        case recent(Int), model(String), setup(String), add
    }

    static func stops(chips: Int, sections: [ModelMenuSection]) -> [Stop] {
        (0..<chips).map(Stop.recent)
            + sections.flatMap { $0.choices.isEmpty ? [.setup($0.id)] : $0.choices.map { .model($0.id) } }
            + [.add]
    }

    static func stop(from current: Stop?, delta: Int, in stops: [Stop]) -> Stop? {
        guard !stops.isEmpty else { return nil }
        guard let current, let index = stops.firstIndex(of: current) else { return delta > 0 ? stops.first : stops.last }
        return stops[(index + delta + stops.count) % stops.count]
    }

    private func moveCursor(_ delta: Int) -> KeyPress.Result {
        guard !Self.isLocked(model) else { return .handled }
        cursor = Self.stop(from: cursor, delta: delta, in: Self.stops(chips: visibleChips.count, sections: model.modelSections))
        return .handled
    }

    private func stepEffort(_ delta: Int) -> KeyPress.Result {
        guard showsEffort, !Self.isLocked(model), model.checkingModelID == nil else { return .handled }
        let options = model.effortOptions
        let index = EffortDial.resolvedIndex(selected: model.effort, in: options)
        let next = EffortDial.stepIndex(from: index, delta: delta, count: options.count)
        if next != index { setEffort(options[next]) }
        return .handled
    }

    private func activateCursor() -> KeyPress.Result {
        guard let cursor, !Self.isLocked(model) else { return .ignored }
        switch cursor {
        case .recent(let index):
            let chips = visibleChips
            if chips.indices.contains(index) { recents.pick(chips[index], on: model) }
        case .model(let id):
            if id == model.checkingModelID { cancelCheck() } else { selectModel(id) }
        case .setup(let id): model.onOpenAISetupTarget(.provider(id))
        case .add: model.onOpenAISetup()
        }
        return .handled
    }

    // MARK: - Names

    /// "Wysoki", "High"; a level the card has no word for keeps the bar's label.
    static func levelName(_ level: String) -> String {
        let key = "orb.model.level.\(level)"
        let text = L10n.tr(key)
        return text == key ? ReasoningEffortLevel.label(level) : text
    }

    static func levelDetail(_ level: String) -> String {
        let key = "orb.model.detail.\(level)"
        let text = L10n.tr(key)
        return text == key ? "" : text
    }

    /// "GPT-6.3 Astra" → "Astra", "Sonnet 5.5" → "Sonnet"; other names stay whole.
    static func shortName(_ name: String) -> String {
        let words = name.split(separator: " ").map(String.init)
        func isVersion(_ word: String) -> Bool { word.allSatisfy { $0.isNumber || $0 == "." } }
        let kept = words.filter { !isVersion($0) && !$0.hasPrefix("GPT-") }
        return kept.isEmpty || kept.count == words.count ? name : kept.joined(separator: " ")
    }

    /// The bar's name, not yet cut at its end: the card cuts long ones in the middle.
    private static func fullName(_ id: String) -> String {
        let name = CommandBarComposer.modelLabel(for: id)
        return name.hasSuffix("…") ? ModelChoice.apiModel(for: id).split(separator: "/").last.map(String.init) ?? name : name
    }

    /// The chips' names: short where no other usable model would read the same.
    static func chipNames(_ chips: [ModelPair], in sections: [ModelMenuSection]) -> [String: String] {
        let ids = Set(sections.flatMap { $0.choices.map(\.id) })
        let sharing = Dictionary(grouping: ids) { shortName(fullName($0)) }
        return Dictionary(chips.map { chip in
            let full = fullName(chip.modelID), short = shortName(full)
            return (chip.modelID, (sharing[short]?.count ?? 0) > 1 ? full : short)
        }, uniquingKeysWith: { first, _ in first })
    }
}

// MARK: - Shared look

private enum CardInk {
    static let primary = Color(red: 0.945, green: 0.953, blue: 0.969)
    static let secondary = Color(red: 0.655, green: 0.678, blue: 0.729)
    static let tertiary = Color(red: 0.655, green: 0.678, blue: 0.729).opacity(0.72)
}

private enum OrbCardMotion {
    static let fade = Animation.easeOut(duration: 0.14)
    static func settle(_ reduceMotion: Bool) -> Animation { reduceMotion ? fade : .spring(response: 0.32, dampingFraction: 0.8) }
}

private struct OrbCardMaterial: View {
    static let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
    var body: some View {
        Self.shape.fill(Color(red: 0.059, green: 0.063, blue: 0.075))
            .overlay(Self.shape.fill(Color.uiAccent.opacity(0.05)))
    }
}

private struct OrbCardLine: View {
    var body: some View {
        Rectangle().fill(.white.opacity(0.08)).frame(height: 1)
            .padding(.horizontal, OrbModelCard.inset).padding(.vertical, 6)
            .accessibilityHidden(true)
    }
}

private struct OrbCardCaption: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(CardInk.tertiary)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, OrbModelCard.inset)
            .frame(height: OrbModelList.captionHeight)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The filled plate behind what is chosen. It glides to a new place; with Reduce Motion it fades there.
private struct OrbCardPlate: View {
    let offset: CGSize
    let size: CGSize
    var radius: CGFloat = 9
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(Color.uiAccent.opacity(0.2))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(.white.opacity(0.06)))
            .frame(width: size.width, height: size.height)
            .offset(offset)
            .id(reduceMotion ? [offset.width, offset.height] : [])
            .transition(.opacity)
            .accessibilityHidden(true)
    }
}

private struct OrbCardPress: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle()) // The whole chip or row, not only its text.
            .opacity(configuration.isPressed ? 0.7 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.975 : 1)
            .animation(configuration.isPressed ? .easeOut(duration: 0.08) : OrbCardMotion.settle(reduceMotion),
                       value: configuration.isPressed)
    }
}

/// Hover fill and the keyboard's ring, the same on every part of the card.
private struct OrbCardSurface: ViewModifier {
    let marked: Bool
    var radius: CGFloat = 9
    @State private var hovered = false
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(shape.fill(.white.opacity(hovered && isEnabled ? 0.07 : 0)))
            .overlay(shape.strokeBorder(Color.uiAccent, lineWidth: 1.5).opacity(marked ? 1 : 0))
            .contentShape(shape)
            .onHover { hovered = $0 }
            .animation(.easeOut(duration: 0.1), value: hovered)
            .animation(.easeOut(duration: 0.1), value: marked)
    }
}

// MARK: - Recent

private struct OrbRecentRow: View {
    let chips: [ModelPair]
    let names: [String: String]
    let sections: [ModelMenuSection]
    let current: ModelPair
    let pending: ModelPair?
    let cursor: OrbModelCard.Stop?
    let onPick: (ModelPair) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let gap: CGFloat = 5
    private static let height: CGFloat = 44

    var body: some View {
        let count = CGFloat(chips.count)
        // Two chips don't stretch across the card.
        let width = (OrbModelCard.width - 2 * OrbModelCard.padding - 2 * Self.gap) / 3
        let wide = chips.count == 2 ? width * 1.5 + Self.gap / 2 : width
        HStack(spacing: Self.gap) {
            ForEach(Array(chips.enumerated()), id: \.element) { index, chip in
                Button { onPick(chip) } label: { label(chip) }
                    .buttonStyle(OrbCardPress())
                    .frame(width: wide, height: Self.height)
                    .modifier(OrbCardSurface(marked: cursor == .recent(index), radius: 10))
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.045)))
                    .accessibilityLabel(CommandBarComposer.modelLabel(for: chip.modelID))
                    .accessibilityValue(pending == chip ? L10n.tr("orb.model.checking") : second(chip))
                    .accessibilityAddTraits(chip == current ? .isSelected : [])
            }
        }
        .background(alignment: .topLeading) {
            if let index = chips.firstIndex(of: current) {
                OrbCardPlate(offset: CGSize(width: CGFloat(index) * (wide + Self.gap), height: 0),
                             size: CGSize(width: wide, height: Self.height), radius: 10)
            }
        }
        .frame(width: wide * count + Self.gap * (count - 1), alignment: .leading)
        .animation(OrbCardMotion.settle(reduceMotion), value: current)
        .padding(.bottom, 2)
    }

    private func second(_ chip: ModelPair) -> String {
        guard chip.effort.isEmpty else { return OrbModelCard.levelName(chip.effort) }
        return sections.first { $0.choices.contains { $0.id == chip.modelID } }?.title ?? ""
    }

    private func label(_ chip: ModelPair) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(names[chip.modelID] ?? chip.modelID)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(CardInk.primary)
                .truncationMode(.middle)
                .padding(.trailing, pending == chip ? 14 : 0)
            Text(second(chip))
                .font(.system(size: 11.5))
                .foregroundStyle(chip == current ? CardInk.primary.opacity(0.8) : CardInk.secondary)
                .truncationMode(.tail)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.84)
        .padding(.leading, OrbModelCard.inset)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .overlay(alignment: .topTrailing) {
            if pending == chip { ProgressView().controlSize(.mini).padding(7).transition(.opacity) }
        }
        .animation(OrbCardMotion.fade, value: pending)
    }
}

// MARK: - Effort

/// The level's name, one sentence and a slider. Dragging and stepping are `EffortDial`'s; the drawing is quieter and
/// stands still at rest.
private struct OrbEffortSection: View {
    @ObservedObject var model: CommandPanelModel
    let onCommit: (String) -> Void

    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var session: EffortDial.InteractionModel

    private static let trackHeight: CGFloat = 32
    private static let knob: CGFloat = 26

    init(model: CommandPanelModel, onCommit: @escaping (String) -> Void) {
        self.model = model
        self.onCommit = onCommit
        _session = State(initialValue: .init(options: model.effortOptions, selected: model.effort))
    }

    private var options: [String] { model.effortOptions }
    private var index: Int { EffortDial.clampedIndex(session.previewIndex, count: options.count) }
    private var level: String { options.indices.contains(index) ? options[index] : "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                swapping(Text(OrbModelCard.levelName(level)).font(.system(size: 15, weight: .semibold)).foregroundStyle(CardInk.primary))
                Spacer(minLength: 8)
                if EffortDial.isIntenseOption(level, index: index, count: options.count) {
                    Text(l10n.tr("effort.dial.higher_usage"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(CardInk.secondary)
                        .transition(.opacity)
                }
            }
            .lineLimit(1)
            swapping(Text(OrbModelCard.levelDetail(level)).font(.system(size: 12)).foregroundStyle(CardInk.secondary))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .padding(.top, 2)
            slider.padding(.top, 10)
            HStack {
                Text(l10n.tr("effort.dial.faster"))
                Spacer()
                Text(l10n.tr("effort.dial.smarter"))
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(CardInk.tertiary)
            .padding(.horizontal, 3)
            .padding(.top, 5)
            .accessibilityHidden(true)
        }
        .padding(.horizontal, OrbModelCard.inset)
        .padding(.top, 7)
        .padding(.bottom, 3)
        .animation(OrbCardMotion.fade, value: level)
        .onChange(of: model.effort) { sync() }
        .onChange(of: model.effortOptions) { sync() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(l10n.tr("effort.dial.a11y_label"))
        .accessibilityValue([OrbModelCard.levelName(level), OrbModelCard.levelDetail(level)].joined(separator: ". "))
        .accessibilityHint(l10n.tr("effort.dial.a11y_hint"))
        .accessibilityAdjustableAction { direction in
            let delta = direction == .increment ? 1 : -1
            commit { $0.step(delta: delta, options: options, originalSelected: model.effort) }
        }
    }

    private func swapping(_ text: some View) -> some View {
        ZStack(alignment: .leading) { text.id(level).transition(.opacity) }
    }

    private var slider: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let position = session.dragPosition ?? EffortDial.normalizedPosition(forIndex: index, count: options.count)
            let x = EffortDial.knobCenterX(forNormalizedPosition: position, trackWidth: width)
            let ticks = EffortDial.tickPositions(count: options.count, trackWidth: width)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.08))
                // One gradient over the whole track: the further right, the brighter.
                LinearGradient(colors: [.uiDeep, .uiAccent, .uiSoft], startPoint: .leading,
                               endPoint: UnitPoint(x: 1.35, y: 0.5)) // Never so light that the white knob is lost.
                    .mask(alignment: .leading) { Capsule().frame(width: x + Self.trackHeight / 2 + 1) }
                ForEach(ticks.indices, id: \.self) { tick in
                    Circle()
                        .fill(.white.opacity(abs(ticks[tick] - x) < Self.knob / 2 ? 0 : ticks[tick] < x ? 0.45 : 0.22))
                        .frame(width: 4, height: 4)
                        .position(x: ticks[tick], y: Self.trackHeight / 2)
                }
                Circle()
                    .fill(.white)
                    .shadow(color: .black.opacity(0.35), radius: session.isDragging ? 5 : 2.5, y: 1)
                    .frame(width: Self.knob, height: Self.knob)
                    .scaleEffect(session.isDragging && !reduceMotion ? 1.08 : 1)
                    .position(x: x, y: Self.trackHeight / 2)
                    .animation(OrbCardMotion.settle(reduceMotion), value: session.isDragging)
            }
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        // A click glides to its place, a drag stays under the pointer.
                        let jump = !session.isDragging && !reduceMotion
                        withAnimation(jump ? .spring(response: 0.26, dampingFraction: 0.86) : nil) {
                            session.updateDrag(x: value.location.x, trackWidth: width, options: options)
                        }
                    }
                    .onEnded { value in
                        commit { $0.endDrag(x: value.location.x, trackWidth: width, options: options, originalSelected: model.effort) }
                    }
            )
        }
        .frame(height: Self.trackHeight)
        .sensoryFeedback(.alignment, trigger: session.previewIndex) { _, _ in session.isDragging }
    }

    private func commit(_ change: (inout EffortDial.InteractionModel) -> String?) {
        var next = session
        let chosen = change(&next)
        withAnimation(reduceMotion ? nil : OrbCardMotion.settle(false)) { session = next }
        guard let chosen else { return }
        onCommit(chosen)
        // Refused (a task or a check began meanwhile): the slider goes back to the level in use.
        if model.effort != chosen { sync() }
    }

    private func sync() {
        withAnimation(reduceMotion ? nil : OrbCardMotion.settle(false)) {
            session.syncExternal(options: model.effortOptions, selected: model.effort)
        }
    }
}

// MARK: - Models

private struct OrbModelList: View {
    @ObservedObject var model: CommandPanelModel
    let cursor: OrbModelCard.Stop?
    let onSelect: (String) -> Void
    let onCancel: () -> Void

    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The rows' place in the scroll view.
    @State private var scrolled: CGFloat = 0

    static let rowHeight: CGFloat = 30
    static let captionHeight: CGFloat = 24
    /// About six rows. The cut one says there is more.
    static let maxHeight: CGFloat = 6.5 * rowHeight + captionHeight
    private static let space = "orbModelList"

    /// A list just a row too long is shown whole.
    static func shownHeight(of height: CGFloat) -> CGFloat { height <= maxHeight + rowHeight + 4 ? height : maxHeight }

    private enum Item: Identifiable {
        case caption(ModelMenuSection)
        case choice(ModelChoice)
        case setup(ModelMenuSection)

        var id: OrbModelCard.Stop? {
            switch self {
            case .caption: return nil
            case .choice(let choice): return .model(choice.id)
            case .setup(let section): return .setup(section.id)
            }
        }
        var height: CGFloat {
            if case .caption = self { return OrbModelList.captionHeight }
            return OrbModelList.rowHeight
        }
    }

    private var items: [Item] {
        model.modelSections.flatMap { section in
            [.caption(section)] + (section.choices.isEmpty ? [.setup(section)] : section.choices.map(Item.choice))
        }
    }

    var body: some View {
        let items = items
        if items.isEmpty {
            Text(l10n.tr("orb.model.empty"))
                .font(.system(size: 12.5))
                .foregroundStyle(CardInk.secondary)
                .padding(.horizontal, OrbModelCard.inset)
                .padding(.vertical, 8)
        } else {
            let height = items.reduce(0) { $0 + $1.height }
            let shown = Self.shownHeight(of: height)
            let scrolls = shown < height
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    rows(items)
                        .onGeometryChange(for: CGFloat.self, of: { -$0.frame(in: .named(Self.space)).minY }) { scrolled = $0 }
                }
                .coordinateSpace(name: Self.space)
                .scrollDisabled(!scrolls)
                .frame(height: shown)
                .mask {
                    VStack(spacing: 0) {
                        edge(fades: scrolls && scrolled > 1, from: .top)
                        Color.black
                        edge(fades: scrolls && scrolled < height - shown - 1, from: .bottom)
                    }
                }
                .onAppear {
                    guard scrolls, let y = selectedY(items), y + Self.rowHeight * 2 > shown else { return }
                    proxy.scrollTo(OrbModelCard.Stop.model(model.modelID), anchor: .center)
                }
                .onChange(of: cursor) { _, stop in
                    guard scrolls, let stop else { return }
                    withAnimation(OrbCardMotion.settle(reduceMotion)) { proxy.scrollTo(stop, anchor: .center) }
                }
            }
        }
    }

    private func edge(fades: Bool, from edge: UnitPoint) -> some View {
        LinearGradient(colors: [.black.opacity(fades ? 0 : 1), .black], startPoint: edge, endPoint: edge == .top ? .bottom : .top)
            .frame(height: 22)
            .animation(OrbCardMotion.fade, value: fades)
    }

    private func rows(_ items: [Item]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                switch item {
                case .caption(let section): OrbCardCaption(text: section.title)
                case .choice(let choice): row(choice).id(OrbModelCard.Stop.model(choice.id))
                case .setup(let section): setupRow(section).id(OrbModelCard.Stop.setup(section.id))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .topLeading) {
            if let y = selectedY(items) {
                OrbCardPlate(offset: CGSize(width: 0, height: y),
                             size: CGSize(width: OrbModelCard.width - 2 * OrbModelCard.padding, height: Self.rowHeight))
            }
        }
        .animation(OrbCardMotion.settle(reduceMotion), value: model.modelID)
    }

    private func selectedY(_ items: [Item]) -> CGFloat? {
        var y: CGFloat = 0
        for item in items {
            if case .choice(let choice) = item, choice.id == model.modelID { return y }
            y += item.height
        }
        return nil
    }

    private func row(_ choice: ModelChoice) -> some View {
        let current = choice.id == model.modelID
        let checking = choice.id == model.checkingModelID
        let name = choice.tier == nil ? CommandBarComposer.menuTitle(for: choice) : choice.displayName
        let note = checking ? l10n.tr("orb.model.checking") : choice.tier
        return Button { onSelect(choice.id) } label: {
            HStack(spacing: 7) {
                Text(name)
                    .font(.system(size: 13, weight: current ? .semibold : .medium))
                    .foregroundStyle(CardInk.primary)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                if let note {
                    Text(note).font(.system(size: 12)).foregroundStyle(current ? CardInk.secondary : CardInk.tertiary).fixedSize()
                        .id(checking).transition(.opacity)
                }
                Spacer(minLength: checking ? 44 : 4)
                if current, !checking {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color.uiSoft)
                        .transition(.opacity)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, OrbModelCard.inset)
            .frame(height: Self.rowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(OrbCardPress())
        .disabled(checking)
        .modifier(OrbCardSurface(marked: cursor == .model(choice.id)))
        .accessibilityLabel(name)
        .accessibilityValue(note ?? "")
        .accessibilityAddTraits(current ? .isSelected : [])
        .overlay(alignment: .trailing) {
            if checking {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini).accessibilityHidden(true)
                    Button(action: onCancel) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(CardInk.secondary)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(OrbCardPress())
                    .modifier(OrbCardSurface(marked: false, radius: 11))
                    .orbHint(l10n.tr("provider.key.cancel"))
                    .accessibilityLabel(l10n.format("orb.model.cancel_a11y", name))
                }
                .padding(.trailing, 4)
                .transition(.opacity)
            }
        }
    }

    /// A connection without a model yet, with the same repair as in the bar's menu.
    private func setupRow(_ section: ModelMenuSection) -> some View {
        let title = l10n.tr(section.offersCodexAccountCheck ? "codex.status.check" : "provider.center.action.configure")
        return Button { model.onOpenAISetupTarget(.provider(section.id)) } label: {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.uiSoft)
                .lineLimit(1)
                .padding(.horizontal, OrbModelCard.inset)
                .frame(height: Self.rowHeight)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(OrbCardPress())
        .modifier(OrbCardSurface(marked: cursor == .setup(section.id)))
        .accessibilityLabel("\(section.title), \(title)")
    }
}

private struct OrbAddRow: View {
    let marked: Bool
    let action: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
                Text(l10n.tr("orb.model.add")).font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(CardInk.secondary)
            .padding(.horizontal, OrbModelCard.inset)
            .frame(height: OrbModelList.rowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(OrbCardPress())
        .modifier(OrbCardSurface(marked: marked))
    }
}
