import AppKit
import Combine
import GlideCore
import SwiftUI

@MainActor
final class NoteShelf: NSObject, ObservableObject {
    typealias Filter = NoteCommand.PositionScope

    @Published private(set) var notes: [ClipNote] = []
    @Published var filter: Filter = .all {
        didSet { settleSelection() }
    }
    @Published var query = "" {
        didSet { settleSelection() }
    }
    @Published private(set) var selection = ShelfSelection()
    /// The one selected entry. Nil while several are selected, so that nothing about “the selected entry” picks one of them.
    var selectedID: UUID? {
        get { selection.single }
        set { selection = ShelfSelection(newValue) }
    }
    @Published var problem: String?
    @Published var copiedID: UUID?
    var onAttachToT3: (() -> Void)?
    let archive: NoteArchive
    private let studioMode: GlideStudioMode
    private let offscreen: Bool
    private let read: @MainActor (ClipNote.Kind) async throws -> NoteCapture.Contents
    /// Where a voice command copies a note to (the system clipboard; tests pass a private one).
    private let pasteboard: NSPasteboard
    private let allowsScreenSave: @MainActor () -> Bool
    /// What `read` follows when it takes a picture of the screen.
    private let rules: ScreenshotRules?
    private let frontApp: @MainActor () -> NSRunningApplication?
    private let permissions: PermissionsProviding?
    private var window: NSWindow?
    private var localizationCancellable: AnyCancellable?
    private var captureCancellable: AnyCancellable?
    #if DEBUG
    /// Runs after the last look at the expected entry, right before it is copied or shown. Only for commands with one.
    var beforeExpectedEffectForTesting: (@MainActor () async -> Void)?
    #endif

    /// - Parameter screenCapture: Without it the Shelf saves no pictures of the screen.
    convenience init(settings: AppSettings,
                     archive: NoteArchive = NoteArchive(),
                     screenCapture: PerceptionScreenCapture? = nil,
                     studioMode: GlideStudioMode? = nil,
                     permissions: PermissionsProviding? = nil,
                     offscreen: Bool = false,
                     frontApp: @escaping @MainActor () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication },
                     screenTarget: @escaping @MainActor () -> (id: CGDirectDisplayID, canvas: GlideCore.Canvas)? = { NoteCapture.defaultScreenTarget() }) {
        self.init(archive: archive, studioMode: studioMode, permissions: permissions, offscreen: offscreen,
                  rules: screenCapture?.rules, frontApp: frontApp,
                  allowsScreenSave: { settings.screenshotPolicy != .never }) {
            try await NoteCapture.read(
                $0,
                settings: settings,
                screenCapture: screenCapture,
                osVersion: { permissions?.osVersion ?? .current },
                hasScreenPermission: { permissions?.accessStatus(.screenRecording).isGranted ?? CGPreflightScreenCaptureAccess() },
                hasAccessibilityPermission: { permissions?.accessStatus(.accessibility).isGranted ?? AXIsProcessTrusted() },
                isAppControlDenied: { pid in
                    await ActuationAX.appControlDeniedAsync(pid: pid, osVersion: permissions?.osVersion ?? .current)
                },
                screenTarget: screenTarget
            )
        }
    }

    init(archive: NoteArchive,
         studioMode: GlideStudioMode? = nil,
         permissions: PermissionsProviding? = nil,
         offscreen: Bool = false,
         pasteboard: NSPasteboard = .general,
         rules: ScreenshotRules? = nil,
         frontApp: @escaping @MainActor () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication },
         allowsScreenSave: @escaping @MainActor () -> Bool = { true },
         read: @escaping @MainActor (ClipNote.Kind) async throws -> NoteCapture.Contents) {
        self.archive = archive
        self.studioMode = studioMode ?? .shared
        self.permissions = permissions
        self.offscreen = offscreen
        self.pasteboard = pasteboard
        self.rules = rules
        self.frontApp = frontApp
        self.allowsScreenSave = allowsScreenSave
        self.read = read
        super.init()
        captureCancellable = self.studioMode.$showNoteShelfInCapture
            .removeDuplicates()
            .sink { [weak self] allowed in
                self?.applyCaptureVisibility(allowed: allowed)
            }
    }

    var windowSharingTypeForTesting: NSWindow.SharingType? { window?.sharingType }
    var isWindowOpenForTesting: Bool { window != nil }

    func closeWindowForTesting() {
        window?.close()
    }

    /// Takes the window off screen without closing it, as hiding the app, minimizing or another display does.
    func orderOutWindowForTesting() {
        window?.orderOut(nil)
    }

    var visibleRows: [NoteArchive.ResolvedEntry] {
        NoteArchive.numbered(notes).filter { filter.includes($0.note) && $0.note.matches(query) }
    }

    var agentRows: [NoteArchive.ResolvedEntry] {
        NoteArchive.agentEntries(in: notes).filter { filter.includes($0.note) && $0.note.matches(query) }
    }

    var filtered: [ClipNote] { (visibleRows + agentRows).map(\.note) }

    /// The row in the detail pane. Nil while several are selected.
    func selection(in rows: [NoteArchive.ResolvedEntry],
                   agentRows: [NoteArchive.ResolvedEntry] = []) -> NoteArchive.ResolvedEntry? {
        guard !selection.isMultiple else { return nil }
        let combined = rows + agentRows
        return combined.first { $0.note.id == selectedID } ?? combined.first
    }

    var selected: ClipNote? { selection(in: visibleRows, agentRows: agentRows)?.note }

    // MARK: Selecting several entries

    private var visibleIDs: [UUID] { filtered.map(\.id) }

    /// Several selected entries, in the order of the list. Empty with one: that one has its own path (`remove(_: ClipNote)`).
    var severalSelected: [UUID] { selection.isMultiple ? visibleIDs.filter(selection.ids.contains) : [] }

    func toggleSelection(of id: UUID) { selection.toggle(id, in: visibleIDs) }

    func extendSelection(to id: UUID) { selection.extend(to: id, in: visibleIDs) }

    func selectAllVisible() { selection.selectAll(in: visibleIDs) }

    /// Back from several entries to one. False when there was nothing to clear.
    @discardableResult
    func clearSeveralSelected() -> Bool {
        guard selection.isMultiple else { return false }
        selection.collapse(in: visibleIDs)
        return true
    }

    func moveSelection(by delta: Int, extending: Bool) -> UUID? {
        selection.move(by: delta, extending: extending, in: visibleIDs)
    }

    /// After a filter or search change: what is no longer visible leaves a selection of several, so it can't be deleted
    /// unseen. A single selection stays, as the first row stands in for it.
    private func settleSelection() {
        if selection.isMultiple { selection.keep(visibleIDs) }
        if selection.ids.isEmpty { selectedID = filtered.first?.id }
    }

    private func approvalPositionLabel(_ row: NoteArchive.ResolvedEntry, scope: Filter) -> String {
        if scope == .all && row.position == row.typePosition { return String(row.position) }
        let key = row.note.hasImage ? "local_change.shelf.position_image" : "local_change.shelf.position_text"
        return L10n.format(key, String(row.position), String(row.typePosition))
    }

    // Capture before the nonactivating command bar hands focus back to the previous app. While the bar has the keyboard,
    // T3 may not say which field is focused: only then the action, which runs after the hand-back, looks again briefly.
    func bindActiveT3(t3: T3ShelfEnvironment? = nil) -> LocalCommandActions.NoteAction {
        let submitted = T3VoiceAction.submittedLook(environment: t3)
        return { command, approve in
            let recipient = try await T3VoiceAction.settledShelfRecipient(submitted, environment: t3)
            return try await self.perform(command, t3: t3, pinned: recipient, approve: approve)
        }
    }

    /// Prepares a Shelf command that is already typed for the entry it was made for. As in `bindActiveT3`, the look at T3
    /// is taken now, before the bar hands the focus back.
    func bindEntry(_ command: NoteCommand, t3: T3ShelfEnvironment? = nil) -> LocalCommandActions.EntryAction {
        guard case .draftT3(_, _, _, _, true) = command.withDestination else {
            return { entry, approve in try await self.perform(command, t3: t3, entry: entry, approve: approve) }
        }
        let submitted = T3VoiceAction.submittedLook(environment: t3)
        return { entry, approve in
            let recipient = try await T3VoiceAction.settledShelfRecipient(submitted, environment: t3)
            return try await self.perform(command, t3: t3, pinned: recipient, entry: entry, approve: approve)
        }
    }

    /// A paste that names no destination goes where the user worked (`target`): with T3 Code in front as in
    /// `bindActiveT3`, elsewhere into the field they worked in. T3 is looked at here, at the submit. `entry`, when given,
    /// is the only one that may be pasted (`perform`).
    func bindPaste(target: CommandTargetReading?, t3: T3ShelfEnvironment? = nil,
                   field: FieldPasteEnvironment? = nil, entry: ClipNote? = nil) -> LocalCommandActions.NoteAction {
        let paste = preparePaste(target: target, t3: t3, field: field)
        return { command, approve in try await paste(command, entry, approve) }
    }

    /// `bindPaste` for a command that isn't known yet: T3 is looked at now, at the submit, while the paste and its entry
    /// come with the call. `pinsWindow`: T3 Code must also still show the window of the submit, for a command that waited for
    /// the model.
    func preparePaste(target: CommandTargetReading?, t3: T3ShelfEnvironment? = nil, field: FieldPasteEnvironment? = nil,
                      pinsWindow: Bool = false) -> LocalCommandActions.PreparedPaste {
        let submitted = T3VoiceAction.submittedLook(environment: t3)
        return { command, entry, approve in
            let environment = field ?? FieldPasteEnvironment.live(permissions: self.permissions)
            guard environment.hasAccessibilityPermission() else {
                throw PermissionMissingError(.accessibility(appName: nil))
            }
            guard let place = try await target?.value(within: environment.placeLimit) else {
                // T3 in front only chooses the hint here: without the place nothing is pasted.
                throw submitted.read == .refused ? FieldPasteError.unknownPlace : .t3Hint(for: command)
            }
            if place.isT3 {
                let recipient = try await T3VoiceAction.settledShelfRecipient(submitted, environment: t3)
                guard place.isSameT3(as: recipient) == true else { throw FieldPasteError.t3Hint(for: command) }
                return try await self.perform(command, t3: t3, pinned: recipient, pinsWindow: pinsWindow, entry: entry,
                                              approve: approve)
            }
            return try await self.pasteIntoField(command, place: place, environment: environment, expected: entry,
                                                 approve: approve)
        }
    }

    /// The same for the conversation of T3 Code that is in front now (“do obecnego wątku w T3”): whatever comes in front
    /// later takes nothing. Nil when no T3 Code that could take a paste is in front, or its window isn't known.
    func prepareActiveT3(t3: T3ShelfEnvironment? = nil) -> LocalCommandActions.PreparedPaste? {
        let submitted = T3VoiceAction.submittedLook(environment: t3)
        switch submitted.read {
        case .ready(let recipient), .unreadable(let recipient):
            guard recipient.windowNumber != nil else { return nil }
        case .refused:
            return nil
        }
        return { command, entry, approve in
            guard case .draftT3(_, _, _, _, true) = command else { throw T3VoiceActionError.shelfFieldUnavailable }
            let recipient = try await T3VoiceAction.settledShelfRecipient(submitted, environment: t3)
            // Without its document nothing tells this conversation from the one the user may have opened meanwhile.
            guard recipient.documentID?.isEmpty == false else { throw T3VoiceActionError.shelfFieldUnavailable }
            return try await self.perform(command, t3: t3, pinned: recipient, pinsWindow: true, entry: entry, approve: approve)
        }
    }

    private func pasteIntoField(_ command: NoteCommand, place: CommandTarget, environment: FieldPasteEnvironment,
                                expected: ClipNote?, approve: Approval?) async throws -> String {
        guard case .paste(let position, let content, let scope) = command else { throw FieldPasteError.unknownPlace }
        let resolved = try await confirmedEntry(at: position, content: content, scope: scope, entry: expected)
        let note = resolved.note
        let payload: FieldPaste.Content
        let approvalDetails: String
        if note.hasImage {
            try FieldPaste.checkPlace(place, for: .image(Data(), captionSkipped: false))
            let raw = try? await archive.image(for: note.id, maxBytes: FieldPaste.maxImageBytes)
            try Task.checkCancellation()
            guard let raw, let png = try await FieldPaste.encodedPNG(from: raw) else { throw NoteError.missingImage }
            // The archive may have changed while the image was decoded off the main actor.
            guard try await confirmedEntry(at: position, content: content, scope: scope) == resolved else {
                throw NoteError.unreadable
            }
            let captionSkipped = content == .imageWithCaption
                || !note.caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            payload = .image(png, captionSkipped: captionSkipped)
            approvalDetails = L10n.tr(captionSkipped ? "local_change.image_caption_skipped" : "local_change.image")
        } else {
            let text = FieldPaste.pasteable(note.quote.isEmpty ? note.caption : note.quote)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw NoteError.empty }
            payload = .text(text)
            approvalDetails = text
            try FieldPaste.checkPlace(place, for: payload)
        }
        try await FieldPaste.settle(place, for: payload, environment: environment)
        if let approve {
            try await approve(L10n.format("local_change.shelf.here", approvalPositionLabel(resolved, scope: scope), approvalDetails))
            try Task.checkCancellation()
            guard try await confirmedEntry(at: position, content: content, scope: scope) == resolved else {
                throw NoteError.unreadable
            }
            // The card may have had the keyboard.
            try await FieldPaste.settle(place, for: payload, environment: environment)
        }
        return try await FieldPaste.paste(payload, into: place, environment: environment) {
            try await self.archive.prepareInsertion(resolved)
        }
    }

    typealias Approval = @MainActor (String) async throws -> Void

    /// Runs a voice or typed note command. Cancelling the calling task (Stop, a mode change) withdraws the
    /// right to act: the command throws `CancellationError` before its next effect, so a late answer from
    /// the archive or the capture never opens the window, copies or saves. Manual buttons use `copy`/`save`.
    /// With `entry` the command acts only while its number still names that entry, unchanged: checked again right before
    /// the effect. `show` and `save` name no entry and ignore it.
    /// `pinsWindow`: see `T3VoiceAction.shelfDraft`.
    func perform(_ command: NoteCommand, t3: T3ShelfEnvironment? = nil, pinned: T3ShelfRecipient? = nil,
                 pinsWindow: Bool = false, entry: ClipNote? = nil, approve: Approval? = nil) async throws -> String {
        try Task.checkCancellation()
        switch command {
        case .show:
            try await reload(select: selected?.id)
            try Task.checkCancellation()
            showWindow()
            return ""
        case .select(let position, let content, let scope):
            let resolved = try await confirmedEntry(at: position, content: content, scope: scope, entry: entry)
            try Task.checkCancellation()
            if entry == nil {
                try await reload(select: resolved.note.id)
            } else {
                // A refusal must leave the selection, the filter and the search alone, so the list is checked unpublished.
                #if DEBUG
                await beforeExpectedEffectForTesting?()
                #endif
                let entries = try await archive.list(requireComplete: true)
                try Task.checkCancellation()
                guard (try? NoteArchive.resolve(in: entries, at: position, content: content, scope: scope)) == resolved else {
                    throw NoteError.unreadable
                }
                publish(entries, select: resolved.note.id)
            }
            try Task.checkCancellation()
            guard (try? NoteArchive.resolve(in: notes, at: position, content: content, scope: scope)) == resolved,
                  selectedID == resolved.note.id else {
                throw NoteError.unreadable
            }
            showWindow()
            return ""
        case .copyLatest, .copyEntry:
            let (position, content, scope): (Int, NoteCommand.Content, NoteCommand.PositionScope)
            if case .copyEntry(let number, let kind, let entryScope) = command { (position, content, scope) = (number, kind, entryScope) }
            else { (position, content, scope) = (1, .entry, .all) }
            let resolved = try await confirmedEntry(at: position, content: content, scope: scope, entry: entry)
            let expected = entry == nil ? nil : resolved
            try Task.checkCancellation()
            if let approve {
                let stamp = pasteboard.changeCount
                let note = resolved.note
                let details = note.hasImage ? note.kind.name : (note.quote.isEmpty ? note.caption : note.quote)
                let positionLabel = approvalPositionLabel(resolved, scope: scope)
                try await approve(L10n.format("local_change.copy", positionLabel, details))
                guard try await confirmedEntry(at: position, content: content, scope: scope) == resolved else {
                    throw NoteError.unreadable
                }
                try await copy(note, to: pasteboard, expectedChangeCount: stamp, expected: expected)
            } else {
                try await copy(resolved.note, to: pasteboard, expected: expected)
            }
            return L10n.tr(resolved.position == 1 && scope == .all ? "notes.feedback.copied_latest" : "notes.feedback.copied_entry")
        case .paste:
            return try await perform(command.withDestination, t3: t3, pinned: pinned, pinsWindow: pinsWindow, entry: entry,
                                     approve: approve)
        case .draftT3(let newThread, let requested, let content, let requestedScope, let activeT3Only):
            let initial: T3ShelfRecipient?
            if activeT3Only {
                guard !newThread, let target = pinned ?? T3VoiceAction.activeShelfRecipient(environment: t3) else {
                    throw T3VoiceActionError.shelfFieldUnavailable
                }
                initial = target
            } else {
                initial = nil
            }
            let scope: Filter = requested == nil ? .all : requestedScope
            let position = try draftPosition(requested, scope: scope)
            var expected = window == nil ? nil : try NoteArchive.resolve(in: notes, at: position, content: content, scope: scope)
            if let entry {
                // From here `shelfDraft` holds on to this row up to the write itself (`prepareInsertion`).
                let row = try await archive.resolvedEntry(at: position, content: content, scope: scope)
                guard row.note == entry, expected == nil || expected == row else { throw NoteError.unreadable }
                expected = row
            }
            var approveInsertion: LocalCommandActions.Approval?
            if let approve {
                let row = try await archive.resolvedEntry(at: position, content: content, scope: scope)
                if let expected, row != expected { throw NoteError.unreadable }
                let note = row.note
                let details: String
                if note.hasImage {
                    details = content == .imageWithCaption
                        ? L10n.format("local_change.image_caption", note.caption) : L10n.tr("local_change.image")
                } else {
                    details = note.quote.isEmpty ? note.caption : note.quote
                }
                let key = newThread ? "local_change.shelf.new" : "local_change.shelf.current"
                let positionLabel = approvalPositionLabel(row, scope: scope)
                if !activeT3Only {
                    try await approve(L10n.tr(newThread ? "local_change.t3.new" : "local_change.t3.open"))
                    guard try draftPosition(requested, scope: scope) == position else { throw NoteError.unreadable }
                }
                expected = row
                approveInsertion = {
                    try await approve(L10n.format(key, positionLabel, details))
                    guard try self.draftPosition(requested, scope: scope) == position else { throw NoteError.unreadable }
                }
            }
            return try await T3VoiceAction.shelfDraft(from: archive, newThread: newThread,
                                                      position: position, expected: expected, content: content,
                                                      scope: scope, initialRecipient: initial, pinsWindow: pinsWindow,
                                                      environment: t3,
                                                      approveInsertion: approveInsertion)
        case .save(let kind, let caption):
            let target = frontApp(), version = rules?.version
            // An app the picture leaves out isn't named either: the name goes to the model with the entry (`ShelfInterpretation`).
            let isNamed = kind != .screen
                || target.flatMap { rules?.scope.shows(processID: $0.processIdentifier, bundleID: $0.bundleIdentifier) } ?? true
            let source = kind != .clipboard && isNamed && target?.processIdentifier != ProcessInfo.processInfo.processIdentifier
                ? target?.localizedName ?? "" : ""
            if kind == .text && caption.isEmpty { throw NoteError.empty }
            let captured = try await read(kind)
            try Task.checkCancellation()
            let note = ClipNote(kind: kind, source: source, caption: caption, quote: captured.quote,
                                hasImage: captured.jpeg != nil)
            if let approve {
                let details = [kind.name, captured.quote, caption].filter { !$0.isEmpty }.joined(separator: "\n")
                try await approve(L10n.format("local_change.save", details))
            }
            if kind == .screen && !allowsScreenSave() { throw NoteError.disabled }
            // Saving may wait for an answer. A switch changed meanwhile takes the picture away.
            if kind == .screen && rules?.version != version { throw ScreenshotRules.Refusal.changed }
            try await archive.save(note, image: captured.jpeg)
            if window != nil { try await reload(select: note.id) }
            return L10n.tr("notes.feedback.saved")
        }
    }

    /// A numbered command acts only on the entry the user can see under that number. While the Shelf is open
    /// (also hidden, minimized or on another display: only closing it clears `window` and `notes`), the
    /// list on screen and the archive on disk must give the same pair of numbers (global and per kind) for
    /// the same note; a change on disk since the list was read refuses instead of picking other data.
    /// A closed Shelf shows no numbers, so the archive alone decides. `entry`, when given, must be the one found.
    private func confirmedEntry(at position: Int, content: NoteCommand.Content, scope: NoteCommand.PositionScope,
                                entry: ClipNote? = nil) async throws -> NoteArchive.ResolvedEntry {
        let resolved = try await archive.resolvedEntry(at: position, content: content, scope: scope)
        if let entry, resolved.note != entry { throw NoteError.unreadable }
        if window != nil {
            guard (try? NoteArchive.resolve(in: notes, at: position, content: content, scope: scope)) == resolved else {
                throw NoteError.unreadable
            }
        }
        return resolved
    }

    /// The entries as the archive has them now, with the highlighted row while the Shelf is open. Throws when an entry can't
    /// be read, or when the open Shelf shows another list: its numbers would mean something else.
    func interpretationContents() async throws -> ShelfContents {
        let entries = try await archive.list(requireComplete: true)
        guard window != nil else { return ShelfContents(entries: entries, selectedID: nil) }
        guard NoteArchive.numbered(notes) == NoteArchive.numbered(entries) else { throw NoteError.unreadable }
        return ShelfContents(entries: entries, selectedID: selectedID == nil ? nil : selected?.id)
    }

    // Row numbers always refer to the unfiltered user list (or unfiltered list of the requested scope).
    // Agent entries live in their own group and never shift or substitute for user numbers.
    func draftPosition(_ requested: Int?, scope: NoteCommand.PositionScope = .all) throws -> Int {
        guard window != nil else { return requested ?? 1 }
        let userRows = NoteArchive.numbered(notes)
        guard !userRows.isEmpty else { throw NoteError.noNote }
        if let requested {
            _ = try NoteArchive.resolve(in: notes, at: requested, content: .entry, scope: scope)
            return requested
        }
        guard !selection.isMultiple else { throw NoteError.severalSelectedEntries }
        guard selectedID != nil, let id = selected?.id,
              let row = userRows.first(where: { $0.note.id == id }) else {
            throw NoteError.noSelectedEntry
        }
        return row.position
    }

    func reload(select id: UUID? = nil) async throws {
        let entries = try await archive.list()
        try Task.checkCancellation()
        publish(entries, select: id)
    }

    /// Without `id` a selection of several stays, less the entries that are gone.
    private func publish(_ entries: [ClipNote], select id: UUID?) {
        var several = id == nil && selection.isMultiple ? selection : ShelfSelection()
        several.keep(entries.map(\.id))
        notes = entries
        filter = .all
        query = ""
        copiedID = nil
        if several.ids.isEmpty {
            // Prefer the first user entry before falling back to the first agent entry (A1, A2, ...).
            selectedID = notes.first { $0.id == id }?.id ?? filtered.first?.id
        } else {
            selection = several
        }
    }

    func save(_ note: ClipNote) async throws {
        let previousFilter = filter
        let previousQuery = query
        try await archive.save(note)
        try await reload(select: note.id)
        if previousFilter.includes(note) { filter = previousFilter }
        if note.matches(previousQuery) { query = previousQuery }
    }

    func remove(_ note: ClipNote) async throws {
        try await archive.trash(note.id)
        notes.removeAll { $0.id == note.id }
        selectedID = filtered.first?.id
    }

    /// Moves exactly these entries to the Trash, whatever is selected by now. Those that fail stay on the list, selected,
    /// and `problem` says how many. An entry that is already gone counts as removed.
    func remove(_ ids: [UUID]) async {
        var removed: Set<UUID> = [], failed: Set<UUID> = []
        for id in ids {
            do {
                try await archive.trash(id)
                removed.insert(id)
            } catch {
                if await archive.contains(id) { failed.insert(id) } else { removed.insert(id) }
            }
        }
        let before = visibleIDs
        let start = before.firstIndex(where: removed.contains) ?? 0
        let neighbor = before[start...].first { !removed.contains($0) } ?? before[..<start].last
        notes.removeAll { removed.contains($0.id) }
        let stillSelected = failed.intersection(before)
        selection = stillSelected.isEmpty ? ShelfSelection(neighbor) : ShelfSelection(ids: stillSelected)
        if !failed.isEmpty { problem = L10n.plural("notes.error.trash_several", failed.count) }
    }

    /// A cancelled task (a voice command after Stop or a mode change) stops after the image has loaded,
    /// before the pasteboard is written. The button's own task is never cancelled, so it copies as before.
    /// With `expected` the entry must still be in the archive under the same number, unchanged, once the image has loaded,
    /// and any later change of the archive withdraws the one right to write (`NoteArchive.Insertion`).
    /// With `verifyCurrent` (manual copy in the Shelf detail view), only this entry's UUID and content are re-checked on disk
    /// without requiring the whole archive to be healthy or timestamps to be unique.
    func copy(_ note: ClipNote, to board: NSPasteboard = .general, expectedChangeCount: Int? = nil,
              expected: NoteArchive.ResolvedEntry? = nil, verifyCurrent: Bool = false) async throws {
        let image = note.hasImage ? try await archive.image(for: note.id) : nil
        var insertion: NoteArchive.Insertion?
        if let expected {
            insertion = try await archive.prepareInsertion(expected)
            #if DEBUG
            await beforeExpectedEffectForTesting?()
            #endif
        } else if verifyCurrent {
            insertion = try await archive.prepareInsertion(expectedNote: note)
            #if DEBUG
            await beforeExpectedEffectForTesting?()
            #endif
        }
        try Task.checkCancellation()
        if let expectedChangeCount, board.changeCount != expectedChangeCount { throw NoteError.copy }
        if let insertion {
            var failure: Error?
            let isCopied = insertion.perform {
                do { try NoteCapture.copy(note, image: image, to: board) } catch { failure = error }
                return failure == nil
            }
            if let failure { throw failure }
            guard isCopied else { throw NoteError.unreadable }
        } else {
            try NoteCapture.copy(note, image: image, to: board)
        }
        copiedID = note.id
    }

    private func applyCaptureVisibility(allowed: Bool) {
        guard let window else { return }
        let target: NSWindow.SharingType = allowed ? .readOnly : .none
        if window.sharingType != target {
            window.sharingType = target
        }
    }

    private func showWindow() {
        if window == nil {
            let frame = NSRect(x: 0, y: 0, width: 800, height: 526)
            let window = UIEditableWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                          backing: .buffered, defer: true)
            window.appearance = NSAppearance(named: .darkAqua)
            window.title = L10n.format("notes.window_title", Brand.name)
            localizationCancellable = AppLocalization.shared.$revision.sink { [weak self] _ in
                self?.window?.title = L10n.format("notes.window_title", Brand.name)
            }
            window.backgroundColor = SettingsTheme.nsCanvas
            window.isReleasedWhenClosed = false
            if !offscreen { window.collectionBehavior.insert(.moveToActiveSpace) }
            let host = NSHostingView(rootView: NoteShelfView(shelf: self))
            host.sizingOptions = [.minSize]
            window.contentView = host
            window.center()
            window.delegate = self
            self.window = window
        }
        applyCaptureVisibility(allowed: studioMode.showNoteShelfInCapture)
        if offscreen {
            window?.alphaValue = 0
            window?.ignoresMouseEvents = true
            window?.orderFrontRegardless()
        } else {
            if NSApp.isHidden { NSApp.unhide(nil) }
            NSApp.activate()
            if window?.isMiniaturized == true { window?.deminiaturize(nil) }
            window?.makeKeyAndOrderFront(nil)
        }
    }
}

extension NoteShelf: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        let closed = notification.object as? NSWindow ?? window
        window = nil
        notes = []
        selectedID = nil
        query = ""
        filter = .all
        if !NSApp.windows.contains(where: { $0 !== closed && $0.isVisible && $0.styleMask.contains(.titled) }) {
            UIActivation.yieldToPreviousApp()
        }
    }
}

struct NoteShelfView: View {
    static let minimumContentSize = CGSize(width: 656, height: 416)

    @ObservedObject var shelf: NoteShelf
    var hintHost: InWindowHintHost? = nil
    @State private var editing: ClipNote?
    @State private var deleting: ClipNote?
    /// The entries the open question is about, fixed when it opened. Kept afterwards: the closing alert still shows the count.
    @State private var deletingSeveral: [UUID] = []
    @State private var asksToDeleteSeveral = false
    @FocusState private var listFocused: Bool
    @ObservedObject private var l10n = AppLocalization.shared

    static func positionLabel(position: Int, typePosition: Int, hasImage: Bool, l10n: AppLocalization) -> String {
        hasImage
            ? l10n.format("notes.row.position_image", String(position), String(typePosition))
            : l10n.format("notes.row.position_text", String(position), String(typePosition))
    }

    static func agentPositionLabel(_ number: Int, l10n: AppLocalization) -> String {
        l10n.format("notes.row.agent_position", String(number))
    }

    static func agentAuthorLabel(_ note: ClipNote, l10n: AppLocalization) -> String {
        guard let author = note.agentAuthor, !author.isEmpty else { return l10n.tr("mcp.settings.unnamed") }
        return author
    }

    var body: some View {
        let visible = shelf.visibleRows
        let agents = shelf.agentRows
        let visibleIDs = (visible + agents).map(\.note.id)
        let selectedRow = shelf.selection(in: visible, agentRows: agents)
        HStack(spacing: 0) {
            sidebar(visible: visible, agents: agents, selectedIDs: shelf.selection.shown(in: visibleIDs)).frame(width: 266)
            Rectangle().fill(SettingsTheme.hairline).frame(width: 1)
            Group {
                if let selectedRow {
                    NoteDetail(shelf: shelf, row: selectedRow,
                               edit: { editing = selectedRow.note }, remove: { deleting = selectedRow.note })
                        .id(selectedRow.note.id)
                } else if shelf.selection.isMultiple {
                    severalSelected
                } else {
                    empty
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: Self.minimumContentSize.width, minHeight: Self.minimumContentSize.height)
        .background(SettingsTheme.canvas)
        .foregroundStyle(.white)
        .inWindowHintHost(host: hintHost)
        .environment(\.colorScheme, .dark)
        .followsLook()
        .sheet(item: $editing) { note in
            NoteEditor(shelf: shelf, draft: note)
        }
        .alert(l10n.tr("notes.alert.trash_title"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { note in
            Button(l10n.tr("notes.alert.cancel"), role: .cancel) {}
            Button(l10n.tr("notes.alert.trash_confirm"), role: .destructive) {
                Task {
                    do { try await shelf.remove(note) } catch { shelf.problem = error.localizedDescription }
                }
            }
        }
        .alert(l10n.plural("notes.alert.trash_several_title", deletingSeveral.count), isPresented: $asksToDeleteSeveral) {
            Button(l10n.tr("notes.alert.cancel"), role: .cancel) {}
            Button(l10n.tr("notes.alert.trash_confirm"), role: .destructive) {
                let ids = deletingSeveral
                Task { await shelf.remove(ids) }
            }
        }
        .alert(l10n.tr("notes.alert.error_title"), isPresented: Binding(get: { shelf.problem != nil }, set: { if !$0 { shelf.problem = nil } })) {
            Button(l10n.tr("notes.ok")) {}
        } message: { Text(shelf.problem ?? "") }
        .onChange(of: selectedRow?.note.id) { _, _ in shelf.copiedID = nil }
        .onChange(of: shelf.selection.ids.count) { old, new in
            guard new > 0, max(old, new) > 1 else { return }
            AccessibilityNotification.Announcement(l10n.plural("notes.selection.count", new)).post()
        }
        // ⌘A while typing goes to the text field, which is asked first.
        .onCommand(#selector(NSText.selectAll(_:))) { shelf.selectAllVisible() }
        .onExitCommand {
            if !shelf.clearSeveralSelected() { NSApp.keyWindow?.performClose(nil) }
        }
    }

    private func askToDeleteSeveral() {
        let ids = shelf.severalSelected
        guard !ids.isEmpty else { return }
        deletingSeveral = ids
        asksToDeleteSeveral = true
    }

    /// A click as in Finder: ⌘ adds or takes away, ⇧ selects a range, a plain one selects a single entry.
    private func pick(_ id: UUID) {
        let modifiers = NSEvent.modifierFlags
        if modifiers.contains(.shift) {
            shelf.extendSelection(to: id)
        } else if modifiers.contains(.command) {
            shelf.toggleSelection(of: id)
        } else {
            shelf.selectedID = id
        }
        listFocused = true
    }

    private var severalSelected: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 30)).foregroundStyle(Color.uiAccent)
                .accessibilityHidden(true)
            Text(l10n.plural("notes.selection.count", shelf.selection.ids.count))
                .font(.title3.weight(.semibold)).monospacedDigit()
            HStack(spacing: 10) {
                Button(l10n.tr("notes.selection.clear")) { shelf.clearSeveralSelected() }
                Button(role: .destructive, action: askToDeleteSeveral) {
                    Label(l10n.tr("notes.detail.delete_help"), systemImage: "trash")
                }
                // Only for the list: while typing, ⌘⌫ deletes text.
                .keyboardShortcut(listFocused ? KeyboardShortcut(.delete, modifiers: .command) : nil)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
        .padding(24)
    }

    private func sidebar(visible: [NoteArchive.ResolvedEntry], agents: [NoteArchive.ResolvedEntry], selectedIDs: Set<UUID>) -> some View {
        let totalVisible = visible.count + agents.count
        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 6) {
                Text(l10n.tr("notes.sidebar.title")).font(.system(size: 21, weight: .semibold)).fixedSize()
                Text("\(shelf.notes.count)").foregroundStyle(.secondary).monospacedDigit().fixedSize()
                Spacer(minLength: 0)
                if totalVisible > 1 {
                    Button {
                        shelf.selectAllVisible()
                        listFocused = true
                    } label: {
                        ViewThatFits(in: .horizontal) {
                            Text(l10n.tr("notes.selection.all")).fixedSize()
                            Image(systemName: "checklist")
                        }
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .frame(height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .layoutPriority(1)
                    .inWindowHint(l10n.tr("notes.selection.all_help"), edge: .bottom)
                    .accessibilityLabel(l10n.tr("notes.selection.all"))
                }
                Button { editing = ClipNote(kind: .text, source: "", caption: "") } label: {
                    Image(systemName: "square.and.pencil").font(.system(size: 15)).foregroundStyle(Color.uiAccent)
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("n")
                .inWindowHint(l10n.tr("notes.new.help"), edge: .bottom)
                .accessibilityLabel(l10n.tr("notes.new.a11y"))
            }
            .padding(.horizontal, 8)
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(l10n.tr("notes.search.placeholder"), text: $shelf.query)
                    .textFieldStyle(.plain)
                if !shelf.query.isEmpty {
                    Button { shelf.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel(l10n.tr("notes.search.clear_a11y"))
                }
            }
            .padding(9)
            .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 4)
            Picker(l10n.tr("notes.filter.a11y"), selection: $shelf.filter) {
                Text(l10n.tr("notes.filter.all")).tag(NoteShelf.Filter.all)
                Text(l10n.tr("notes.filter.images")).tag(NoteShelf.Filter.images)
                Text(l10n.tr("notes.filter.texts")).tag(NoteShelf.Filter.texts)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 4)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(visible, id: \.note.id) { row in
                            sidebarRow(row, isSelected: selectedIDs.contains(row.note.id))
                        }
                        if !agents.isEmpty {
                            if !visible.isEmpty {
                                Rectangle().fill(SettingsTheme.hairline).frame(height: 1)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .accessibilityHidden(true)
                            }
                            HStack(spacing: 6) {
                                Image(systemName: "link")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(SettingsTheme.inkSecondary)
                                    .accessibilityHidden(true)
                                Text(l10n.tr("notes.agent.group"))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(SettingsTheme.inkSecondary)
                                Text("\(agents.count)")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(SettingsTheme.inkSecondary)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.top, visible.isEmpty ? 2 : 0)
                            .padding(.bottom, 2)
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(.isHeader)
                            ForEach(agents, id: \.note.id) { row in
                                sidebarRow(row, isSelected: selectedIDs.contains(row.note.id))
                            }
                        }
                    }
                }
                .focusable()
                .focusEffectDisabled()
                .focused($listFocused)
                .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                    if let id = shelf.moveSelection(by: press.key == .upArrow ? -1 : 1,
                                                    extending: press.modifiers.contains(.shift)) {
                        proxy.scrollTo(id)
                    }
                    return .handled
                }
                // ⌫ arrives as U+007F, which isn't `.delete` (U+0008).
                .onKeyPress(keys: [.delete, "\u{7F}", .deleteForward], phases: .down) { _ in
                    guard shelf.selection.isMultiple else { return .ignored }
                    askToDeleteSeveral()
                    return .handled
                }
            }
            Label(l10n.tr("notes.local_only"), systemImage: "lock")
                .font(.system(size: 11)).foregroundStyle(.secondary).padding(.leading, 7)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12).padding(.vertical, 16)
        .background(SettingsTheme.sidebar)
    }

    private func sidebarRow(_ row: NoteArchive.ResolvedEntry, isSelected: Bool) -> some View {
        let note = row.note
        let isAgent = row.isFromAgent
        let badge = isAgent
            ? Self.agentPositionLabel(row.agentNumber ?? 1, l10n: l10n)
            : Self.positionLabel(position: row.position, typePosition: row.typePosition,
                                 hasImage: note.hasImage, l10n: l10n)
        let sourceLabel = isAgent
            ? Self.agentAuthorLabel(note, l10n: l10n)
            : (note.source.isEmpty ? note.kind.name : note.source)
        let symbol = isAgent ? "link" : note.kind.symbol
        return Button { pick(note.id) } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .foregroundStyle(isSelected ? Color.uiAccent : SettingsTheme.inkSecondary)
                    .frame(width: 30, height: 30)
                    .background(SettingsTheme.well, in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(badge)
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? Color.uiSoft : SettingsTheme.inkSecondary)
                        .lineLimit(1)
                    Text(note.title)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(2)
                    Text(sourceLabel)
                        .lineLimit(1)
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(isSelected ? SettingsTheme.rowActive : Color.clear,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                if isSelected && listFocused {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.uiAccent.opacity(0.6))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isAgent ? l10n.format("notes.agent.row_a11y", badge, note.title, sourceLabel) : "\(badge), \(note.title), \(sourceLabel)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction(named: l10n.tr(isSelected ? "notes.selection.remove_a11y" : "notes.selection.add_a11y")) {
            shelf.toggleSelection(of: note.id)
        }
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(systemName: shelf.notes.isEmpty ? "bookmark" : (shelf.query.isEmpty ? "line.3.horizontal.decrease.circle" : "magnifyingglass"))
                .font(.title2).foregroundStyle(Color.uiAccent)
            if shelf.notes.isEmpty {
                Text(l10n.tr("notes.empty.title")).font(.title3.weight(.semibold))
                Text(l10n.tr("notes.empty.subtitle")).foregroundStyle(.secondary)
                ForEach([l10n.tr("notes.empty.example1"), l10n.tr("notes.empty.example2"),
                         l10n.tr("notes.empty.example3"), l10n.tr("notes.empty.example4")], id: \.self) {
                    Text($0).font(.system(size: 13, weight: .medium))
                }
            } else {
                Text(l10n.tr("notes.empty.no_matches")).font(.headline)
                if shelf.filter != .all {
                    Button(l10n.tr("notes.empty.show_all")) {
                        shelf.filter = .all
                        shelf.query = ""
                    }
                } else {
                    Button(l10n.tr("notes.empty.clear_search")) { shelf.query = "" }
                }
            }
        }
        .padding(24)
    }
}

private struct NoteDetail: View {
    @ObservedObject var shelf: NoteShelf
    let row: NoteArchive.ResolvedEntry
    let edit: () -> Void
    let remove: () -> Void
    @State private var image: NSImage?
    @State private var missing = false
    @ObservedObject private var l10n = AppLocalization.shared

    private var note: ClipNote { row.note }

    private var hasCaption: Bool {
        !note.caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var positionLabel: String {
        if row.isFromAgent {
            return NoteShelfView.agentPositionLabel(row.agentNumber ?? 1, l10n: l10n)
        }
        return NoteShelfView.positionLabel(position: row.position, typePosition: row.typePosition,
                                           hasImage: note.hasImage, l10n: l10n)
    }

    private var authorLine: String {
        row.isFromAgent ? NoteShelfView.agentAuthorLabel(note, l10n: l10n) : note.source
    }

    private var captionActionTitle: String {
        hasCaption ? l10n.tr("notes.detail.edit_help") : l10n.tr("notes.detail.add_caption")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Label(row.isFromAgent ? l10n.tr("notes.agent.group") : note.kind.name,
                      systemImage: row.isFromAgent ? "link" : note.kind.symbol)
                    .foregroundStyle(row.isFromAgent ? Color.uiSoft : Color.uiAccent)
                    .lineLimit(1)
                Text("·")
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .accessibilityHidden(true)
                Text(positionLabel)
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if !note.hasImage && !row.isFromAgent {
                    Button(action: edit) { Image(systemName: "pencil") }
                        .inWindowHint(l10n.tr("notes.detail.edit_help"), edge: .bottom).accessibilityLabel(l10n.tr("notes.detail.edit_help"))
                }
                Button(action: remove) { Image(systemName: "trash") }
                    .inWindowHint(l10n.tr("notes.detail.delete_help"), edge: .bottom).accessibilityLabel(l10n.tr("notes.detail.delete_help"))
            }
            .buttonStyle(.borderless)
            .font(.system(size: 13, weight: .medium))
            GeometryReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if note.hasImage {
                            VStack(alignment: .leading, spacing: 10) {
                                if let image {
                                    Image(nsImage: image).resizable().scaledToFit()
                                        .frame(maxHeight: max(120, proxy.size.height - 96))
                                        .clipShape(RoundedRectangle(cornerRadius: 13))
                                        .accessibilityLabel(l10n.tr("notes.detail.image_a11y"))
                                } else if missing {
                                    Text(l10n.tr("notes.detail.image_unavailable")).foregroundStyle(.secondary)
                                } else { ProgressView() }
                                HStack(alignment: .top, spacing: 12) {
                                    if hasCaption {
                                        Text(note.caption).font(.system(size: 17, weight: .medium))
                                            .lineSpacing(3).textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    if let original = note.original {
                                        SettingsFooterText(l10n.format("notes.agent.original", original.format.name, String(original.width), String(original.height),
                                                                       Int64(original.bytes).formatted(.byteCount(style: .file).locale(l10n.language.locale))))
                                    }
                                    if !row.isFromAgent {
                                        Button(action: edit) {
                                            Label(captionActionTitle, systemImage: "pencil").fixedSize()
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .inWindowHint(captionActionTitle)
                                        .accessibilityLabel(captionActionTitle)
                                    }
                                    if !hasCaption {
                                        Spacer(minLength: 0)
                                    }
                                }
                            }
                        } else if !note.caption.isEmpty {
                            Text(note.caption).font(.system(size: 19, weight: .medium))
                                .lineSpacing(4).textSelection(.enabled)
                        }
                        if !note.quote.isEmpty {
                            Text(note.quote).textSelection(.enabled).lineSpacing(3)
                                .font(.system(size: 14))
                                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                                .background(SettingsTheme.card, in: RoundedRectangle(cornerRadius: 14))
                        }
                        Text([authorLine, note.created.formatted(.dateTime.day().month().year().hour().minute().locale(l10n.language.locale))]
                            .filter { !$0.isEmpty }.joined(separator: "  ·  "))
                            .font(.system(size: 12)).foregroundStyle(SettingsTheme.inkSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            HStack {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([shelf.archive.revealedFile(of: note)])
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Text(l10n.tr("notes.detail.reveal_finder")).fixedSize()
                        Image(systemName: "folder").frame(width: 24, height: 24)
                    }
                }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .accessibilityLabel(l10n.tr("notes.detail.reveal_finder"))
                .inWindowHint(l10n.tr("notes.detail.reveal_finder"))
                Spacer()
                // The command behind it knows only the user's own numbers.
                if note.hasImage, !row.isFromAgent, let attach = shelf.onAttachToT3 {
                    Button(action: attach) {
                        ViewThatFits(in: .horizontal) {
                            Label(l10n.tr("notes.detail.to_t3"), systemImage: "paperclip").fixedSize()
                            Image(systemName: "paperclip")
                        }
                    }
                    .accessibilityLabel(l10n.tr("notes.detail.to_t3"))
                    .inWindowHint(l10n.tr("notes.detail.to_t3_hint"))
                    .accessibilityHint(l10n.tr("notes.detail.to_t3_hint"))
                    .fixedSize()
                    .disabled(image == nil)
                }
                Button {
                    Task {
                        do { try await shelf.copy(note, verifyCurrent: true) } catch { shelf.problem = error.localizedDescription }
                    }
                } label: {
                    let done = shelf.copiedID == note.id
                    Label(l10n.tr(done ? "notes.detail.copied" : (note.original != nil ? "notes.agent.copy_preview" : note.hasImage ? "notes.detail.copy_image" : "notes.detail.copy_text")),
                          systemImage: done ? "checkmark" : "doc.on.doc")
                        .padding(.horizontal, 8)
                }
                .prominentAccentButton().controlSize(.large)
                .fixedSize()
            }
        }
        .padding(24)
        .task(id: note.id) {
            guard note.hasImage else { return }
            if let data = try? await shelf.archive.image(for: note.id), !Task.isCancelled {
                image = NSImage(data: data)
            }
            missing = image == nil
        }
    }
}

private struct NoteEditor: View {
    @ObservedObject var shelf: NoteShelf
    @State var draft: ClipNote
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var error: String?
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l10n.tr(draft.kind == .text ? "notes.editor.note_title" : "notes.editor.caption_title")).font(.headline)
            TextEditor(text: $draft.caption).focused($focused)
                .scrollContentBackground(.hidden).padding(10).frame(height: 140)
                .background(SettingsTheme.card, in: RoundedRectangle(cornerRadius: 12))
            if let error { SettingsFieldError(error) }
            HStack {
                Spacer()
                Button(l10n.tr("notes.editor.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(l10n.tr("notes.editor.save")) {
                    Task {
                        draft.caption = draft.caption.trimmingCharacters(in: .whitespacesAndNewlines)
                        do { try await shelf.save(draft); dismiss() } catch { self.error = error.localizedDescription }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .prominentAccentButton()
            }
        }
        .padding(22).frame(width: 430).background(SettingsTheme.canvas)
        .onAppear { focused = true }
    }
}
