import Foundation
import GlideCore
import os
import Security

protocol KeychainMigrating {
    func listAccounts(service: String) -> Result<[String], RenameMigration.KeychainOutcome>
    func exists(service: String, account: String) -> Bool
    func readValue(service: String, account: String) -> Result<Data?, RenameMigration.KeychainOutcome>
    func add(_ value: Data, service: String, account: String) -> Bool
}

struct SystemKeychainMigrator: KeychainMigrating {
    private static let log = Logger(subsystem: "app.hyperglide", category: "migration")

    func listAccounts(service: String) -> Result<[String], RenameMigration.KeychainOutcome> {
        // Attributes only: listing the old items never asks the user for access.
        var listQuery = baseQuery(service: service)
        listQuery[kSecMatchLimit as String] = kSecMatchLimitAll
        listQuery[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(listQuery as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            let items = (result as? [[String: Any]]) ?? []
            return .success(items.compactMap { $0[kSecAttrAccount as String] as? String })
        case errSecItemNotFound:
            return .failure(.finished)
        case errSecUserCanceled, errSecAuthFailed:
            return .failure(.declined)
        default:
            Self.log.error("Couldn't list the old Keychain items: \(status, privacy: .public)")
            return .failure(.retryLater)
        }
    }

    func exists(service: String, account: String) -> Bool {
        var query = baseQuery(service: service)
        query[kSecAttrAccount as String] = account
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess
    }

    func readValue(service: String, account: String) -> Result<Data?, RenameMigration.KeychainOutcome> {
        // Reading the value of an item another app created may show one Keychain prompt per item.
        var readQuery = baseQuery(service: service)
        readQuery[kSecAttrAccount as String] = account
        readQuery[kSecReturnData as String] = true
        readQuery[kSecMatchLimit as String] = kSecMatchLimitOne
        var data: CFTypeRef?
        let status = SecItemCopyMatching(readQuery as CFDictionary, &data)
        switch status {
        case errSecSuccess:
            return .success(data as? Data)
        case errSecItemNotFound:
            return .success(nil)
        case errSecUserCanceled, errSecAuthFailed:
            return .failure(.declined)
        default:
            Self.log.error("Couldn't read an old Keychain item: \(status, privacy: .public)")
            return .failure(.retryLater)
        }
    }

    func add(_ value: Data, service: String, account: String) -> Bool {
        var item = baseQuery(service: service)
        item[kSecAttrAccount as String] = account
        item[kSecValueData as String] = value
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(item as CFDictionary, nil)
        return status == errSecSuccess || status == errSecDuplicateItem
    }

    private func baseQuery(service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
        ]
    }
}

/// Carries the user's data over from earlier identities (`app.glide.mac` / Glide, and before it
/// `app.freefall.mac` / Freefall) at launch, before any setting or key is read: preferences, API keys,
/// ~/Library/Application Support/Glide and ~/Library/Caches/Glide.
///
/// One-time and idempotent: it only adds what is missing under Hyperglide, never overwrites existing
/// data, leaves old UserDefaults domains and Keychain items intact, and moves folders rather than
/// copying hundreds of megabytes of speech models. Key values are never logged.
///
/// `RenameMigration` (GlideCore) decides what to copy or move; this type performs the I/O.
enum LegacyDataMigration {
    struct Context {
        let bundleIdentifier: String?
        let defaults: UserDefaults
        let newDefaultsDomain: String?
        let sources: [RenameMigration.Source]
        let targetKeychainService: String
        let supportDirectory: URL?
        let cachesDirectory: URL?
        let keychain: KeychainMigrating
        /// The user started over with new settings (`SettingsGuard`): settings and keys of earlier names are never carried
        /// over again. Their folders still are, because the Shelf stays.
        var startedFresh = false

        static var live: Context {
            let fm = FileManager.default
            return Context(
                bundleIdentifier: Bundle.main.bundleIdentifier,
                defaults: .standard,
                newDefaultsDomain: Bundle.main.bundleIdentifier,
                sources: RenameMigration.sources,
                targetKeychainService: KeychainStore.service,
                supportDirectory: fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
                cachesDirectory: fm.urls(for: .cachesDirectory, in: .userDomainMask).first,
                keychain: SystemKeychainMigrator()
            )
        }
    }

    private static let log = Logger(subsystem: "app.hyperglide", category: "migration")

    /// Runs the steps that haven't finished yet. Only the bundled app migrates (`swift run` has no bundle id
    /// and keeps its own preferences), and `touchKeychain: false` skips the Keychain step for debug modes
    /// that must never show a Keychain prompt.
    static func runIfNeeded(context: Context = .live, touchKeychain: Bool = true) {
        guard let bundleID = context.bundleIdentifier,
              !context.sources.contains(where: { $0.defaultsDomain == bundleID }) else { return }

        if !context.defaults.bool(forKey: RenameMigration.defaultsDoneKey) {
            if !context.startedFresh { migrateDefaults(context: context) }
            migrateFolders(context: context)
            context.defaults.set(true, forKey: RenameMigration.defaultsDoneKey)
        }
        if touchKeychain, !context.defaults.bool(forKey: RenameMigration.keychainDoneKey) {
            let outcome = context.startedFresh ? .finished : migrateKeychain(context: context)
            if RenameMigration.recordsKeychainDone(outcome) {
                context.defaults.set(true, forKey: RenameMigration.keychainDoneKey)
            }
        }
    }

    // MARK: Preferences

    private static func migrateDefaults(context: Context) {
        var mergedNew = context.newDefaultsDomain.flatMap { context.defaults.persistentDomain(forName: $0) } ?? [:]
        var copiedTotal = 0
        for source in context.sources {
            guard let old = context.defaults.persistentDomain(forName: source.defaultsDomain), !old.isEmpty else { continue }
            let copy = RenameMigration.defaultsToCopy(old: old, new: mergedNew)
            for (key, value) in copy {
                context.defaults.set(value, forKey: key)
                mergedNew[key] = value
            }
            copiedTotal += copy.count
            if old[RenameMigration.legacyDefaultsDoneKey] as? Bool == true { break }
        }
        if copiedTotal > 0 {
            log.info("Copied \(copiedTotal, privacy: .public) preferences from previous domain(s)")
        }
    }

    // MARK: Folders

    private static func migrateFolders(context: Context) {
        if let support = context.supportDirectory {
            for source in context.sources {
                migrateFolder(
                    oldName: source.supportFolder,
                    newName: RenameMigration.newSupportFolder,
                    in: support,
                    kind: "Application Support"
                )
            }
        }
        if let caches = context.cachesDirectory {
            for source in context.sources {
                guard let oldCaches = source.cachesFolder else { continue }
                migrateFolder(
                    oldName: oldCaches,
                    newName: RenameMigration.newCachesFolder,
                    in: caches,
                    kind: "Caches"
                )
            }
        }
    }

    private static func migrateFolder(oldName: String, newName: String, in parent: URL, kind: String) {
        let fm = FileManager.default
        let old = parent.appendingPathComponent(oldName, isDirectory: true)
        let new = parent.appendingPathComponent(newName, isDirectory: true)
        let action = RenameMigration.folderAction(
            oldExists: fm.fileExists(atPath: old.path),
            newExists: fm.fileExists(atPath: new.path)
        )
        switch action {
        case .none:
            return
        case .move:
            do {
                try fm.moveItem(at: old, to: new)
                log.info("Moved the \(kind, privacy: .public) folder to its new name")
            } catch {
                log.error("Couldn't move the \(kind, privacy: .public) folder: \(error.localizedDescription, privacy: .public)")
            }
        case .mergeMissing:
            // The new folder already exists (e.g. `swift run` or an interrupted migration created it):
            // move only top-level items the new folder lacks and never overwrite existing items.
            let oldItems = (try? fm.contentsOfDirectory(atPath: old.path)) ?? []
            let newItems = Set((try? fm.contentsOfDirectory(atPath: new.path)) ?? [])
            var moved = 0
            for name in RenameMigration.itemsToMove(old: oldItems, existingNew: newItems) {
                do {
                    try fm.moveItem(at: old.appendingPathComponent(name), to: new.appendingPathComponent(name))
                    moved += 1
                } catch {
                    log.error("Couldn't move a \(kind, privacy: .public) item: \(error.localizedDescription, privacy: .public)")
                }
            }
            log.info("Moved \(moved, privacy: .public) \(kind, privacy: .public) items to the new folder")
        }
    }

    // MARK: Keychain

    private static func migrateKeychain(context: Context) -> RenameMigration.KeychainOutcome {
        var outcome = RenameMigration.KeychainOutcome.finished
        var copied = 0

        for source in context.sources {
            let listed = context.keychain.listAccounts(service: source.keychainService)
            let oldAccounts: [String]
            switch listed {
            case let .success(accounts):
                oldAccounts = accounts
            case let .failure(failure):
                if failure == .declined { return .declined }
                if failure == .retryLater { outcome = .retryLater }
                continue
            }

            let existing = Set(oldAccounts.filter {
                context.keychain.exists(service: context.targetKeychainService, account: $0)
            })
            let accounts = RenameMigration.accountsToCopy(old: oldAccounts, existingNew: existing)

            for account in accounts {
                switch context.keychain.readValue(service: source.keychainService, account: account) {
                case let .success(data):
                    guard let value = data, !value.isEmpty else { continue }
                    if context.keychain.add(value, service: context.targetKeychainService, account: account) {
                        copied += 1
                    } else {
                        outcome = .retryLater
                    }
                case .failure(.declined):
                    // The user said no: don't ask for the remaining items, now or at the next launch.
                    log.info("Copied \(copied, privacy: .public) API keys; the user declined access to the rest")
                    return .declined
                case .failure(.finished):
                    continue
                case .failure(.retryLater):
                    outcome = .retryLater
                }
            }
        }
        log.info("Copied \(copied, privacy: .public) API keys from previous Keychain service(s)")
        return outcome
    }
}
