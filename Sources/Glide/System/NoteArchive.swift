import CryptoKit
import Darwin
import Foundation
import os
import GlideCore

enum NoteCommand: Equatable, Sendable {
    enum Content: Equatable, Sendable { case entry, image, imageWithCaption, text }
    enum PositionScope: Hashable, Sendable {
        case all, images, texts

        /// What a command calls an entry of this kind, in the interface language.
        var spokenNoun: String {
            switch self {
            case .all: L10n.tr("notes.phrase.entry")
            case .images: L10n.tr("notes.phrase.image")
            case .texts: L10n.tr("notes.phrase.text")
            }
        }

        func includes(_ note: ClipNote) -> Bool {
            self == .all || (note.hasImage ? self == .images : self == .texts)
        }
    }

    case save(ClipNote.Kind, String)
    case show, copyLatest
    case select(Int, content: Content = .entry, scope: PositionScope = .all)
    case copyEntry(Int, content: Content = .entry, scope: PositionScope = .all)
    /// Names T3 Code. `activeT3Only` is the short form (“Wklej screen 4 do T3 Code”) or a full one that names the current
    /// thread: only the T3 already in front takes it. Without it (“… z półki do T3”, a new thread) Glide activates T3 itself.
    case draftT3(newThread: Bool, position: Int? = nil, content: Content = .entry,
                 scope: PositionScope = .all, activeT3Only: Bool = false)
    /// No destination named (“Wklej screen 4”, “Wklej screen 4 z półki”): the place where the user worked
    /// (`NoteShelf.bindPaste`).
    case paste(Int, content: Content = .entry, scope: PositionScope = .all)

    /// The command as T3 Code in front takes it: a paste that names no destination becomes the short form for it.
    var withDestination: NoteCommand {
        guard case .paste(let position, let content, let scope) = self else { return self }
        return .draftT3(newThread: false, position: position, content: content, scope: scope, activeT3Only: true)
    }
}

struct ClipNote: Codable, Equatable, Identifiable, Sendable {
    enum Origin: String, Codable, Sendable {
        case user
        case agent
    }

    /// The untouched file an agent added, kept beside `image.jpg`, its preview. Both are checked against this.
    struct Original: Codable, Equatable, Sendable {
        let format: ShelfImage.Format
        let width: Int
        let height: Int
        let bytes: Int
        /// SHA-256 in hex, as `previewDigest`.
        let digest: String
        let previewDigest: String
    }

    enum Kind: String, Codable, Sendable {
        case screen, selection, clipboard, text
        var name: String {
            switch self {
            case .screen: L10n.tr("notes.kind.screen")
            case .selection: L10n.tr("notes.kind.selection")
            case .clipboard: L10n.tr("notes.kind.clipboard")
            case .text: L10n.tr("notes.kind.text")
            }
        }
        var symbol: String {
            switch self {
            case .screen: "rectangle.dashed.badge.record"
            case .selection: "text.quote"
            case .clipboard: "clipboard"
            case .text: "note.text"
            }
        }
    }

    var id = UUID()
    var created = Date()
    let kind: Kind
    let source: String
    var caption: String
    var quote = ""
    var hasImage = false
    /// Nil in archives written before Preview 11 (treated as `.user`).
    var origin: Origin? = nil
    /// Displayable author derived from the MCP connection. Never supplied by tool arguments.
    var agentAuthor: String? = nil
    /// Persistent number inside the “From agents” group (A1, A2, ...).
    var agentNumber: Int? = nil
    /// Every image from an agent has one. The user's own never do.
    var original: Original? = nil

    // A prepared copy is tied to the exact UTF-8 bytes, including the spelling of composed characters.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.created == rhs.created && lhs.kind == rhs.kind && lhs.source == rhs.source
            && lhs.hasImage == rhs.hasImage && lhs.origin == rhs.origin && lhs.agentAuthor == rhs.agentAuthor
            && lhs.agentNumber == rhs.agentNumber && lhs.original == rhs.original && lhs.quote.utf8.elementsEqual(rhs.quote.utf8)
            && lhs.caption.utf8.elementsEqual(rhs.caption.utf8)
    }

    var isFromAgent: Bool { origin == .agent }

    var title: String {
        let body = caption.isEmpty ? quote : caption
        if let line = body.split(whereSeparator: \.isNewline).first { return String(line.prefix(120)) }
        return original.map { L10n.format("notes.agent.image", $0.format.name, String($0.width), String($0.height)) } ?? kind.name
    }

    func matches(_ search: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        var fields = [caption, quote, source, kind.name]
        if let agentAuthor { fields.append(agentAuthor) }
        if let agentNumber { fields.append("A\(agentNumber)") }
        return fields.contains { $0.localizedStandardContains(query) }
    }
}

enum NoteError: LocalizedError {
    case unreadable, textOnly, missingPosition, missingCaption
    case empty, restricted, noSelection, noClipboard, disabled, noScreenshot, noNote, tooLarge, missingImage, copy
    /// The Shelf holds no entry of the requested kind, so no number of that kind can exist.
    case noImages, noTexts
    /// The open Shelf has no selected row and the command gave no number.
    case noSelectedEntry
    /// Several rows are selected on the open Shelf and the command gave no number.
    case severalSelectedEntries
    /// Agent group limits (200 entries / 500 MiB) or insufficient disk space. Nothing was deleted or saved.
    case agentLimitEntries, agentLimitBytes, noDiskSpace, agentReadOnly

    var errorDescription: String? {
        switch self {
        case .noImages: L10n.tr("notes.error.no_images")
        case .noTexts: L10n.tr("notes.error.no_texts")
        case .noSelectedEntry: L10n.tr("notes.error.no_selected_entry")
        case .severalSelectedEntries: L10n.tr("notes.error.several_selected_entries")
        case .agentLimitEntries: L10n.tr("notes.error.agent_limit_entries")
        case .agentLimitBytes: L10n.tr("notes.error.agent_limit_bytes")
        case .noDiskSpace: L10n.tr("notes.error.no_disk_space")
        case .agentReadOnly: L10n.tr("notes.error.agent_read_only")
        case .missingPosition: L10n.tr("notes.error.position")
        case .missingCaption: L10n.tr("notes.error.missing_caption")
        case .unreadable: L10n.tr("notes.error.unreadable")
        case .textOnly: L10n.tr("notes.error.text_only")
        case .empty: L10n.tr("notes.error.empty")
        case .restricted: L10n.tr("notes.error.restricted")
        case .noSelection: L10n.tr("notes.error.no_selection")
        case .noClipboard: L10n.tr("notes.error.no_clipboard")
        case .disabled: L10n.tr("notes.error.disabled")
        case .noScreenshot: L10n.tr("notes.error.no_screenshot")
        case .noNote: L10n.tr("notes.error.no_note")
        case .tooLarge: L10n.tr("notes.error.too_large")
        case .missingImage: L10n.tr("notes.error.missing_image")
        case .copy: L10n.tr("notes.error.copy")
        }
    }
}

/// One private folder per note. The list reads text only. Publishing or removing a note is one move.
actor NoteArchive {
    struct AgentLimits: Equatable, Sendable {
        let maxEntries: Int
        let maxGroupBytes: Int64

        static let `default` = AgentLimits(
            maxEntries: MCPShelfLimits.maxAgentEntries,
            maxGroupBytes: MCPShelfLimits.maxAgentGroupBytes
        )
    }

    struct AgentUsage: Equatable, Sendable {
        let count: Int
        let bytes: Int64
        let maxNumber: Int
    }

    /// Upper bound for reading a single `note.json` (256 KiB user note worst-case JSON-escaped is ~1.5 MiB).
    static let maxNoteJSONBytes: Int64 = 2 * 1024 * 1024

    let root: URL
    let agentLimits: AgentLimits
    private let files = FileManager.default
    private let now: @Sendable () -> Date
    private let availableSpace: @Sendable (URL) -> Int64?
    private let writeFile: @Sendable (Data, URL) throws -> Void
    /// Moves a folder to the macOS Trash. Tests pass their own.
    private let trashItem: @Sendable (URL) throws -> Void

    init(root: URL = URL.applicationSupportDirectory.appending(path: "Hyperglide/Notes"),
         agentLimits: AgentLimits = .default,
         now: @escaping @Sendable () -> Date = { Date() },
         availableSpace: @escaping @Sendable (URL) -> Int64? = { NoteArchive.volumeAvailableBytes(for: $0) },
         writeFile: @escaping @Sendable (Data, URL) throws -> Void = { try NoteArchive.writePrivateFile($0, to: $1) },
         trashItem: @escaping @Sendable (URL) throws -> Void = {
             try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
         }) {
        self.root = root
        self.agentLimits = agentLimits
        self.now = now
        self.availableSpace = availableSpace
        self.writeFile = writeFile
        self.trashItem = trashItem
    }

    static func writePrivateFile(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var closeNeeded = true
        defer { if closeNeeded { close(fd) } }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if n == 0 {
                    throw POSIXError(.EIO)
                }
                written += n
            }
        }
        closeNeeded = false
        if close(fd) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func isOutOfSpace(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC) { return true }
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error, isOutOfSpace(underlying) {
            return true
        }
        return false
    }

    static func volumeAvailableBytes(for url: URL) -> Int64? {
        var current = url
        let fm = FileManager.default
        while !fm.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { return nil }
            current = parent
        }
        guard let values = try? current.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
              let capacity = values.volumeAvailableCapacity, capacity >= 0 else {
            return nil
        }
        return Int64(capacity)
    }

    nonisolated func directory(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

    func list(requireComplete: Bool = false) throws -> [ClipNote] {
        try list(requireComplete: requireComplete, checkPermit: { true })
    }

    private func list(requireComplete: Bool, checkPermit: () -> Bool) throws -> [ClipNote] {
        guard checkPermit() else { throw CancellationError() }
        guard try verifyRootDirectory() else { return [] }
        let folders = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        return try folders.compactMap { folder -> ClipNote? in
            guard checkPermit() else { throw CancellationError() }
            guard let id = UUID(uuidString: folder.lastPathComponent) else { return nil }
            guard let data = try? readVerifiedNoteJSON(from: folder),
                  let note = try? JSONDecoder().decode(ClipNote.self, from: data), note.id == id else {
                if requireComplete { throw NoteError.unreadable }
                return nil
            }
            return note
        }.sorted {
            // Equal dates get a fixed order (folder name) so two reads number them alike; `resolve` still
            // refuses to pick one of them, because the order between them means nothing to the user.
            $0.created != $1.created ? $0.created > $1.created : $0.id.uuidString < $1.id.uuidString
        }
    }

    struct ResolvedEntry: Equatable, Sendable {
        let position: Int
        let typePosition: Int
        let note: ClipNote
        var agentNumber: Int? = nil

        var isFromAgent: Bool { note.isFromAgent }
    }

    // Number only user entries first so a UI search, a spoken command and new agent entries never shift user numbers.
    static func numbered(_ notes: [ClipNote]) -> [ResolvedEntry] {
        var userIndex = 0
        var images = 0
        return notes.compactMap { note in
            guard !note.isFromAgent else { return nil }
            userIndex += 1
            if note.hasImage { images += 1 }
            return ResolvedEntry(position: userIndex, typePosition: note.hasImage ? images : userIndex - images, note: note)
        }
    }

    /// Separate “From agents” group with independent, collision-free positive A1, A2, ... numbering.
    static func agentEntries(in notes: [ClipNote]) -> [ResolvedEntry] {
        let agents = notes.filter(\.isFromAgent).sorted { lhs, rhs in
            let left = lhs.agentNumber.flatMap { $0 > 0 ? $0 : nil } ?? Int.max
            let right = rhs.agentNumber.flatMap { $0 > 0 ? $0 : nil } ?? Int.max
            if left != right { return left < right }
            if lhs.created != rhs.created { return lhs.created < rhs.created }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        var assigned = Set<Int>()
        var nextFallback = 1
        return agents.map { note in
            let number: Int
            if let explicit = note.agentNumber, explicit > 0, !assigned.contains(explicit) {
                number = explicit
            } else {
                while assigned.contains(nextFallback), nextFallback < Int.max {
                    nextFallback += 1
                }
                number = nextFallback
            }
            assigned.insert(number)
            return ResolvedEntry(position: 0, typePosition: 0, note: note, agentNumber: number)
        }
    }

    static func resolve(in entries: [ClipNote], at position: Int, content: NoteCommand.Content = .entry,
                        scope: NoteCommand.PositionScope = .all) throws -> ResolvedEntry {
        let userEntries = entries.filter { !$0.isFromAgent }
        guard !userEntries.isEmpty else { throw NoteError.noNote }
        guard position > 0 else { throw NoteError.missingPosition }
        guard let match = numbered(userEntries).first(where: {
            scope.includes($0.note) && (scope == .all ? $0.position : $0.typePosition) == position
        }) else {
            if !userEntries.contains(where: scope.includes) {
                throw scope == .images ? NoteError.noImages : NoteError.noTexts
            }
            throw NoteError.missingPosition
        }
        guard !userEntries.contains(where: { $0.id != match.note.id && $0.created == match.note.created }) else {
            throw NoteError.unreadable
        }
        if (content == .image || content == .imageWithCaption) && !match.note.hasImage { throw NoteError.missingImage }
        if content == .imageWithCaption && match.note.caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw NoteError.missingCaption
        }
        if content == .text && match.note.hasImage { throw NoteError.textOnly }
        return match
    }

    func resolvedEntry(at position: Int,
                       content: NoteCommand.Content = .entry,
                       scope: NoteCommand.PositionScope = .all) throws -> ResolvedEntry {
        let entries = try list(requireComplete: true)
        return try Self.resolve(in: entries, at: position, content: content, scope: scope)
    }

    /// Never substitute an older text for a missing, unreadable or image entry.
    func entry(at position: Int,
               content: NoteCommand.Content = .entry,
               scope: NoteCommand.PositionScope = .all) throws -> ClipNote {
        try resolvedEntry(at: position, content: content, scope: scope).note
    }

    // Serialize the start of one synchronous paste or AX write with edits, never the await for its result.
    struct Insertion: Sendable {
        private let pending = OSAllocatedUnfairLock(initialState: true)

        fileprivate func invalidate() { pending.withLock { $0 = false } }

        func perform(_ write: () -> Bool) -> Bool {
            pending.withLockUnchecked { valid in
                guard valid, !Task.isCancelled else { return false }
                valid = false
                return write()
            }
        }
    }

    private var pendingInsertion: Insertion?

    func prepareInsertion(_ expected: ResolvedEntry) throws -> Insertion {
        if expected.isFromAgent {
            let current = try agentEntry(id: expected.note.id)
            guard current == expected else { throw NoteError.unreadable }
        } else {
            guard try resolvedEntry(at: expected.position) == expected else { throw NoteError.unreadable }
        }
        pendingInsertion?.invalidate()
        let insertion = Insertion()
        pendingInsertion = insertion
        return insertion
    }

    /// Manual copy verification by UUID and content only: does not scan sibling folders or require unique timestamps.
    func prepareInsertion(expectedNote: ClipNote) throws -> Insertion {
        if expectedNote.isFromAgent {
            let current = try agentEntry(id: expectedNote.id)
            guard current.note == expectedNote else { throw NoteError.unreadable }
        } else {
            let current = try entry(byID: expectedNote.id)
            guard current == expectedNote else { throw NoteError.unreadable }
        }
        pendingInsertion?.invalidate()
        let insertion = Insertion()
        pendingInsertion = insertion
        return insertion
    }

    private func verifyRootDirectory() throws -> Bool {
        var info = stat()
        if lstat(root.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw NoteError.unreadable
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { throw NoteError.unreadable }
        return true
    }

    private func isDirectoryNoFollow(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// Keep each directory open while selecting its child. A replaced folder cannot redirect the file read.
    private func readVerifiedRegularFile(in folder: URL, name: String, maxBytes: Int64) throws -> Data {
        guard maxBytes > 0 else { throw NoteError.unreadable }
        let flags = O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC
        let rootFD = open(root.path, flags)
        guard rootFD >= 0 else { throw errno == ENOENT ? NoteError.noNote : .unreadable }
        defer { close(rootFD) }
        let folderFD = openat(rootFD, folder.lastPathComponent, flags)
        guard folderFD >= 0 else { throw errno == ENOENT ? NoteError.noNote : .unreadable }
        defer { close(folderFD) }
        let fd = openat(folderFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw NoteError.unreadable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1, info.st_size > 0,
              Int64(info.st_size) <= maxBytes else {
            throw NoteError.unreadable
        }
        let expectedLimit = Int(min(maxBytes, Int64(Int.max - 1)))
        var data = Data()
        data.reserveCapacity(min(Int(info.st_size), expectedLimit))
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw NoteError.unreadable
            }
            if n == 0 { break }
            if data.count + n > expectedLimit { throw NoteError.unreadable }
            data.append(buffer, count: n)
        }
        guard data.count == info.st_size else { throw NoteError.unreadable }
        return data
    }

    private func readVerifiedNoteJSON(from folder: URL) throws -> Data {
        try readVerifiedRegularFile(in: folder, name: "note.json", maxBytes: Self.maxNoteJSONBytes)
    }

    /// Recursively sums regular file sizes inside an entry folder without following symlinks.
    private func verifiedFolderBytes(_ folder: URL, checkPermit: () -> Bool) throws -> Int64 {
        guard checkPermit() else { throw CancellationError() }
        guard isDirectoryNoFollow(folder) else { throw NoteError.unreadable }
        var total: Int64 = 0
        guard let dir = opendir(folder.path) else { throw NoteError.unreadable }
        defer { closedir(dir) }
        while true {
            guard checkPermit() else { throw CancellationError() }
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 { throw NoteError.unreadable }
                break
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            let child = folder.appendingPathComponent(name)
            var info = stat()
            guard lstat(child.path, &info) == 0 else { throw NoteError.unreadable }
            let kind = info.st_mode & S_IFMT
            if kind == S_IFDIR {
                let sub = try verifiedFolderBytes(child, checkPermit: checkPermit)
                guard sub <= Int64.max - total else { throw NoteError.agentLimitBytes }
                total += sub
            } else if kind == S_IFREG {
                let size = Int64(info.st_size)
                guard info.st_nlink == 1 else { throw NoteError.unreadable }
                guard size >= 0, size <= Int64.max - total else { throw NoteError.agentLimitBytes }
                total += size
            } else {
                // Reject symlinks and special files inside agent folders.
                throw NoteError.unreadable
            }
        }
        return total
    }

    /// Reads one entry by UUID without following symlinks in root, folder or `note.json`, checking size before reading.
    func entry(byID id: UUID) throws -> ClipNote {
        let data = try readVerifiedNoteJSON(from: directory(for: id))
        guard let note = try? JSONDecoder().decode(ClipNote.self, from: data),
              note.id == id else {
            throw NoteError.unreadable
        }
        return note
    }

    func agentEntry(id: UUID) throws -> ResolvedEntry {
        let (note, _) = try verifiedAgentNote(id: id, expectedDigest: nil)
        return ResolvedEntry(position: 0, typePosition: 0, note: note, agentNumber: note.agentNumber)
    }

    private func verifiedAgentNote(id: UUID, expectedDigest: SHA256.Digest?) throws -> (ClipNote, SHA256.Digest) {
        let data = try readVerifiedNoteJSON(from: directory(for: id))
        let digest = SHA256.hash(data: data)
        if let expectedDigest, digest != expectedDigest {
            throw NoteError.unreadable
        }
        guard let note = try? JSONDecoder().decode(ClipNote.self, from: data),
              note.id == id,
              note.isFromAgent else {
            throw NoteError.unreadable
        }
        if let num = note.agentNumber, num <= 0 {
            throw NoteError.unreadable
        }
        if note.hasImage {
            _ = try verifiedPreview(of: note, maxBytes: MCPShelfLimits.maxPreviewBytes)
            _ = try verifiedOriginal(of: note)
        } else {
            guard !note.quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  note.quote.utf8.count <= MCPShelfLimits.maxTextBytes else {
                throw NoteError.unreadable
            }
        }
        return (note, digest)
    }

    private static func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func verifiedPreview(of note: ClipNote, maxBytes: Int) throws -> Data {
        let data = try readVerifiedRegularFile(in: directory(for: note.id), name: "image.jpg", maxBytes: Int64(maxBytes))
        guard let original = note.original, Self.hex(data) == original.previewDigest else { throw NoteError.unreadable }
        return data
    }

    private func verifiedOriginal(of note: ClipNote) throws -> Data {
        guard let original = note.original, original.bytes <= MCPShelfLimits.maxImageBytes else { throw NoteError.unreadable }
        let data = try readVerifiedRegularFile(in: directory(for: note.id), name: original.format.fileName, maxBytes: Int64(original.bytes))
        guard data.count == original.bytes, Self.hex(data) == original.digest else { throw NoteError.unreadable }
        return data
    }

    /// The exact bytes an agent added, for attaching as a file. Only by identifier: a number may mean another entry by then.
    func original(for id: UUID) throws -> (note: ClipNote, data: Data) {
        let (note, _) = try verifiedAgentNote(id: id, expectedDigest: nil)
        guard note.hasImage else { throw NoteError.missingImage }
        return (note, try verifiedOriginal(of: note))
    }

    /// What Finder should select for this entry.
    nonisolated func revealedFile(of note: ClipNote) -> URL {
        let folder = directory(for: note.id)
        return note.original.map { folder.appendingPathComponent($0.format.fileName) } ?? folder
    }

    func verifyAgentEntry(id: UUID, expectedDigest: SHA256.Digest? = nil) -> Bool {
        (try? verifiedAgentNote(id: id, expectedDigest: expectedDigest)) != nil
    }

    func agentGroupUsage() throws -> AgentUsage {
        try agentGroupUsage(checkPermit: { true })
    }

    private func agentGroupUsage(checkPermit: () -> Bool) throws -> AgentUsage {
        guard checkPermit() else { throw CancellationError() }
        guard try verifyRootDirectory() else {
            return AgentUsage(count: 0, bytes: 0, maxNumber: 0)
        }
        let folders = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        var count = 0
        var bytes: Int64 = 0
        var maxNumber = 0
        var usedNumbers = Set<Int>()
        for folder in folders {
            guard checkPermit() else { throw CancellationError() }
            guard let id = UUID(uuidString: folder.lastPathComponent) else { continue }
            let data = try readVerifiedNoteJSON(from: folder)
            guard let note = try? JSONDecoder().decode(ClipNote.self, from: data),
                  note.id == id else {
                throw NoteError.unreadable
            }
            if note.isFromAgent {
                if let explicit = note.agentNumber {
                    guard explicit > 0, usedNumbers.insert(explicit).inserted else {
                        throw NoteError.unreadable
                    }
                    maxNumber = max(maxNumber, explicit)
                }
                count += 1
                let folderBytes = try verifiedFolderBytes(folder, checkPermit: checkPermit)
                guard folderBytes <= Int64.max - bytes else { throw NoteError.agentLimitBytes }
                bytes += folderBytes
            }
        }
        return AgentUsage(count: count, bytes: bytes, maxNumber: maxNumber)
    }

    /// Saves a text entry authored by an MCP connection into the “From agents” group.
    /// Enforces 64 KiB text, 200 entries, 500 MiB total (including previews/attachments) and free disk space,
    /// without ever deleting existing entries. Checks `checkPermit` right before the atomic move commit.
    /// Does not invalidate `pendingInsertion` for user or existing agent entries.
    func saveAgentText(id: UUID = UUID(), text: String, author: String?,
                       checkPermit: () -> Bool = { true }) throws -> ClipNote {
        try saveAgentTextWithDigest(id: id, text: text, author: author, checkPermit: checkPermit).0
    }

    private func saveAgentTextWithDigest(id: UUID = UUID(), text: String, author: String?,
                                         checkPermit: () -> Bool = { true }) throws -> (ClipNote, SHA256.Digest) {
        guard checkPermit() else { throw CancellationError() }
        try Task.checkCancellation()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw NoteError.empty }
        guard text.utf8.count <= MCPShelfLimits.maxTextBytes else { throw NoteError.tooLarge }
        return try saveAgentEntry(id: id, files: [], checkPermit: checkPermit) { number in
            ClipNote(id: id, created: now(), kind: .text, source: author ?? "", caption: "",
                     quote: text, hasImage: false, origin: .agent, agentAuthor: author, agentNumber: number)
        }
    }

    /// The original byte for byte, and beside it the preview. The digest of the note covers both through `ClipNote.Original`.
    private func saveAgentImageWithDigest(_ data: Data, checked: ShelfImage.Checked, author: String?,
                                          checkPermit: () -> Bool) throws -> (ClipNote, SHA256.Digest) {
        guard checkPermit() else { throw CancellationError() }
        try Task.checkCancellation()
        let original = ClipNote.Original(format: checked.format, width: checked.width, height: checked.height, bytes: data.count,
                                         digest: Self.hex(data), previewDigest: Self.hex(checked.preview))
        let id = UUID()
        return try saveAgentEntry(id: id, files: [(original.format.fileName, data), ("image.jpg", checked.preview)], checkPermit: checkPermit) { number in
            ClipNote(id: id, created: now(), kind: .screen, source: author ?? "", caption: "", hasImage: true,
                     origin: .agent, agentAuthor: author, agentNumber: number, original: original)
        }
    }

    /// One new entry of the group, or nothing. The limits count every file in it.
    private func saveAgentEntry(id: UUID, files contents: [(name: String, data: Data)], checkPermit: () -> Bool,
                                make: (Int) -> ClipNote) throws -> (ClipNote, SHA256.Digest) {
        let destination = directory(for: id)
        var info = stat()
        if lstat(destination.path, &info) == 0 {
            throw NoteError.agentReadOnly
        }
        let usage = try agentGroupUsage(checkPermit: checkPermit)
        guard usage.count < agentLimits.maxEntries else { throw NoteError.agentLimitEntries }
        guard usage.maxNumber >= 0, usage.maxNumber < Int.max else { throw NoteError.unreadable }
        let note = make(usage.maxNumber + 1)
        let json = try JSONEncoder().encode(note)
        let entryBytes = Int64(json.count + contents.reduce(0) { $0 + $1.data.count })
        guard json.count <= Self.maxNoteJSONBytes, usage.bytes <= agentLimits.maxGroupBytes,
              entryBytes <= agentLimits.maxGroupBytes - usage.bytes else {
            throw NoteError.agentLimitBytes
        }
        guard let free = availableSpace(root), free >= entryBytes else {
            throw NoteError.noDiskSpace
        }
        guard checkPermit() else { throw CancellationError() }
        try Task.checkCancellation()
        let staging = root.appendingPathComponent(".\(UUID().uuidString)", isDirectory: true)
        let dirPermissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        do {
            try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: dirPermissions)
            try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: dirPermissions)
            defer { try? files.removeItem(at: staging) }
            for file in contents {
                try writeFile(file.data, staging.appendingPathComponent(file.name))
                guard checkPermit() else { throw CancellationError() }
            }
            try writeFile(json, staging.appendingPathComponent("note.json"))
            // Last check before committing: once moved, the caller always reports done with this UUID.
            guard checkPermit() else { throw CancellationError() }
            try Task.checkCancellation()
            try files.moveItem(at: staging, to: destination)
        } catch {
            if Self.isOutOfSpace(error) { throw NoteError.noDiskSpace }
            throw error
        }
        return (note, SHA256.hash(data: json))
    }

    /// A save from a cancelled task (Stop or a mode change during a voice command) writes nothing. It runs on
    /// the archive after the caller's last suspension point, so a write queued just before a cancel stops here.
    func save(_ note: ClipNote, image: Data? = nil) throws {
        try Task.checkCancellation()
        guard !note.isFromAgent else { throw NoteError.agentReadOnly }
        guard !note.caption.isEmpty || !note.quote.isEmpty || note.hasImage else { throw NoteError.empty }
        guard note.caption.utf8.count + note.quote.utf8.count <= 256_000,
              (image?.count ?? 0) <= 16_000_000 else { throw NoteError.tooLarge }
        _ = try verifyRootDirectory()
        let destination = directory(for: note.id)
        let json = try JSONEncoder().encode(note)
        guard json.count <= Self.maxNoteJSONBytes else { throw NoteError.tooLarge }
        if files.fileExists(atPath: destination.path) {
            guard try !entry(byID: note.id).isFromAgent else { throw NoteError.agentReadOnly }
            guard image == nil, !note.hasImage || files.fileExists(atPath: destination.appendingPathComponent("image.jpg").path)
            else { throw NoteError.missingImage }
            pendingInsertion?.invalidate()
            try json.write(to: destination.appendingPathComponent("note.json"), options: .atomic)
            return
        }
        guard note.hasImage == (image?.isEmpty == false) else { throw NoteError.missingImage }
        let staging = root.appendingPathComponent(".\(UUID().uuidString)", isDirectory: true)
        let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: permissions)
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: permissions)
        defer { try? files.removeItem(at: staging) }
        try json.write(to: staging.appendingPathComponent("note.json"))
        try image?.write(to: staging.appendingPathComponent("image.jpg"))
        pendingInsertion?.invalidate()
        try files.moveItem(at: staging, to: destination)
    }

    func image(for id: UUID) throws -> Data {
        try image(for: id, maxBytes: 16_000_000)
    }

    /// Reads the archived image only after checking its file size without following symlinks. Of an image from an agent this
    /// is the preview, and only the one saved with it.
    func image(for id: UUID, maxBytes: Int) throws -> Data {
        guard let note = try? entry(byID: id), note.hasImage else { throw NoteError.missingImage }
        if note.isFromAgent {
            guard (try? verifiedOriginal(of: note)) != nil,
                  let data = try? verifiedPreview(of: note, maxBytes: min(maxBytes, MCPShelfLimits.maxPreviewBytes)) else { throw NoteError.missingImage }
            return data
        }
        guard note.original == nil else { throw NoteError.missingImage }
        guard let data = try? readVerifiedRegularFile(in: directory(for: id), name: "image.jpg", maxBytes: Int64(maxBytes)) else {
            throw NoteError.missingImage
        }
        return data
    }

    func trash(_ id: UUID) throws {
        pendingInsertion?.invalidate()
        try trashItem(directory(for: id))
    }

    func contains(_ id: UUID) -> Bool { files.fileExists(atPath: directory(for: id).path) }
}

/// What an entry gives to a field of a skill.
enum SkillShelfMaterial: Equatable, Sendable {
    case text(String)
    /// The untouched original of an agent's picture, or the user's picture as the Shelf keeps it.
    case image(Data)

    /// To the last byte, also where two spellings look the same.
    func isSame(as other: SkillShelfMaterial) -> Bool {
        switch (self, other) {
        case (.text(let one), .text(let two)): one.utf8.elementsEqual(two.utf8)
        case (.image(let one), .image(let two)): one == two
        default: false
        }
    }
}

extension NoteArchive {
    /// Only by identifier, checked as for `shelf_get`. Nil when it isn't there, can't be verified or may not be read any more.
    func materialForSkill(id: UUID, checkPermit: @escaping @Sendable () -> Bool) async -> SkillShelfMaterial? {
        guard checkPermit(), let note = try? entry(byID: id) else { return nil }
        if note.hasImage {
            guard let data = note.isFromAgent ? try? original(for: id).data : try? image(for: id), checkPermit() else { return nil }
            return .image(data)
        }
        guard case .success(let entry) = await getForMCP(id: id, checkPermit: checkPermit), let text = entry.text else { return nil }
        return .text(text)
    }
}

// MARK: - MCP Shelf integration

extension NoteArchive: MCPShelfStore {
    func listForMCP(checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfList, MCPShelfError> {
        guard checkPermit() else { return .failure(.cancelled) }
        do {
            let usage = try agentGroupUsage(checkPermit: checkPermit)
            let all = try list(requireComplete: true, checkPermit: checkPermit)
            guard checkPermit() else { return .failure(.cancelled) }
            let userEntries = Self.numbered(all).map { row -> MCPShelfEntry in
                let note = row.note
                return MCPShelfEntry(
                    id: note.id, isFromAgent: false, type: note.hasImage ? "image" : "text",
                    author: nil,
                    position: row.position, typePosition: row.typePosition, agentNumber: nil,
                    created: note.created, byteSize: note.hasImage ? 0 : (note.quote.isEmpty ? note.caption : note.quote).utf8.count,
                    hasImage: note.hasImage
                )
            }
            let agentRows = Self.agentEntries(in: all).map { row -> MCPShelfEntry in
                let note = row.note
                return MCPShelfEntry(
                    id: note.id, isFromAgent: true, type: note.hasImage ? "image" : "text",
                    author: note.agentAuthor,
                    position: nil, typePosition: nil, agentNumber: row.agentNumber,
                    created: note.created, byteSize: note.original?.bytes ?? note.quote.utf8.count,
                    hasImage: note.hasImage
                )
            }
            guard checkPermit() else { return .failure(.cancelled) }
            return .success(MCPShelfList(
                entries: userEntries + agentRows,
                agentCount: usage.count,
                agentLimit: agentLimits.maxEntries,
                agentBytes: usage.bytes,
                agentBytesLimit: agentLimits.maxGroupBytes
            ))
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch {
            return .failure(.shelfUnreadable)
        }
    }

    func getForMCP(id: UUID, checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfEntry, MCPShelfError> {
        guard checkPermit() else { return .failure(.cancelled) }
        do {
            let note = try entry(byID: id)
            guard checkPermit() else { return .failure(.cancelled) }
            if note.isFromAgent {
                let row = try agentEntry(id: id)
                guard row.note == note else { return .failure(.unavailable) }
                let preview = note.hasImage ? try verifiedPreview(of: note, maxBytes: MCPShelfLimits.maxPreviewBytes) : nil
                guard checkPermit() else { return .failure(.cancelled) }
                return .success(MCPShelfEntry(
                    id: note.id, isFromAgent: true, type: note.hasImage ? "image" : "text",
                    author: note.agentAuthor,
                    position: nil, typePosition: nil, agentNumber: row.agentNumber,
                    created: note.created, byteSize: note.original?.bytes ?? note.quote.utf8.count,
                    text: note.hasImage ? nil : note.quote,
                    caption: note.caption.isEmpty ? nil : note.caption, hasImage: note.hasImage, preview: preview,
                    original: note.original.map {
                        MCPShelfOriginal(format: $0.format.rawValue, width: $0.width, height: $0.height, byteSize: $0.bytes)
                    }
                ))
            }
            let all = try list(requireComplete: true, checkPermit: checkPermit)
            guard checkPermit() else { return .failure(.cancelled) }
            guard let row = Self.numbered(all).first(where: { $0.note == note }) else { return .failure(.unavailable) }
            let body = note.quote.isEmpty ? note.caption : note.quote
            var preview: Data?
            if note.hasImage {
                let archived = try image(for: id)
                preview = await Task.detached(priority: .utility) { ShelfImage.readable(archived) }.value
                guard checkPermit() else { return .failure(.cancelled) }
                guard preview != nil else { return .failure(.unavailable) }
            }
            return .success(MCPShelfEntry(
                id: note.id, isFromAgent: false, type: note.hasImage ? "image" : "text",
                author: nil,
                position: row.position, typePosition: row.typePosition, agentNumber: nil,
                created: note.created, byteSize: note.hasImage ? 0 : body.utf8.count,
                text: note.hasImage ? nil : body,
                caption: note.caption.isEmpty ? nil : note.caption, hasImage: note.hasImage, preview: preview
            ))
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch NoteError.noNote {
            return .failure(.notFound)
        } catch {
            return .failure(.unavailable)
        }
    }

    func addAgentTextForMCP(text: String, author: String?,
                            checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfSaved, MCPShelfError> {
        saved { try saveAgentTextWithDigest(text: text, author: author, checkPermit: checkPermit) }
    }

    func addAgentImageForMCP(_ data: Data, author: String?,
                             checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfSaved, MCPShelfError> {
        // Decoding must not hold up the Shelf.
        let checked = await Task.detached(priority: .utility) { () -> Result<ShelfImage.Checked, Error> in
            Result { try ShelfImage.check(data, isAllowed: checkPermit) }
        }.value
        return saved { try saveAgentImageWithDigest(data, checked: checked.get(), author: author, checkPermit: checkPermit) }
    }

    private func saved(_ save: () throws -> (ClipNote, SHA256.Digest)) -> Result<MCPShelfSaved, MCPShelfError> {
        do {
            let (note, digest) = try save()
            return .success(MCPShelfSaved(id: note.id, digest: digest))
        } catch ShelfImage.Problem.invalid {
            return .failure(.imageInvalid)
        } catch ShelfImage.Problem.tooLarge {
            return .failure(.imageTooLarge)
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch NoteError.empty {
            return .failure(.empty)
        } catch NoteError.tooLarge {
            return .failure(.textTooLarge)
        } catch NoteError.agentLimitEntries, NoteError.agentLimitBytes, NoteError.noDiskSpace {
            return .failure(.shelfFull)
        } catch NoteError.unreadable {
            return .failure(.shelfUnreadable)
        } catch {
            if Self.isOutOfSpace(error) { return .failure(.shelfFull) }
            return .failure(.unavailable)
        }
    }

    func verifyAgentEntriesForMCP(ids: [UUID], expectedDigests: [UUID: SHA256.Digest],
                                  checkPermit: @escaping @Sendable () -> Bool) async -> Bool {
        guard checkPermit(), !ids.isEmpty else { return false }
        for id in ids {
            guard checkPermit(),
                  let expected = expectedDigests[id],
                  verifyAgentEntry(id: id, expectedDigest: expected) else {
                return false
            }
        }
        return checkPermit()
    }
}
