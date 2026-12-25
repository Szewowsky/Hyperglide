import Foundation
import GlideCore

/// The API connection the running conversation was started with. A task keeps its server, key and model even
/// when Settings change meanwhile; everything else gets the current configuration.
@MainActor
final class APIConnectionPin {
    private(set) var launched: (presetID: String, config: HTTPModelConfig)?

    /// The configuration for the API backend, nil when a Claude Code model is selected.
    ///
    /// - Parameters:
    ///   - isLaunching: a conversation starts or restarts now: it takes the selected model, and is remembered.
    ///   - isBusy: a task is running.
    /// - Throws: `APIKeyAccessError` when the key can't be used for the address, and
    ///   `HTTPModelSessionError.connectionChanged` when it isn't the one the task started with (replaced outside
    ///   Hyperglide, say): nothing may be sent.
    func config(settings: AppSettings, keys: APIKeyStore, isLaunching: Bool, isBusy: Bool) throws -> HTTPModelConfig? {
        let activeModel = settings.effectiveAgentModel
        let activePreset = settings.effectiveAgentAPIPreset
        if isLaunching {
            launched = nil // A launch that fails leaves nothing to go back to.
        } else if isBusy, let launched {
            // Compared without reading a key: the new selection's key is none of this task's business.
            let current = settings.apiModelConfig(for: activeModel, apiKey: "")
            let isAnotherSelection = activePreset?.id != launched.presetID
                || current?.model != launched.config.model || current?.baseURL != launched.config.baseURL
            let config: HTTPModelConfig?
            if isAnotherSelection {
                config = try AppSettings.pinnedConfig(launched.config, presetID: launched.presetID) { presetID, address in
                    try keys.requestKey(for: presetID, address: address, provider: launched.config.providerName)
                }
            } else {
                config = try settings.requestAPIConfig(forModel: activeModel, keys: keys)
            }
            if let config, config.apiKey != launched.config.apiKey { throw HTTPModelSessionError.connectionChanged }
            return config
        }
        let current = try settings.requestAPIConfig(forModel: activeModel, keys: keys)
        // Not outside a launch: warming up for a model the user is only looking at must not become the
        // connection a task falls back to.
        if isLaunching, let current, let presetID = activePreset?.id { launched = (presetID, current) }
        return current
    }
}
