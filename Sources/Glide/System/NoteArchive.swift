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

    var title: String {
        let body = caption.isEmpty ? quote : caption
        return body.split(whereSeparator: \.isNewline).first.map { String($0.prefix(120)) } ?? kind.name
    }

    func matches(_ search: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || [caption, quote, source, kind.name].contains { $0.localizedStandardContains(query) }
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

    var errorDescription: String? {
        switch self {
        case .noImages: L10n.tr("notes.error.no_images")
        case .noTexts: L10n.tr("notes.error.no_texts")
        case .noSelectedEntry: L10n.tr("notes.error.no_selected_entry")
        case .severalSelectedEntries: L10n.tr("notes.error.several_selected_entries")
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
    let root: URL
    private let files = FileManager.default
    /// Moves a folder to the macOS Trash. Tests pass their own.
    private let trashItem: @Sendable (URL) throws -> Void

    init(root: URL = URL.applicationSupportDirectory.appending(path: "Hyperglide/Notes"),
         trashItem: @escaping @Sendable (URL) throws -> Void = {
             try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
         }) {
        self.root = root
        self.trashItem = trashItem
    }

    nonisolated func directory(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

    func list(requireComplete: Bool = false) throws -> [ClipNote] {
        guard files.fileExists(atPath: root.path) else { return [] }
        let folders = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        return try folders.compactMap { folder -> ClipNote? in
            guard let id = UUID(uuidString: folder.lastPathComponent) else { return nil }
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("note.json")),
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
    }

    // Number first so a UI search and a spoken command always refer to the same entry.
    static func numbered(_ notes: [ClipNote]) -> [ResolvedEntry] {
        var images = 0
        return notes.enumerated().map { index, note in
            if note.hasImage { images += 1 }
            return ResolvedEntry(position: index + 1, typePosition: note.hasImage ? images : index + 1 - images, note: note)
        }
    }

    static func resolve(in entries: [ClipNote], at position: Int, content: NoteCommand.Content = .entry,
                        scope: NoteCommand.PositionScope = .all) throws -> ResolvedEntry {
        guard !entries.isEmpty else { throw NoteError.noNote }
        guard position > 0 else { throw NoteError.missingPosition }
        guard let match = numbered(entries).first(where: {
            scope.includes($0.note) && (scope == .all ? $0.position : $0.typePosition) == position
        }) else {
            if !entries.contains(where: scope.includes) {
                throw scope == .images ? NoteError.noImages : NoteError.noTexts
            }
            throw NoteError.missingPosition
        }
        guard !entries.contains(where: { $0.id != match.note.id && $0.created == match.note.created }) else {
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
        guard try resolvedEntry(at: expected.position) == expected else { throw NoteError.unreadable }
        pendingInsertion?.invalidate()
        let insertion = Insertion()
        pendingInsertion = insertion
        return insertion
    }

    /// A save from a cancelled task (Stop or a mode change during a voice command) writes nothing. It runs on
    /// the archive after the caller's last suspension point, so a write queued just before a cancel stops here.
    func save(_ note: ClipNote, image: Data? = nil) throws {
        try Task.checkCancellation()
        guard !note.caption.isEmpty || !note.quote.isEmpty || note.hasImage else { throw NoteError.empty }
        guard note.caption.utf8.count + note.quote.utf8.count <= 256_000,
              (image?.count ?? 0) <= 16_000_000 else { throw NoteError.tooLarge }
        let destination = directory(for: note.id)
        let json = try JSONEncoder().encode(note)
        if files.fileExists(atPath: destination.path) {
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
        try Data(contentsOf: directory(for: id).appendingPathComponent("image.jpg"))
    }

    /// Reads the archived image only after checking its file size, without loading oversized files into memory.
    func image(for id: UUID, maxBytes: Int) throws -> Data {
        let url = directory(for: id).appendingPathComponent("image.jpg")
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size > 0, size <= maxBytes else {
            throw NoteError.missingImage
        }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty, data.count <= maxBytes else { throw NoteError.missingImage }
        return data
    }

    func trash(_ id: UUID) throws {
        pendingInsertion?.invalidate()
        try trashItem(directory(for: id))
    }

    func contains(_ id: UUID) -> Bool { files.fileExists(atPath: directory(for: id).path) }
}
