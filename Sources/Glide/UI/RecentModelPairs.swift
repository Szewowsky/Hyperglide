import Combine
import Foundation

/// A model with the reasoning level it ran at ("" for a model without levels).
struct ModelPair: Codable, Hashable {
    let modelID: String
    let effort: String
}

/// A picked pair whose model isn't active yet. The level waits here, because a model may first have to be checked and
/// only an active one says which levels it takes.
struct PendingModelPair: Equatable {
    /// What the bar's model says at one moment.
    struct Seen: Equatable {
        var modelID: String
        var checkingModelID: String?
        var effortOptions: [String]
    }

    enum Step: Equatable {
        case wait
        /// Neither checked nor active: the check just ended or was refused. Given up unless that changes in a moment.
        case settle
        case apply(String)
        case drop
    }

    let pair: ModelPair
    /// The model that was active at the click.
    let origin: String

    func step(_ seen: Seen) -> Step {
        if let checking = seen.checkingModelID { return checking == pair.modelID ? .wait : .drop }
        guard seen.modelID == pair.modelID else { return seen.modelID == origin ? .settle : .drop }
        if pair.effort.isEmpty { return .drop }
        return seen.effortOptions.contains(pair.effort) ? .apply(pair.effort) : .settle
    }
}

/// The pairs used lately, newest first, and the one being switched to. Lives as long as the app, so a level still
/// waiting for its model's check is not lost when the card closes.
@MainActor
final class RecentModelPairs: ObservableObject {
    nonisolated static let defaultsKey = "RecentModelPairs"
    static let shownLimit = 3
    /// More than shown: a model whose connection is away for now comes back with it.
    static let storedLimit = 12

    @Published private(set) var pairs: [ModelPair]
    @Published private(set) var pending: PendingModelPair?

    private let defaults: UserDefaults?
    private let settleTime: Duration
    private var following: AnyCancellable?
    private var settling: Task<Void, Never>?

    init(defaults: UserDefaults? = .standard, settleTime: Duration = .milliseconds(400)) {
        self.defaults = defaults
        self.settleTime = settleTime
        let saved = defaults?.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode([ModelPair].self, from: $0) } ?? []
        var seen = Set<ModelPair>()
        pairs = Array(saved.filter { seen.insert($0).inserted }.prefix(Self.storedLimit))
    }

    /// Remembers a pair that is really in use: something was sent to it, or the user stayed on it.
    func note(model modelID: String, effort: String) {
        let pair = ModelPair(modelID: modelID.trimmingCharacters(in: .whitespacesAndNewlines), effort: effort)
        guard !pair.modelID.isEmpty, pair.modelID != AppSettings.unselectedModelID, pairs.first != pair else { return }
        pairs = Array(([pair] + pairs.filter { $0 != pair }).prefix(Self.storedLimit))
        // Never nil: a checked key is never removed (`ControlledSettings`).
        if let data = try? JSONEncoder().encode(pairs) { defaults?.set(data, forKey: Self.defaultsKey) }
    }

    /// The newest pairs whose model can still be picked, `current` (the one in use) before them.
    func shown(in sections: [ModelMenuSection], current: ModelPair? = nil) -> [ModelPair] {
        let usable = Set(sections.flatMap { $0.choices.map(\.id) })
        let pairs = (current.map { [$0] } ?? []) + pairs.filter { $0 != current }
        return Array(pairs.filter { usable.contains($0.modelID) }.prefix(Self.shownLimit))
    }

    /// Switches to `pair` through the bar's own callbacks: the model first, its level once the model is active.
    func pick(_ pair: ModelPair, on model: CommandPanelModel) {
        dropPending()
        if pair.modelID == model.modelID, model.checkingModelID == nil {
            if pair.effort != model.effort, model.effortOptions.contains(pair.effort) { model.onSelectEffort(pair.effort) }
            return
        }
        pending = PendingModelPair(pair: pair, origin: model.modelID)
        model.onSelectModel(pair.modelID)
        // One turn later: a check's end and the activation that follows it are then seen together.
        following = Publishers.Merge3(model.$modelID.map { _ in () }, model.$checkingModelID.map { _ in () },
                                      model.$effortOptions.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak model] in
                MainActor.assumeIsolated {
                    guard let self, let model else { return }
                    self.advance(on: model, settled: false)
                }
            }
    }

    /// The user chose something else: the waiting level must not come back later.
    func dropPending() {
        following = nil
        settling?.cancel()
        settling = nil
        if pending != nil { pending = nil }
    }

    private func advance(on model: CommandPanelModel, settled: Bool) {
        guard let pending else { return }
        switch pending.step(.init(modelID: model.modelID, checkingModelID: model.checkingModelID,
                                  effortOptions: model.effortOptions)) {
        case .wait:
            settling?.cancel()
            settling = nil
        case .settle where !settled:
            guard settling == nil else { return }
            settling = Task { [weak self, weak model, settleTime] in
                try? await Task.sleep(for: settleTime)
                guard !Task.isCancelled, let self, let model else { return }
                self.advance(on: model, settled: true)
            }
        case .settle, .drop:
            dropPending()
        case .apply(let level):
            dropPending()
            if model.effort != level { model.onSelectEffort(level) }
        }
    }
}
