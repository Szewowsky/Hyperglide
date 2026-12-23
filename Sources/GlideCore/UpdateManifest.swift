import Foundation

/// A release as Hyperglide compares it: the short version first, then the build. Previews all say 0.6.0 and only
/// the build (`CFBundleVersion`) grows, so the build decides between them.
public struct UpdateVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let shortVersion: [Int]
    public let build: Int

    /// nil for anything but digits and dots, or a build that isn't positive: a damaged number never looks newer.
    public init?(shortVersion: String, build: Int) {
        guard let numbers = Self.numbers(shortVersion), build > 0 else { return nil }
        self.shortVersion = numbers
        self.build = build
    }

    /// From `CFBundleShortVersionString` and `CFBundleVersion`.
    public init?(shortVersion: String, build: String) {
        guard let numbers = Self.numbers(build), numbers.count == 1 else { return nil }
        self.init(shortVersion: shortVersion, build: numbers[0])
    }

    /// "0.6.0"
    public var shortText: String { shortVersion.map(String.init).joined(separator: ".") }
    public var description: String { "\(shortText) (\(build))" }

    public static func == (a: Self, b: Self) -> Bool {
        a.build == b.build && !precedes(a.shortVersion, b.shortVersion) && !precedes(b.shortVersion, a.shortVersion)
    }

    public static func < (a: Self, b: Self) -> Bool {
        if precedes(a.shortVersion, b.shortVersion) { return true }
        if precedes(b.shortVersion, a.shortVersion) { return false }
        return a.build < b.build
    }

    public func hash(into hasher: inout Hasher) {
        // 0.6 equals 0.6.0, so trailing zeros can't count.
        hasher.combine(Array(shortVersion.reversed().drop { $0 == 0 }))
        hasher.combine(build)
    }

    /// "14.0" → [14, 0]; nil for an empty part, a sign, letters or a number no version uses.
    static func numbers(_ text: String) -> [Int]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count),
              parts.allSatisfy({ (1...9).contains($0.count) && $0.utf8.allSatisfy { (48...57).contains($0) } })
        else { return nil }
        return parts.compactMap { Int($0) }
    }

    /// Missing parts count as 0.
    static func precedes(_ a: [Int], _ b: [Int]) -> Bool {
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0, y = index < b.count ? b[index] : 0
            if x != y { return x < y }
        }
        return false
    }
}

/// Where updates may come from.
public enum UpdateSource {
    /// Built into every installed copy: moving this file, or renaming the repository, cuts older versions off.
    public static let manifestURL = URL(string: "https://raw.githubusercontent.com/Szewowsky/Hyperglide/main/updates/preview.json")!

    /// The manifest is a few hundred bytes and the disk image about 11 MB.
    public static let manifestLimit: Int64 = 64 * 1024
    public static let packageLimit: Int64 = 200 * 1024 * 1024

    /// HTTPS on GitHub's own hosts only. Asked for every address: the manifest, the package, the browser link and
    /// each redirect (a release download redirects to release-assets.githubusercontent.com).
    public static func isTrusted(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        return host == "github.com" || host.hasSuffix(".githubusercontent.com")
    }

    /// Only this repository's releases may be announced: GitHub hosts everyone's files, and a person may open the address.
    public static func isRelease(_ url: URL) -> Bool {
        isTrusted(url) && url.host?.lowercased() == "github.com" && url.path.hasPrefix("/Szewowsky/Hyperglide/releases/")
            && !url.pathComponents.contains { $0 == ".." || $0 == "." }
    }
}

/// `updates/preview.json`: the newest version, what changed and where its disk image is. Written by
/// `scripts/update_manifest.py`.
///
/// Unknown fields are ignored, so later versions can add some. A missing or odd field makes the whole file
/// invalid: nothing is offered then.
public struct UpdateManifest: Equatable, Sendable {
    /// Two or three short points in each language.
    public struct Notes: Equatable, Sendable {
        public let pl: [String]
        public let en: [String]
    }

    public enum Problem: Error, Equatable, Sendable {
        case notJSON
        case field(String)
    }

    public let version: UpdateVersion
    /// "0.6.0 Preview 8"
    public let displayVersion: String
    /// The disk image.
    public let url: URL
    /// 64 lowercase hex digits.
    public let sha256: String
    /// Exact size of the disk image in bytes.
    public let size: Int64
    public let minimumSystemVersion: [Int]
    public let notes: Notes
    /// The page with the full list of changes.
    public let releaseURL: URL

    private struct File: Decodable {
        struct Notes: Decodable {
            let pl: [String]
            let en: [String]
        }

        let shortVersion: String
        let build: Int
        let displayVersion: String
        let url: String
        let sha256: String
        let size: Int64
        let minimumSystemVersion: String
        let notes: Notes
        let releaseURL: String
    }

    public init(data: Data) throws {
        let file: File
        do {
            file = try JSONDecoder().decode(File.self, from: data)
        } catch let DecodingError.keyNotFound(key, _) {
            throw Problem.field(key.stringValue)
        } catch let DecodingError.typeMismatch(_, context), let DecodingError.valueNotFound(_, context) {
            throw context.codingPath.first.map { Problem.field($0.stringValue) } ?? Problem.notJSON
        } catch {
            throw Problem.notJSON
        }
        guard let version = UpdateVersion(shortVersion: file.shortVersion, build: file.build) else {
            throw Problem.field("shortVersion")
        }
        guard Self.isPlain(file.displayVersion, limit: 60) else { throw Problem.field("displayVersion") }
        let sha256 = file.sha256.lowercased()
        guard sha256.utf8.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw Problem.field("sha256")
        }
        guard (1...UpdateSource.packageLimit).contains(file.size) else { throw Problem.field("size") }
        guard let system = UpdateVersion.numbers(file.minimumSystemVersion) else { throw Problem.field("minimumSystemVersion") }
        // The script writes two or three points. Reading allows a few more, since installed copies can't be corrected.
        for points in [file.notes.pl, file.notes.en] {
            guard (1...6).contains(points.count), points.allSatisfy({ Self.isPlain($0, limit: 300) }) else {
                throw Problem.field("notes")
            }
        }
        self.version = version
        displayVersion = file.displayVersion
        url = try Self.address(file.url, field: "url")
        self.sha256 = sha256
        size = file.size
        minimumSystemVersion = system
        notes = Notes(pl: file.notes.pl, en: file.notes.en)
        releaseURL = try Self.address(file.releaseURL, field: "releaseURL")
    }

    private static func address(_ text: String, field: String) throws -> URL {
        guard let url = URL(string: text), UpdateSource.isRelease(url) else { throw Problem.field(field) }
        return url
    }

    /// Text for a small window: not blank, not endless, no line breaks or invisible direction marks.
    private static func isPlain(_ text: String, limit: Int) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.count <= limit
            && text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }
}
