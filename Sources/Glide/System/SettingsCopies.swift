import Foundation

/// Copies of settings files in the app's own folder: at most three different ones, and the oldest that isn't damaged is
/// never deleted. They hold the user's own texts and addresses, so only the user can read them.
struct SettingsCopies {
    static let limit = 3

    let folder: URL

    /// A verified copy of `data`: one that is already there, or a new one read back from disk. nil when neither works.
    /// Nothing is ever deleted here during a failure; `prune()` trims old copies only on a healthy start.
    func keep(_ data: Data, of domain: String, now: Date) -> URL? {
        let incomingValues = SettingsFile.values(in: data)
        if let same = all().last(where: { existing in
            guard existing.lastPathComponent.hasSuffix(" \(domain).plist"),
                  let existingData = try? Data(contentsOf: existing) else { return false }
            if existingData == data { return true }
            if let incomingValues, let existingValues = SettingsFile.values(in: existingData) {
                return NSDictionary(dictionary: existingValues).isEqual(to: incomingValues)
            }
            return false
        }) { return same }
        let files = FileManager.default
        let unfinished = folder.appendingPathComponent(".unfinished-\(UUID().uuidString)")
        defer { try? files.removeItem(at: unfinished) }
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard files.createFile(atPath: unfinished.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return nil }
            let handle = try FileHandle(forWritingTo: unfinished)
            try handle.synchronize()
            try handle.close()
            let copy = freeName(domain: domain, now: now)
            try files.moveItem(at: unfinished, to: copy)
            guard (try? Data(contentsOf: copy)) == data else {
                try? files.removeItem(at: copy)
                return nil
            }
            return copy
        } catch {
            return nil
        }
    }

    /// Trims copies down to at most `limit` (3), keeping the oldest sound copy and those `names` that the last new start
    /// used. Called only on a healthy start with no open note.
    func prune(protecting names: [String] = []) {
        let copies = all()
        guard copies.count > Self.limit else { return }
        func isSound(_ url: URL) -> Bool { SettingsFile.read(url).values != nil }
        let kept = Set(names + [copies.first(where: isSound)].compactMap { $0?.lastPathComponent })
        let removable = copies.filter { !kept.contains($0.lastPathComponent) }
        let order = removable.filter { !isSound($0) } + removable.filter(isSound)
        for url in order.prefix(copies.count - Self.limit) { try? FileManager.default.removeItem(at: url) }
    }

    /// Oldest first: the name starts with a monotonic UTC timestamp so a clock moving backwards can't outrank an older copy.
    func all() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter(Self.isCopy)
            .sorted { Self.sortKey($0) < Self.sortKey($1) }
            .map { folder.appendingPathComponent($0) }
    }

    /// Only files this type named are ever counted or deleted.
    private static func isCopy(_ name: String) -> Bool {
        name.range(of: #"^\d{4}-\d{2}-\d{2} \d{2}\.\d{2}\.\d{2}(-\d+)? [A-Za-z0-9.-]+\.plist$"#, options: .regularExpression) != nil
    }

    private static func sortKey(_ name: String) -> (String, Int, String) {
        let prefix = String(name.prefix(19))
        let rest = name.dropFirst(19)
        let suffix: Int
        if rest.first == "-", let space = rest.firstIndex(of: " "),
           let parsed = Int(rest[rest.index(after: rest.startIndex)..<space]) {
            suffix = parsed
        } else {
            suffix = 1
        }
        return (prefix, suffix, name)
    }

    private static func dateFormatter() -> DateFormatter {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return format
    }

    private func freeName(domain: String, now: Date) -> URL {
        let format = Self.dateFormatter()
        let candidate = format.string(from: now)
        let time: String
        if let latest = all().last?.lastPathComponent {
            let latestTime = String(latest.prefix(19))
            if candidate <= latestTime, let latestDate = format.date(from: latestTime) {
                time = format.string(from: latestDate.addingTimeInterval(1))
            } else {
                time = max(candidate, latestTime)
            }
        } else {
            time = candidate
        }
        var url = folder.appendingPathComponent("\(time) \(domain).plist"), number = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(time)-\(number) \(domain).plist")
            number += 1
        }
        return url
    }
}
