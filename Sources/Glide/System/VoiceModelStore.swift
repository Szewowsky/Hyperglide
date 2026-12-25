import CoreML
import FluidAudio
import Foundation
import GlideCore
import os

/// Up to two resident final-transcript models, plus a dedicated reserved lane for Parakeet standby.
/// Selecting a model never downloads it.
@MainActor
final class VoiceModelStore: ObservableObject, StandbyTranscribing {
    static let shared = VoiceModelStore()
    private static let maxLoadedEngines = 2
    @Published private(set) var state: VoiceModelState
    /// State of the dedicated Parakeet model used by standby, independent of `selection`.
    @Published private(set) var standbyState: VoiceModelState
    @Published private(set) var selection: VoiceAccuracy
    @Published var capturing = false {
        didSet {
            if capturing { cancelActiveStandbyDecode() }
        }
    }
    /// Waits out the time a transcript may take. Tests replace it, to decide themselves when it is over.
    var waitForTimeout: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    /// Count of active interactive dictation claims (e.g. push-to-talk key down) that preempt standby decoding.
    private var dictationPriorityCount = 0
    /// Currently running standby decode task, cancelled immediately when dictation takes precedence.
    private var activeStandbyDecode: (id: UUID, task: Task<StandbyTranscriptOutcome, Never>)?
    /// True while interactive dictation holds priority over standby Parakeet decodes.
    var isDictationPrioritized: Bool { dictationPriorityCount > 0 || capturing }

    private let root: URL
    private let loader: Loader?
    private let downloader: Downloader?
    private let isDownloaded: @Sendable (_ kind: VoiceAccuracy, _ root: URL) -> Bool
    private let perf: PerfTrace
    private var loadedEngines: [VoiceAccuracy: Engine] = [:]
    private var loaded: Engine? { loadedEngines[selection] }
    private var preparation: Task<Void, Never>?
    private var ticket: UUID?
    /// Dedicated preparation lane for Parakeet standby; never cancelled by dictation model switches.
    private var parakeetPreparation: Task<Void, Never>?
    private var parakeetTicket: UUID?
    /// Active standby reservations protecting Parakeet from eviction on `.appleOnly` or memory pressure.
    private var parakeetReservations: Set<UUID> = []
    /// From picking another installed model until it is ready.
    private var switching: PerfTrace.Span?
    private nonisolated(unsafe) var cancelMemoryPressure: (() -> Void)?
    private let log = Logger(subsystem: "app.hyperglide", category: "voice-model")

    typealias Decoder = @Sendable (_ samples: [Float], _ language: String) async -> ModelTranscriptOutcome
    typealias Loader = @Sendable (_ kind: VoiceAccuracy, _ root: URL) async throws -> Decoder
    typealias Downloader = @Sendable (_ kind: VoiceAccuracy, _ root: URL, _ progress: @escaping @Sendable (Double) -> Void) async throws -> Void
    typealias MemoryPressureObserver = @MainActor (_ handler: @escaping @MainActor () -> Void) -> (() -> Void)

    /// - Parameters:
    ///   - decoder: Stands in for a loaded model (tests).
    ///   - loader: Substitutes model loading without touching disk or Core ML (tests).
    ///   - downloader: Substitutes model download without touching the network or disk (tests).
    ///   - isDownloaded: Overrides on-disk installation checks (tests).
    ///   - perf: Latency trace recorder (tests).
    ///   - observeMemoryPressure: Registers a system memory-pressure listener when `memoryPressureObserver` is nil.
    ///   - memoryPressureObserver: Substitutes the memory-pressure source (tests).
    init(selection: VoiceAccuracy = .parakeetV3,
         root: URL = VoiceModelStore.modelsRoot,
         decoder: Decoder? = nil,
         parakeetDecoder: Decoder? = nil,
         loader: Loader? = nil,
         downloader: Downloader? = nil,
         isDownloaded: (@Sendable (_ kind: VoiceAccuracy, _ root: URL) -> Bool)? = nil,
         perf: PerfTrace = .shared,
         observeMemoryPressure: Bool = true,
         memoryPressureObserver: MemoryPressureObserver? = nil) {
        Self.configureLibraryLogging()
        self.selection = selection
        self.root = root
        self.loader = loader
        self.downloader = downloader
        self.isDownloaded = isDownloaded ?? { Self.downloaded($0, root: $1) }
        self.perf = perf
        if let decoder {
            loadedEngines[selection] = .custom(decoder)
            state = .ready
        } else {
            state = self.isDownloaded(selection, root) ? .notLoaded : .notDownloaded
        }
        if let parakeetDecoder {
            loadedEngines[.parakeetV3] = .custom(parakeetDecoder)
            if selection == .parakeetV3 { state = .ready }
        }
        if loadedEngines[.parakeetV3] != nil {
            standbyState = .ready
        } else {
            standbyState = self.isDownloaded(.parakeetV3, root) ? .notLoaded : .notDownloaded
        }
        if let observer = memoryPressureObserver {
            cancelMemoryPressure = observer { [weak self] in self?.handleMemoryPressure() }
        } else if observeMemoryPressure {
            cancelMemoryPressure = Self.observeSystemMemoryPressure { [weak self] in self?.handleMemoryPressure() }
        }
    }

    deinit {
        cancelMemoryPressure?()
    }

    /// Silences FluidAudio's debug/info logs and stderr mirroring so recognized words never leak into logs or console.
    nonisolated static func configureLibraryLogging() {
        AppLogger.minimumLevel = .warning
        AppLogger.mirrorsToConsole = false
    }

    var isReady: Bool { loaded != nil }

    var isParakeetReservedForStandby: Bool { !parakeetReservations.isEmpty }

    func isLoaded(_ kind: VoiceAccuracy) -> Bool { loadedEngines[kind] != nil }

    func isInstalled(_ kind: VoiceAccuracy) -> Bool { isDownloaded(kind, root) }

    func waitForPreparation() async {
        await preparation?.value
    }

    func waitForParakeetStandbyPreparation() async {
        await parakeetPreparation?.value
    }

    /// Reserves Parakeet so switching dictation to Apple Speech or receiving memory pressure does not evict it.
    @discardableResult
    func reserveParakeetForStandby() -> UUID {
        let token = UUID()
        parakeetReservations.insert(token)
        return token
    }

    /// Releases a previously acquired standby reservation.
    func releaseParakeetForStandby(_ token: UUID) {
        parakeetReservations.remove(token)
    }

    /// Explicit availability of Parakeet for standby in `localeIdentifier`, independent of `selection`.
    /// Pass `overrideStandbyState` when reading inside a `$standbyState` Combine sink (`@Published` emits before writing).
    func standbyStatus(
        forLocaleIdentifier localeIdentifier: String,
        overrideStandbyState: VoiceModelState? = nil
    ) -> StandbyModelStatus {
        guard VoiceModelLanguages.language(forLocaleIdentifier: localeIdentifier, model: .parakeetV3) != nil else {
            return .unsupportedLanguage(localeIdentifier)
        }
        if loadedEngines[.parakeetV3] != nil {
            return .ready
        }
        let effectiveState = overrideStandbyState ?? standbyState
        switch effectiveState {
        case .ready:
            return isDownloaded(.parakeetV3, root) ? .notLoaded : .notDownloaded
        case .downloading(let fraction):
            return .downloading(fraction)
        case .preparing:
            return .preparing
        case .failed(let message):
            return .failed(message)
        case .notLoaded, .notDownloaded:
            return isDownloaded(.parakeetV3, root) ? .notLoaded : .notDownloaded
        }
    }

    private static func observeSystemMemoryPressure(_ handler: @escaping @MainActor () -> Void) -> (() -> Void) {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated { handler() }
        }
        source.resume()
        return { source.cancel() }
    }

    func handleMemoryPressure() {
        let inactive = loadedEngines.keys.filter { kind in
            kind != selection && !(kind == .parakeetV3 && isParakeetReservedForStandby)
        }
        guard !inactive.isEmpty else { return }
        for kind in inactive {
            loadedEngines.removeValue(forKey: kind)
            if kind == .parakeetV3, parakeetTicket == nil {
                standbyState = isDownloaded(.parakeetV3, root) ? .notLoaded : .notDownloaded
            }
        }
        objectWillChange.send()
        log.info("Released inactive speech model(s) on memory pressure: \(inactive.map(\.rawValue).joined(separator: ", "), privacy: .public)")
    }

    nonisolated static var modelsRoot: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return support.appendingPathComponent("Hyperglide/Models", isDirectory: true)
    }

    private nonisolated static let cohere: CohereAsrConfig.Model = .transcribe2Nano
    private nonisolated static let requiredFiles = [
        ".glide-download-complete",
        ModelNames.CohereTranscribe.encoderV3CompiledFile,
        ModelNames.CohereTranscribe.decoderCacheExternalV5CompiledFile,
        ModelNames.CohereTranscribe.crossKVCompiledFile,
        ModelNames.CohereTranscribe.vocab
    ]

    nonisolated static func directory(for kind: VoiceAccuracy, root: URL = modelsRoot) -> URL {
        root.appendingPathComponent(kind == .parakeetV3 ? Repo.parakeetV3.folderName : cohere.repo.folderName,
                                    isDirectory: true)
    }

    nonisolated static func downloaded(_ kind: VoiceAccuracy, root: URL = modelsRoot) -> Bool {
        let directory = directory(for: kind, root: root)
        switch kind {
        case .best:
            return requiredFiles.allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
        case .parakeetV3:
            return AsrModels.modelsExist(at: directory, version: .v3, encoderPrecision: .int8V2)
        case .appleOnly:
            return false
        }
    }

    nonisolated static func downloadIfNeeded(_ kind: VoiceAccuracy = .best, root: URL = modelsRoot,
                                              progress: @escaping @Sendable (Double) -> Void) async throws {
        guard kind != .appleOnly, !downloaded(kind, root: root) else { return }
        let directory = directory(for: kind, root: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        switch kind {
        case .best:
            try await ModelHub.download(cohere.repo, to: root) { update in
                if case .downloading = update.phase {
                    progress(VoiceModelState.downloadFraction(fromRepoProgress: update.fractionCompleted))
                }
            }
            try Task.checkCancellation()
            try Data().write(to: directory.appendingPathComponent(".glide-download-complete"), options: .atomic)
        case .parakeetV3:
            _ = try await AsrModels.download(to: directory, version: .v3, encoderPrecision: .int8V2,
                                            encoderComputeUnits: .cpuAndNeuralEngine) { update in
                if case .downloading = update.phase {
                    progress(VoiceModelState.downloadFraction(fromRepoProgress: update.fractionCompleted))
                }
            }
        case .appleOnly: return
        }
        try Task.checkCancellation()
        guard downloaded(kind, root: root) else { throw URLError(.cannotDecodeContentData) }
    }

    nonisolated static func loadModels(root: URL = modelsRoot) async throws -> CoherePipeline.LoadedModels {
        configureLibraryLogging()
        let directory = directory(for: .best, root: root)
        return try await CoherePipeline.loadModels(encoderDir: directory, decoderDir: directory, vocabDir: directory,
                                                   model: cohere, wordTimestamps: false)
    }

    nonisolated static func loadParakeet(root: URL = modelsRoot) async throws -> AsrManager {
        configureLibraryLogging()
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        let models = try AsrModels.loadLocal(from: directory(for: .parakeetV3, root: root), version: .v3,
                                              configuration: config, encoderPrecision: .int8V2,
                                              encoderComputeUnits: .cpuAndNeuralEngine)
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        return manager
    }

    func select(_ kind: VoiceAccuracy) {
        guard kind != selection else { return }
        cancelPreparation()
        selection = kind
        if kind == .appleOnly {
            if isParakeetReservedForStandby {
                loadedEngines = loadedEngines.filter { $0.key == .parakeetV3 }
            } else {
                loadedEngines.removeAll()
                if parakeetTicket == nil {
                    standbyState = isDownloaded(.parakeetV3, root) ? .notLoaded : .notDownloaded
                }
            }
            switching = nil
            state = .notDownloaded
            return
        }
        if loadedEngines[kind] != nil {
            switching = nil
            state = .ready
            let span = perf.begin(.voiceModelSwitch)
            perf.end(span)
            return
        }
        state = isDownloaded(kind, root) ? .notLoaded : .notDownloaded
        switching = state == .notLoaded ? perf.begin(.voiceModelSwitch) : nil
    }

    func cancelPreparation() {
        guard ticket != nil else { return }
        ticket = nil
        preparation?.cancel()
        switching = nil
        state = loadedEngines[selection] != nil ? .ready : (isDownloaded(selection, root) ? .notLoaded : .notDownloaded)
    }

    func prepare(allowDownload: Bool = false) {
        let kind = selection
        guard kind != .appleOnly, loaded == nil, ticket == nil else { return }
        let installed = isDownloaded(kind, root)
        guard installed || allowDownload else { return }
        let token = UUID()
        ticket = token
        state = installed ? .preparing : .downloading(0)
        // A cancelled Core ML compilation can continue for a while. Never launch two in parallel.
        let previous = preparation
        let previousStandby = parakeetPreparation
        let loader = self.loader
        let downloader = self.downloader
        preparation = Task { [weak self] in
            await previous?.value
            await previousStandby?.value
            guard let self, self.ticket == token else { return }
            if let existing = self.loadedEngines[kind] {
                _ = existing
                self.state = .ready
                self.perf.end(self.switching)
                self.switching = nil
                self.ticket = nil
                self.preparation = nil
                return
            }
            defer {
                if self.ticket == token { self.ticket = nil; self.preparation = nil }
            }
            do {
                if !installed {
                    let progressHandler: @Sendable (Double) -> Void = { [weak self] fraction in
                        Task { @MainActor in
                            guard let self, self.ticket == token, case .downloading(let current) = self.state,
                                  fraction.isFinite, Int(fraction * 100) > Int(current * 100) else { return }
                            self.state = .downloading(fraction)
                        }
                    }
                    if let downloader {
                        try await downloader(kind, self.root, progressHandler)
                    } else {
                        try await Self.downloadIfNeeded(kind, root: self.root, progress: progressHandler)
                    }
                }
                try Task.checkCancellation()
                self.state = .preparing
                let load = self.perf.begin(.voiceModelLoad)
                let engine: Engine
                if let loader {
                    engine = .custom(try await loader(kind, self.root))
                } else {
                    switch kind {
                    case .best: engine = .cohere(CoherePipeline(), try await Self.loadModels(root: self.root))
                    case .parakeetV3: engine = .parakeet(try await Self.loadParakeet(root: self.root))
                    case .appleOnly: return
                    }
                }
                try Task.checkCancellation()
                _ = try await engine.decode([Float](repeating: 0, count: UtteranceRecorder.sampleRate), language: "en")
                guard self.ticket == token, !Task.isCancelled else { return }
                if self.loadedEngines[kind] == nil && self.loadedEngines.count >= Self.maxLoadedEngines {
                    self.loadedEngines = self.loadedEngines.filter {
                        $0.key == self.selection || ($0.key == .parakeetV3 && self.isParakeetReservedForStandby)
                    }
                }
                self.loadedEngines[kind] = engine
                if kind == .parakeetV3 { self.standbyState = .ready }
                self.state = .ready
                self.perf.end(load)
                self.perf.end(self.switching)
                self.switching = nil
            } catch {
                guard self.ticket == token, !Task.isCancelled else { return }
                self.switching = nil
                self.log.error("Local speech model preparation failed: \(String(describing: type(of: error)), privacy: .public)")
                self.state = .failed((error as? URLError)?.code == .notConnectedToInternet
                    ? L10n.tr("voice.model.failed.offline") : L10n.tr("voice.model.failed.generic"))
            }
        }
    }

    /// Loads Parakeet into the dedicated standby lane without altering `selection` or dictation's `state`.
    /// Serializes with any in-flight dictation compilation so two Core ML compilations never overlap.
    func prepareParakeetForStandby(allowDownload: Bool = false) {
        if loadedEngines[.parakeetV3] != nil {
            standbyState = .ready
            return
        }
        guard parakeetTicket == nil else { return }
        let installed = isDownloaded(.parakeetV3, root)
        guard installed || allowDownload else {
            standbyState = .notDownloaded
            return
        }
        let token = UUID()
        parakeetTicket = token
        standbyState = installed ? .preparing : .downloading(0)
        let previousStandby = parakeetPreparation
        let previousDictation = preparation
        let loader = self.loader
        let downloader = self.downloader
        parakeetPreparation = Task { [weak self] in
            await previousStandby?.value
            await previousDictation?.value
            guard let self, self.parakeetTicket == token else { return }
            defer {
                if self.parakeetTicket == token { self.parakeetTicket = nil; self.parakeetPreparation = nil }
            }
            if self.loadedEngines[.parakeetV3] != nil {
                self.standbyState = .ready
                if self.selection == .parakeetV3 { self.state = .ready }
                return
            }
            do {
                if !installed {
                    let progressHandler: @Sendable (Double) -> Void = { [weak self] fraction in
                        Task { @MainActor in
                            guard let self, self.parakeetTicket == token, case .downloading(let current) = self.standbyState,
                                  fraction.isFinite, Int(fraction * 100) > Int(current * 100) else { return }
                            self.standbyState = .downloading(fraction)
                        }
                    }
                    if let downloader {
                        try await downloader(.parakeetV3, self.root, progressHandler)
                    } else {
                        try await Self.downloadIfNeeded(.parakeetV3, root: self.root, progress: progressHandler)
                    }
                }
                try Task.checkCancellation()
                self.standbyState = .preparing
                let engine: Engine
                if let loader {
                    engine = .custom(try await loader(.parakeetV3, self.root))
                } else {
                    engine = .parakeet(try await Self.loadParakeet(root: self.root))
                }
                try Task.checkCancellation()
                _ = try await engine.decode([Float](repeating: 0, count: UtteranceRecorder.sampleRate), language: "en")
                guard self.parakeetTicket == token, !Task.isCancelled else { return }
                self.loadedEngines[.parakeetV3] = engine
                self.standbyState = .ready
                if self.selection == .parakeetV3 {
                    self.state = .ready
                    self.perf.end(self.switching)
                    self.switching = nil
                }
            } catch {
                guard self.parakeetTicket == token, !Task.isCancelled else { return }
                self.log.error("Standby Parakeet preparation failed: \(String(describing: type(of: error)), privacy: .public)")
                self.standbyState = .failed((error as? URLError)?.code == .notConnectedToInternet
                    ? L10n.tr("voice.model.failed.offline") : L10n.tr("voice.model.failed.generic"))
            }
        }
    }

    func cancelParakeetStandbyPreparation() {
        guard parakeetTicket != nil else { return }
        parakeetTicket = nil
        parakeetPreparation?.cancel()
        standbyState = loadedEngines[.parakeetV3] != nil ? .ready : (isDownloaded(.parakeetV3, root) ? .notLoaded : .notDownloaded)
    }

    /// The chosen language as Parakeet takes it. Without it the model guesses, and writes short Polish or English
    /// commands in Cyrillic. It only holds the alphabet: English stays readable when Polish is chosen, and the other way round.
    /// nil for Greek and Cyrillic languages, where it would take away app names written in Latin letters.
    nonisolated static func parakeetLanguage(_ code: String) -> Language? {
        Language(rawValue: code).flatMap { $0.script == .latin ? $0 : nil }
    }

    private nonisolated static let standbyHotwords: [CustomVocabularyTerm] = [
        CustomVocabularyTerm(text: "Hej Hyperglide", weight: 4.6),
        CustomVocabularyTerm(text: "Hey Hyperglide", weight: 4.6),
        CustomVocabularyTerm(text: "Hyperglide", weight: 4.2),
    ]

    private enum Engine {
        case cohere(CoherePipeline, CoherePipeline.LoadedModels)
        case parakeet(AsrManager)
        case custom(Decoder)

        func decode(_ samples: [Float], language: String, standbyBiasing: Bool = false) async throws -> ModelTranscriptOutcome {
            switch self {
            case let .cohere(pipeline, models):
                guard let locale = CohereAsrConfig.Language(rawValue: language) else { return .failed("unsupported language") }
                let result = try await pipeline.transcribe(audio: samples, models: models, language: locale, transcriptMode: .clean)
                return result.cappedWindows > 0 ? .failed("decoding limit") : .text(result.text)
            case .parakeet(let manager):
                await manager.setCustomVocabulary(standbyBiasing ? VoiceModelStore.standbyHotwords : [])
                var decoder = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
                let result = try await manager.transcribe(samples, decoderState: &decoder,
                                                          language: VoiceModelStore.parakeetLanguage(language))
                return .text(result.text)
            case .custom(let decoder):
                return await decoder(samples, language)
            }
        }
    }

    /// Grants interactive dictation priority over standby decoding and immediately cancels any in-flight standby decode.
    func beginDictationPriority() {
        dictationPriorityCount += 1
        cancelActiveStandbyDecode()
    }

    /// Releases a previously acquired dictation priority claim.
    func endDictationPriority() {
        dictationPriorityCount = max(0, dictationPriorityCount - 1)
    }

    /// Cancels any in-flight standby decode so its result is discarded and dictation never waits behind it.
    func cancelActiveStandbyDecode() {
        activeStandbyDecode?.task.cancel()
        activeStandbyDecode = nil
    }

    func transcribe(_ samples: [Float], language: String, timeout: Duration = FinalTranscriptDecision.deadline) async -> ModelTranscriptOutcome {
        cancelActiveStandbyDecode()
        guard let loaded else { return .notReady }
        guard !samples.isEmpty else { return .audioUnavailable }
        guard VoiceModelLanguages.language(forLocaleIdentifier: language, model: selection) != nil else {
            return .failed("unsupported language")
        }
        let outcome = await firstResult(within: timeout, { () -> ModelTranscriptOutcome in
            do { return try await loaded.decode(samples, language: language) }
            catch { return .failed("local decoding failed") }
        }, sleep: waitForTimeout)
        return outcome ?? .timedOut
    }

    /// Transcribes audio strictly through the dedicated Parakeet lane for standby.
    /// Never uses Cohere (`selection == .best`) or Apple Speech, and returns explicit states for missing model
    /// or unsupported language. Short slices (< 0.5 s) are padded with silence so FluidAudio's 0.3 s guard passes.
    /// Immediately loses to interactive dictation (`isDictationPrioritized`) so dictation never waits behind standby.
    func transcribeForStandby(_ samples: [Float], localeIdentifier: String,
                              timeout: Duration = .seconds(4)) async -> StandbyTranscriptOutcome {
        guard !isDictationPrioritized else { return .failed("preempted") }
        guard let language = VoiceModelLanguages.language(forLocaleIdentifier: localeIdentifier, model: .parakeetV3) else {
            return .unsupportedLanguage(localeIdentifier)
        }
        guard !samples.isEmpty else { return .audioUnavailable }
        guard let parakeet = loadedEngines[.parakeetV3] else {
            return isDownloaded(.parakeetV3, root) ? .modelNotReady : .modelNotDownloaded
        }
        let padded = StandbyAudioPadding.padIfNeeded(samples)
        let decodeID = UUID()
        let sleep = waitForTimeout
        cancelActiveStandbyDecode()
        let task = Task<StandbyTranscriptOutcome, Never> {
            let outcome = await firstResult(within: timeout, { () -> StandbyTranscriptOutcome in
                guard !Task.isCancelled else { return .failed("preempted") }
                do {
                    switch try await parakeet.decode(padded, language: language, standbyBiasing: true) {
                    case .text(let text): return .text(text)
                    case .notReady: return .modelNotReady
                    case .timedOut: return .timedOut
                    case .audioUnavailable: return .audioUnavailable
                    case .failed(let message): return .failed(message)
                    }
                } catch {
                    return .failed("local decoding failed")
                }
            }, sleep: sleep)
            return outcome ?? .timedOut
        }
        activeStandbyDecode = (decodeID, task)
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if activeStandbyDecode?.id == decodeID {
            activeStandbyDecode = nil
        }
        if Task.isCancelled || isDictationPrioritized || task.isCancelled {
            return .failed("preempted")
        }
        return outcome
    }
}
