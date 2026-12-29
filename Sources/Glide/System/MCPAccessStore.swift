import Foundation
import GlideCore
import Security

/// Where the consents of connected agents are kept: the registry as a file in the app's folder, its seal and the secrets
/// in the Keychain, and the block with the privacy settings, whose marker reaches the disk before anything else.
final class MCPAccessStore: MCPAccessStorage, @unchecked Sendable {
    /// Apart from the API keys (`KeychainStore.service`).
    static let service = "app.hyperglide.mac.mcp"
    static let registryName = "mcp-connections.json"
    static let lastUsedName = "mcp-last-used.json"

    private let folder: URL
    private let settings: AppSettings
    private let calls: SecItemCalls
    /// Test injection; nil writes with fsync, atomic replace and read-back.
    private let writeFile: (Data, URL) -> Bool

    /// - Parameter folder: the one of the privacy markers (`SettingsPersistenceLaunch.folder`).
    init(folder: URL, settings: AppSettings, calls: SecItemCalls = SecItemCalls(),
         writeFile: @escaping (Data, URL) -> Bool = PrivacyMarkerStore.writeVerified) {
        self.folder = folder
        self.settings = settings
        self.calls = calls
        self.writeFile = writeFile
    }

    // The settings and their markers belong to the main thread, as `MCPAccessStorage` promises.
    var isBlocked: Bool { MainActor.assumeIsolated { settings.mcpAccessBlocked } }
    var markersDamaged: Bool { PrivacyMarkerStore(folder: folder).load() == .damaged }
    func setBlocked(_ blocked: Bool) { MainActor.assumeIsolated { settings.setMCPAccessBlocked(blocked) } }

    private enum Place {
        case file(URL)
        case keychain(account: String)
    }

    private func place(of item: MCPAccessItem) -> Place {
        switch item {
        case .registry: .file(folder.appendingPathComponent(Self.registryName))
        case .lastUsed: .file(folder.appendingPathComponent(Self.lastUsedName))
        case .recheck: .file(folder.appendingPathComponent("mcp-recheck"))
        case .t3Entries: .file(folder.appendingPathComponent("mcp-t3-entries.json"))
        case .seal: .keychain(account: "registry")
        case .secret(let id): .keychain(account: "connection.\(id.uuidString)")
        }
    }

    func read(_ item: MCPAccessItem) -> MCPStored {
        switch place(of: item) {
        case .file(let url):
            var info = stat()
            // Only a clear "no such file" means there is none.
            if lstat(url.path, &info) != 0 { return errno == ENOENT || errno == ENOTDIR ? .none : .failed }
            return (try? Data(contentsOf: url)).map(MCPStored.data) ?? .failed
        case .keychain(let account):
            var query = Self.query(account)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            switch calls.copyMatching(query as CFDictionary, &result) {
            case errSecSuccess: return (result as? Data).map(MCPStored.data) ?? .failed
            case errSecItemNotFound: return .none
            default: return .failed
            }
        }
    }

    func write(_ data: Data, to item: MCPAccessItem) -> Bool {
        switch place(of: item) {
        case .file(let url): return writeFile(data, url)
        case .keychain(let account):
            let value: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
            let status = calls.update(Self.query(account) as CFDictionary, value as CFDictionary)
            guard status == errSecItemNotFound else { return status == errSecSuccess }
            return calls.add(Self.query(account).merging(value) { $1 } as CFDictionary) == errSecSuccess
        }
    }

    func delete(_ item: MCPAccessItem) -> Bool {
        switch place(of: item) {
        case .file(let url):
            try? FileManager.default.removeItem(at: url)
            return read(item) == .none
        case .keychain(let account):
            let status = calls.delete(Self.query(account) as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
    }

    private static func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            // Local only: never an iCloud Keychain item.
            kSecAttrSynchronizable as String: false,
        ]
    }
}
