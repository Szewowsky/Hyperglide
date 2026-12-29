import AppKit
import Combine
import GlideCore
import SwiftUI

/// Draft state for creating or changing a standard Agent Skills `SKILL.md` document.
/// Exact reviewed bytes and local assignments are stored when advancing to `.review`
/// and cleared on any subsequent edit so approval always matches what the user reviewed.
struct SkillDraftState: Identifiable, Equatable {
    enum InputMode: String, CaseIterable, Identifiable {
        case form
        case raw
        var id: String { rawValue }
    }

    enum Step: Equatable {
        case edit
        case review
    }

    let id = UUID()
    /// The version being changed, exactly as it was read when editing began. Nil for a new skill.
    var base: SkillEditBase?
    /// The folder this draft came from. Its attachments are saved exactly as they were read.
    private(set) var imported: SkillImport?
    /// The agent's proposal this draft came from. It is saved or removed only through `question`.
    private(set) var proposal: SkillProposal?
    /// The user confirmed the local assignments for the version under review.
    var confirmsAssignments = false
    /// The last question about a proposal. Any change of the draft takes it away.
    var question: SkillProposalQuestion?
    /// Worked out once, because attachments can't change while a draft is open.
    private var attachments: SkillAttachmentReview?
    var mode: InputMode = .form {
        didSet { if mode != oldValue { invalidateReview() } }
    }
    var step: Step = .edit
    var name: String = "" {
        didSet { if name != oldValue { invalidateReview() } }
    }
    var description: String = "" {
        didSet { if description != oldValue { invalidateReview() } }
    }
    var instructions: String = "" {
        didSet { if instructions != oldValue { invalidateReview() } }
    }
    var rawMarkdown: String = "" {
        didSet { if rawMarkdown != oldValue { invalidateReview() } }
    }
    var requiredDataText: String = "" {
        didSet { if !requiredDataText.utf8.elementsEqual(oldValue.utf8) { invalidateReview() } }
    }
    var appsText: String = "" {
        didSet { if !appsText.utf8.elementsEqual(oldValue.utf8) { invalidateReview() } }
    }

    /// Exact UTF-8 markdown and parsed local assignments frozen during `advanceDraftToReview()`.
    var reviewedMarkdown: String?
    var reviewedAssignments: SkillLocalAssignments?
    /// What the reviewed bytes change in `base`.
    var comparison: SkillComparison?
    var errorMessage: String?

    init(
        name: String = "",
        description: String = "",
        instructions: String = "",
        rawMarkdown: String = "",
        requiredDataText: String = "",
        appsText: String = "",
        mode: InputMode = .form,
        step: Step = .edit
    ) {
        self.mode = mode
        self.step = step
        self.name = name
        self.description = description
        self.instructions = instructions
        self.rawMarkdown = rawMarkdown
        self.requiredDataText = requiredDataText
        self.appsText = appsText
    }

    /// Opens an existing version. The form appears only when it can give back the same bytes, so nothing in the file is lost.
    init(editing base: SkillEditBase) throws {
        let data = base.instruction ?? Data()
        let text = String(decoding: data, as: UTF8.self)
        guard Data(text.utf8) == data else { throw SkillDocumentError.invalidEncoding }
        let assignments = base.revision?.assignments ?? .empty
        self.init(name: base.name, rawMarkdown: text, requiredDataText: assignments.requiredData.joined(separator: ", "),
                  appsText: assignments.apps.joined(separator: ", "), mode: .raw)
        self.base = base
        fillFormIfLossless()
    }

    /// Opens a folder read from outside the library. Local assignments start empty: the folder has none, and those approved
    /// for another version don't pass to it.
    init(importing source: SkillImport) throws {
        let text = String(decoding: source.instruction, as: UTF8.self)
        guard Data(text.utf8) == source.instruction else { throw SkillDocumentError.invalidEncoding }
        self.init(name: source.name, rawMarkdown: text, mode: .raw)
        base = source.existing
        imported = source
        attachments = SkillAttachmentReview(files: source.files, base: source.existing)
        fillFormIfLossless()
    }

    /// Opens what an agent proposes. The local assignments are the approved ones, for the user to confirm again.
    init(reviewing proposal: SkillProposal, base: SkillEditBase?) throws {
        if let base {
            try self.init(editing: base)
        } else {
            self.init(name: proposal.name)
        }
        self.proposal = proposal
        guard let markdown = proposal.content.markdown else { return }
        mode = .raw
        rawMarkdown = markdown
        fillFormIfLossless()
    }

    /// The name of an existing, imported or proposed skill, which editing can't change.
    var fixedName: String? { imported?.name ?? base?.name ?? proposal?.name }

    var draftFiles: [String: Data]? { imported?.files ?? base?.files ?? (proposal == nil ? nil : [:]) }

    var isRemoval: Bool { proposal?.isRemoval == true }
    /// The approved assignments pass to the new version only with the user's word.
    var needsAssignmentConfirmation: Bool { proposal != nil && !isRemoval && base?.approved.map { $0.assignments != .empty } == true }

    /// Freezes what differs from the version in the library. A skill typed in from scratch has nothing to compare.
    func comparison(with markdown: String) throws -> SkillComparison? {
        if isRemoval, let base { return try SkillComparison(removing: base) }
        guard let files = draftFiles else { return nil }
        return try SkillComparison(base: base, files: files, markdown: markdown, attachments: attachments)
    }

    /// Switches an edited version between the form and the source, carrying the text over. Refuses when the form would drop something.
    mutating func switchEditing(to target: InputMode) throws {
        guard target != mode else { return }
        switch target {
        case .raw:
            rawMarkdown = try buildCandidateMarkdown()
            mode = .raw
        case .form:
            _ = try buildCandidateMarkdown()
            guard fillFormIfLossless() else { throw SkillEditingError.formWouldLoseContent }
        }
    }

    @discardableResult
    private mutating func fillFormIfLossless() -> Bool {
        guard let document = try? SkillDocument.parse(markdown: rawMarkdown, expectedFolderName: fixedName),
              let rebuilt = try? SkillDocument.buildMarkdown(name: document.name, description: document.description, instructions: document.body),
              Data(rebuilt.utf8) == Data(rawMarkdown.utf8) else { return false }
        description = document.description
        instructions = document.body
        mode = .form
        return true
    }

    /// Nothing the user typed would be lost by closing.
    var isPristine: Bool {
        if let imported {
            let text = mode == .raw ? rawMarkdown : (try? buildCandidateMarkdown())
            return text.map { Data($0.utf8) } == imported.instruction && parsedAssignments == .empty
        }
        if let proposed = proposal?.content.markdown {
            let text = mode == .raw ? rawMarkdown : (try? buildCandidateMarkdown())
            return text.map { Data($0.utf8) } == Data(proposed.utf8)
                && parsedAssignments.digest() == (base?.revision?.assignments ?? .empty).digest()
        }
        guard let base else {
            return [name, description, instructions, rawMarkdown, requiredDataText, appsText].allSatisfy(\.isEmpty)
        }
        let text = mode == .raw ? rawMarkdown : (try? buildCandidateMarkdown())
        return text.map { Data($0.utf8) } == (base.instruction ?? Data())
            && parsedAssignments.digest() == (base.revision?.assignments ?? .empty).digest()
    }

    var parsedAssignments: SkillLocalAssignments {
        SkillLocalAssignments(
            requiredData: SkillLocalAssignments.parseList(requiredDataText),
            apps: SkillLocalAssignments.parseList(appsText)
        )
    }

    private mutating func invalidateReview() {
        reviewedMarkdown = nil
        reviewedAssignments = nil
        comparison = nil
        errorMessage = nil
        confirmsAssignments = false
        question = nil
    }

    /// Builds and validates the candidate `SKILL.md` text without writing to disk or executing anything.
    func buildCandidateMarkdown() throws -> String {
        switch mode {
        case .form:
            return try SkillDocument.buildMarkdown(
                name: name,
                description: description,
                instructions: instructions
            )
        case .raw:
            _ = try SkillDocument.parse(markdown: rawMarkdown, expectedFolderName: fixedName)
            return rawMarkdown
        }
    }

    func hasReviewedExactBytes() -> Bool {
        guard step == .review,
              let reviewedMarkdown,
              let reviewedAssignments,
              let candidate = try? buildCandidateMarkdown() else {
            return false
        }
        return Data(candidate.utf8) == Data(reviewedMarkdown.utf8)
            && parsedAssignments.digest() == reviewedAssignments.digest()
    }
}

enum SkillEditingError: Error {
    case formWouldLoseContent
}

/// The exact version the user is asked to remove.
struct SkillRemoval: Identifiable, Equatable {
    let id = UUID()
    let base: SkillEditBase
}

/// Shared private window controller and state model for Hyperglide's local Agent Skills library.
/// Always requests `sharingType = .none` regardless of `GlideStudioMode` toggles (spec v6 §8).
/// Never executes skills, scripts, or external processes; selecting and searching only inspects entries.
@MainActor
final class SkillLibrary: NSObject, ObservableObject {
    enum LoadState: Equatable {
        case idle
        case loading
        case ready
        case failed(String)
    }

    @Published private(set) var items: [SkillLibraryEntry] = []
    @Published var query: String = "" {
        didSet { settleSelection() }
    }
    @Published var selectedName: String? {
        // A question about another skill is no longer the one on screen.
        didSet { if let removal, selectedEntry?.name != removal.base.name { self.removal = nil } }
    }
    @Published private(set) var loadState: LoadState = .idle
    @Published var draft: SkillDraftState? {
        didSet { proposalDraftChanged(from: oldValue) }
    }
    /// Waiting under "To review", oldest first.
    @Published private(set) var proposals: [SkillProposal] = []
    @Published var confirmsDiscard = false
    @Published var notice: String?
    /// The last change, removal or export that didn't go through.
    @Published var problem: String?
    /// The question that may still be answered. Setting nil withdraws it for good.
    @Published var removal: SkillRemoval? {
        didSet { showsRemovalAlert = removal != nil }
    }
    /// SwiftUI may close the alert before or after it runs the button. Closing alone neither confirms nor withdraws `removal`.
    @Published var showsRemovalAlert = false
    @Published var isSaving: Bool = false
    @Published private(set) var isChoosingFolder = false
    /// The folder being read for import. Nil again when the reading ends or the user gives up on it.
    @Published private(set) var readingImport: UUID?

    /// Nothing else may start while one of these is open.
    var isBusy: Bool { isSaving || isChoosingFolder || readingImport != nil || draft != nil || showsRemovalAlert }

    let store: SkillLibraryStore
    private let studioMode: GlideStudioMode
    private let offscreen: Bool
    let announce: @MainActor (String) -> Void
    private let yieldToPreviousApp: @MainActor () -> Void
    /// Nil without a way to point to a window. Then no button leads to a review.
    let review: SkillReviewWindow?
    private let chooseFolder: @MainActor (_ window: NSWindow?, _ skill: String) async -> URL?
    private let chooseImport: @MainActor (_ window: NSWindow?) async -> URL?
    private(set) var window: NSWindow?
    private var localizationCancellable: AnyCancellable?
    private var captureCancellables: Set<AnyCancellable> = []
    private var loadGeneration: Int = 0
    /// Ends the last question about a proposal.
    var questionTimeout: Task<Void, Never>?
    // Replaced by tests.
    var uptime: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var currentInput: @MainActor () -> DeliberateDecisionInput? = { NSApp?.currentEvent.map(DeliberateDecisionInput.init(event:)) }
    var isVoiceOverRunning: @MainActor () -> Bool = { NSWorkspace.shared.isVoiceOverEnabled }
    var sleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    static let defaultContentSize = NSSize(width: 800, height: 526)
    static let minimumContentSize = NSSize(width: 640, height: 420)

    init(
        store: SkillLibraryStore = SkillLibraryStore(),
        studioMode: GlideStudioMode? = nil,
        offscreen: Bool = false,
        reviewSetup: SkillReviewSetup? = nil,
        announce: @escaping @MainActor (String) -> Void = { AccessibilityNotification.Announcement($0).post() },
        yieldToPreviousApp: @escaping @MainActor () -> Void = { UIActivation.yieldToPreviousApp() },
        chooseFolder: @escaping @MainActor (_ window: NSWindow?, _ skill: String) async -> URL? = SkillLibrary.askForFolder,
        chooseImport: @escaping @MainActor (_ window: NSWindow?) async -> URL? = SkillLibrary.askForImport
    ) {
        review = reviewSetup.map {
            SkillReviewWindow(setup: $0, verify: { try await store.readVerified(name: $0) }, offscreen: offscreen,
                              announce: announce, yieldToPreviousApp: yieldToPreviousApp)
        }
        self.store = store
        self.studioMode = studioMode ?? .shared
        self.offscreen = offscreen
        self.announce = announce
        self.yieldToPreviousApp = yieldToPreviousApp
        self.chooseFolder = chooseFolder
        self.chooseImport = chooseImport
        super.init()
        observeStudioMode()
        proposals = store.inbox.proposals
        store.inbox.onChange = { [weak self] in self?.proposalsChanged(to: $0) }
    }

    /// Nothing opens by itself and nothing takes the focus. An open window only shows a new row.
    private func proposalsChanged(to new: [SkillProposal]) {
        let isNew = !Set(new.map(\.id)).isSubset(of: proposals.map(\.id))
        proposals = new
        if isNew, window != nil { announce(L10n.tr("skills.proposal.arrived")) }
        // While it is being saved, the library itself says how it ended.
        guard !isSaving, let open = draft?.proposal, !new.contains(open) else { return }
        discardDraft()
        report(SkillLibraryError.proposalWithdrawn)
    }

    private func observeStudioMode() {
        // Library is ALWAYS hidden from external recordings, even if any session toggle is turned on.
        studioMode.$showNoteShelfInCapture
            .merge(with: studioMode.$showConfirmationInCapture)
            .merge(with: studioMode.$showCommandBarInCapture)
            .merge(with: studioMode.$showOrbInCapture)
            .merge(with: studioMode.$showBubbleInCapture)
            .sink { [weak self] _ in
                self?.enforceHiddenSharingType()
            }
            .store(in: &captureCancellables)
    }

    var isWindowOpenForTesting: Bool { window != nil }
    var windowSharingTypeForTesting: NSWindow.SharingType? { window?.sharingType }
    var windowForTesting: NSWindow? { window }

    func closeWindowForTesting() {
        window?.close()
    }

    var visibleItems: [SkillLibraryEntry] {
        items.filter { $0.matches(query) }
    }

    var visibleProposals: [SkillProposal] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return proposals }
        return proposals.filter {
            ("/" + $0.name).localizedStandardContains(term) || SkillProposalText.author($0).localizedStandardContains(term)
        }
    }

    var selectedEntry: SkillLibraryEntry? {
        let visible = visibleItems
        if let selectedName, let match = visible.first(where: { $0.name == selectedName }) {
            return match
        }
        return visible.first
    }

    /// Selects a row to display its details. Never starts execution.
    func select(name: String?) {
        if name != selectedEntry?.name { clearMessages() }
        selectedName = name
    }

    /// Opens the private review of the selected approved version. Reads no window and starts nothing.
    func openReview() async {
        guard !isBusy, let review, let snapshot = selectedEntry?.snapshot, let window else { return }
        let current = try? await store.readVerified(name: snapshot.document.name)
        // Editing, removing or exporting may have started meanwhile.
        guard !isBusy, self.window === window, selectedEntry?.snapshot == snapshot else { return }
        guard current == snapshot else {
            await reload()
            return
        }
        review.open(snapshot)
    }

    /// Moves selection up or down within `visibleItems` using keyboard arrows.
    func moveSelection(by delta: Int) -> String? {
        let visible = visibleItems
        guard !visible.isEmpty else { return nil }
        guard let current = selectedName,
              let index = visible.firstIndex(where: { $0.name == current }) else {
            let next = visible[0].name
            selectedName = next
            return next
        }
        let target = max(0, min(visible.count - 1, index + delta))
        let name = visible[target].name
        if name != current { clearMessages() }
        selectedName = name
        return name
    }

    private func settleSelection() {
        let visible = visibleItems
        guard let selectedName else {
            self.selectedName = visible.first?.name
            return
        }
        if !visible.contains(where: { $0.name == selectedName }) {
            self.selectedName = visible.first?.name
        }
    }

    /// Opens the single shared private library window and reloads its verified list.
    func show() {
        ensureWindow()
        enforceHiddenSharingType()
        Task { await reload() }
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

    func reload(select preferredName: String? = nil) async {
        loadGeneration += 1
        let generation = loadGeneration
        loadState = .loading
        do {
            let loaded = try await store.list()
            guard generation == loadGeneration else { return }
            items = loaded
            loadState = .ready
            if let preferredName, loaded.contains(where: { $0.name == preferredName }) {
                selectedName = preferredName
            } else if let selectedName, loaded.contains(where: { $0.name == selectedName }) {
                self.selectedName = selectedName
            } else {
                selectedName = visibleItems.first?.name
            }
        } catch {
            guard generation == loadGeneration else { return }
            // Never keep stale rows visible alongside a list read error.
            items = []
            selectedName = nil
            loadState = .failed(Self.describe(error))
        }
    }

    func beginNewDraft() {
        guard !isBusy else { return }
        clearMessages()
        draft = SkillDraftState(mode: .form, step: .edit)
    }

    func cancelDraft() {
        guard !isSaving, let draft else { return }
        if draft.isPristine {
            discardDraft()
        } else {
            confirmsDiscard = true
        }
    }

    func discardDraft() {
        guard !isSaving else { return }
        confirmsDiscard = false
        draft = nil
    }

    /// Validates the draft locally, freezes exact reviewed bytes and assignments, and advances to review.
    @discardableResult
    func advanceDraftToReview() -> Bool {
        guard !isSaving, var current = draft else { return false }
        do {
            let candidate = try current.buildCandidateMarkdown()
            let assignments = current.parsedAssignments
            if let base = current.base, current.imported == nil, current.proposal == nil, base.isVerified, current.isPristine {
                throw SkillLibraryError.unchanged
            }
            current.comparison = try current.comparison(with: candidate)
            current.reviewedMarkdown = candidate
            current.reviewedAssignments = assignments
            current.errorMessage = nil
            current.step = .review
            draft = current
            return true
        } catch {
            current.reviewedMarkdown = nil
            current.reviewedAssignments = nil
            current.comparison = nil
            let message = Self.describe(error)
            current.errorMessage = message
            draft = current
            announce(message)
            return false
        }
    }

    func returnDraftToEdit() {
        guard !isSaving, var current = draft, !current.isRemoval else { return }
        current.step = .edit
        current.confirmsAssignments = false
        current.question = nil
        current.reviewedMarkdown = nil
        current.reviewedAssignments = nil
        current.comparison = nil
        current.errorMessage = nil
        draft = current
    }

    func setDraftMode(_ mode: SkillDraftState.InputMode) {
        guard !isSaving, var current = draft else { return }
        guard current.fixedName != nil else {
            draft?.mode = mode
            return
        }
        do {
            try current.switchEditing(to: mode)
        } catch {
            let message = Self.describe(error)
            current.errorMessage = message
            announce(message)
        }
        draft = current
    }

    // MARK: - Editing, removing and exporting the selected skill

    /// Reads the selected version again and opens it for editing. Nothing changes on disk until the review is approved.
    func beginEditing() async {
        guard let base = await readSelected() else { return }
        do { draft = try SkillDraftState(editing: base) }
        catch { report(error) }
    }

    /// Reads the selected version again and asks about removing exactly that one.
    func requestRemoval() async {
        guard let base = await readSelected() else { return }
        removal = SkillRemoval(base: base)
    }

    func confirmRemoval(_ request: SkillRemoval) async {
        // Only the open question about the skill on screen. An answer that comes after "Cancel" or another choice does nothing.
        guard removal == request, selectedEntry?.name == request.base.name else { return }
        removal = nil
        guard !isBusy else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            let erased = try await store.remove(base: request.base)
            await reload()
            let name = SkillDocument.markInvisibleCharacters(in: request.base.name)
            let message = L10n.format(erased ? "skills.notice.removed" : "skills.notice.removed_partly", name)
            notice = message
            announce(message)
        } catch {
            await reload()
            report(error)
        }
    }

    /// Exports the approved version on screen into a folder the user picks.
    func exportSelected() async {
        guard !isBusy, let entry = selectedEntry, entry.isVerified, let digest = entry.combinedDigest else { return }
        clearMessages()
        let opened = window
        isChoosingFolder = true
        let folder = await chooseFolder(window, entry.name)
        isChoosingFolder = false
        guard let folder, !isBusy, window === opened, selectedEntry?.name == entry.name else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            _ = try await store.export(name: entry.name, expectedDigest: digest, to: folder)
            let message = L10n.format("skills.notice.exported", entry.name,
                                      SkillDocument.markInvisibleCharacters(in: folder.lastPathComponent))
            notice = message
            announce(message)
        } catch {
            if Self.outdatesList(error) { await reload() }
            report(error)
        }
    }

    /// Reads a folder the user picks and opens its review. Nothing is saved, and nothing in the folder is run or changed.
    func importFolder() async {
        guard !isBusy else { return }
        clearMessages()
        let opened = window
        isChoosingFolder = true
        let folder = await chooseImport(window)
        isChoosingFolder = false
        guard let folder, !isBusy, window === opened else { return }
        let reading = UUID()
        readingImport = reading
        do {
            let source = try await store.readImport(from: folder)
            let opening = try await Task.detached(priority: .userInitiated) { try SkillDraftState(importing: source) }.value
            guard readingImport == reading else { return }
            readingImport = nil
            guard window === opened else { return }
            if let revision = source.identicalRevision {
                query = ""
                await reload(select: source.name)
                let message = L10n.format("skills.import.identical", source.name, String(revision))
                notice = message
                announce(message)
                return
            }
            draft = opening
            advanceDraftToReview()
        } catch {
            guard readingImport == reading else { return }
            readingImport = nil
            report(error)
        }
    }

    /// Gives up on a folder that is still being read. Its result is thrown away.
    func cancelImport() {
        readingImport = nil
    }

    private func readSelected() async -> SkillEditBase? {
        guard !isBusy, let entry = selectedEntry else { return nil }
        clearMessages()
        let opened = window
        isSaving = true
        defer { isSaving = false }
        do {
            let base = try await store.editBase(name: entry.name)
            // Closing the window meanwhile is a change of mind.
            guard window === opened, selectedEntry?.name == entry.name else { return nil }
            // Only what is on screen may be edited or removed.
            guard base.isVerified == entry.isVerified,
                  !entry.isVerified || base.anchor == entry.combinedDigest else { throw SkillLibraryError.changedUnderneath(entry.name) }
            if !entry.isVerified {
                let revision = base.revisionData.flatMap(SkillLibraryStore.decodeRevision)
                guard entry.revision == revision?.revision, entry.fileList.count == base.files.count,
                      entry.fileList.allSatisfy({ file in
                          guard let bytes = base.files[file.path], bytes.count == file.byteCount else { return false }
                          return file.sha256.isEmpty || file.sha256 == SkillFolderManifest.sha256Hex(bytes)
                      }) else { throw SkillLibraryError.changedUnderneath(entry.name) }
            }
            return base
        } catch {
            await reload()
            report(error)
            return nil
        }
    }

    /// The error says that what is on disk differs from the list on screen.
    private static func outdatesList(_ error: Error) -> Bool {
        switch error as? SkillLibraryError {
        case .verificationPending, .changedUnderneath, .integrityFailed, .notFound, .restoreFailed, .reapprovalNeeded, .exportCleanupFailed: true
        default: false
        }
    }

    func report(_ error: Error) {
        let message = Self.describe(error)
        problem = message
        announce(message)
    }

    func clearMessages() {
        notice = nil
        problem = nil
    }

    private static func askForImport(window: NSWindow?) async -> URL? {
        guard let window else { return nil }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.tr("skills.import.choose")
        panel.message = L10n.tr("skills.import.message")
        panel.sharingType = .none
        return await withCheckedContinuation { continuation in
            panel.beginSheetModal(for: window) { continuation.resume(returning: $0 == .OK ? panel.url : nil) }
        }
    }

    private static func askForFolder(window: NSWindow?, skill: String) async -> URL? {
        guard let window else { return nil }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.tr("skills.export.choose")
        panel.message = L10n.format("skills.export.message", skill)
        panel.sharingType = .none
        return await withCheckedContinuation { continuation in
            panel.beginSheetModal(for: window) { continuation.resume(returning: $0 == .OK ? panel.url : nil) }
        }
    }

    /// Approves the exact reviewed `SKILL.md` bytes and saves them as a new skill, or as the next revision of the edited one.
    /// Refuses approval without prior review of those exact bytes and assignments.
    /// Checks draft identity across `await` and blocks cancel/back while saving.
    @discardableResult
    func approveDraft() async -> Bool {
        // A proposal has a question of its own (`confirmProposal`).
        guard var current = draft, current.proposal == nil, !isSaving else { return false }
        guard current.hasReviewedExactBytes(), let reviewed = current.reviewedMarkdown,
              let reviewedAssignments = current.reviewedAssignments else {
            let message = L10n.tr("skills.error.review_required")
            current.errorMessage = message
            draft = current
            announce(message)
            return false
        }

        let draftID = current.id
        isSaving = true
        defer { isSaving = false }

        do {
            let snapshot: VerifiedSkillSnapshot
            if let source = current.imported {
                snapshot = try await store.approve(source, markdown: reviewed, assignments: reviewedAssignments)
            } else if let base = current.base {
                snapshot = try await store.update(base: base, markdown: reviewed, assignments: reviewedAssignments)
            } else {
                snapshot = try await store.approve(
                    markdown: reviewed,
                    author: SkillRevisionRecord.localAuthor,
                    assignments: reviewedAssignments
                )
            }
            if draft?.id == draftID {
                draft = nil
            }
            query = ""
            await reload(select: snapshot.document.name)
            let savedMessage = L10n.format("skills.notice.saved", snapshot.document.name, String(snapshot.revision.revision))
            notice = savedMessage
            announce(savedMessage)
            return true
        } catch {
            if var latest = draft, latest.id == draftID {
                let message = Self.describe(error)
                latest.errorMessage = message
                draft = latest
                announce(message)
                if Self.outdatesList(error) { await reload() }
            }
            return false
        }
    }

    static func displayAuthor(_ author: String) -> String {
        if author == SkillRevisionRecord.localAuthor {
            return L10n.tr("skills.detail.author_local")
        }
        return SkillDocument.markInvisibleCharacters(in: author)
    }

    private func ensureWindow() {
        if window != nil { return }
        let frame = NSRect(origin: .zero, size: Self.defaultContentSize)
        let window = UIEditableWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: true
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = SettingsTheme.nsCanvas
        window.titlebarAppearsTransparent = true
        window.contentMinSize = Self.minimumContentSize
        window.isReleasedWhenClosed = false
        window.sharingType = .none
        window.title = L10n.format("skills.window_title", Brand.name)
        localizationCancellable = AppLocalization.shared.$revision.sink { [weak self] _ in
            self?.window?.title = L10n.format("skills.window_title", Brand.name)
        }
        if !offscreen { window.collectionBehavior.insert(.moveToActiveSpace) }
        let host = NSHostingView(rootView: SkillLibraryView(library: self))
        host.sizingOptions = [.minSize]
        window.contentView = host
        window.center()
        window.delegate = self
        self.window = window
    }

    private func enforceHiddenSharingType() {
        guard let window else { return }
        if window.sharingType != .none {
            window.sharingType = .none
        }
    }

    static func describe(_ error: Error) -> String {
        if let libError = error as? SkillLibraryError {
            switch libError {
            case .invalidDocument(let docError):
                return describe(docError)
            case .nameConflict(let existing):
                return L10n.format("skills.error.name_conflict", existing)
            case .notFound(let name):
                return L10n.format("skills.error.not_found", name)
            case .integrityFailed(let issue):
                return describe(issue)
            case .writeFailed:
                return L10n.tr("skills.error.write_failed")
            case .verificationPending:
                return L10n.tr("skills.error.verification_pending")
            case .keychainWriteFailed:
                return L10n.tr("skills.error.keychain_write_failed")
            case .restoreFailed(let name):
                return L10n.format("skills.error.restore_failed", SkillDocument.markInvisibleCharacters(in: name))
            case .reapprovalNeeded(let name):
                return L10n.format("skills.error.reapproval_needed", SkillDocument.markInvisibleCharacters(in: name))
            case .changedUnderneath(let name):
                return L10n.format("skills.error.changed_underneath", SkillDocument.markInvisibleCharacters(in: name))
            case .unchanged:
                return L10n.tr("skills.error.unchanged")
            case .busy:
                return L10n.tr("skills.error.busy")
            case .deleteFailed:
                return L10n.tr("skills.error.delete_failed")
            case .exportConflict(let name):
                return L10n.format("skills.error.export_conflict", name)
            case .exportInsideLibrary:
                return L10n.tr("skills.error.export_inside_library")
            case .exportFailed:
                return L10n.tr("skills.error.export_failed")
            case .exportCleanupFailed:
                return L10n.tr("skills.error.export_cleanup_failed")
            case .proposalWithdrawn:
                return L10n.tr("skills.proposal.withdrawn")
            case .importMissingInstruction:
                return L10n.tr("skills.error.import_missing_instruction")
            case .importUnreadable(let path):
                return L10n.format("skills.error.import_unreadable", SkillDocument.markInvisibleCharacters(in: path))
            }
        }
        if error is SkillEditingError {
            return L10n.tr("skills.error.form_unavailable")
        }
        if let docError = error as? SkillDocumentError {
            switch docError {
            case .emptyDocument:
                return L10n.tr("skills.error.empty_document")
            case .instructionTooLarge(let bytes, let limit):
                return L10n.format("skills.error.instruction_too_large", String(limit), String(bytes))
            case .invalidEncoding:
                return L10n.tr("skills.error.invalid_encoding")
            case .missingFrontmatter:
                return L10n.tr("skills.error.missing_frontmatter")
            case .unclosedFrontmatter:
                return L10n.tr("skills.error.unclosed_frontmatter")
            case .malformedFrontmatterLine(let line):
                return L10n.format("skills.error.malformed_frontmatter", String(line))
            case .unsupportedYAML(let line):
                return L10n.format("skills.error.unsupported_yaml", String(line))
            case .duplicateFrontmatterKey(let key):
                return L10n.format("skills.error.duplicate_key", SkillDocument.markInvisibleCharacters(in: key))
            case .missingName:
                return L10n.tr("skills.error.missing_name")
            case .invalidName(let name):
                return L10n.format("skills.error.invalid_name", SkillDocument.markInvisibleCharacters(in: name))
            case .nameFolderMismatch(let declared, let folder):
                return L10n.format(
                    "skills.error.name_folder_mismatch",
                    SkillDocument.markInvisibleCharacters(in: declared),
                    SkillDocument.markInvisibleCharacters(in: folder)
                )
            case .missingDescription:
                return L10n.tr("skills.error.missing_description")
            case .descriptionTooLong(let length, let limit):
                return L10n.format("skills.error.description_too_long", String(length), String(limit))
            case .emptyBody:
                return L10n.tr("skills.error.empty_body")
            case .invalidRelativePath(let path):
                return L10n.format("skills.error.invalid_path", SkillDocument.markInvisibleCharacters(in: path))
            case .pathCollision(let a, let b):
                return L10n.format("skills.error.path_collision", SkillDocument.markInvisibleCharacters(in: a), SkillDocument.markInvisibleCharacters(in: b))
            case .tooManyFiles(let count, let limit):
                return L10n.format("skills.error.too_many_files", String(count), String(limit))
            case .folderTooLarge(let bytes, let limit):
                return L10n.format("skills.error.folder_too_large", String(bytes), String(limit))
            }
        }
        return L10n.tr("skills.load_failed")
    }

    static func describe(_ issue: SkillIntegrityIssue) -> String {
        switch issue {
        case .invalidDocument(let docError):
            return describe(docError)
        case .unsafeEntry(let path):
            return L10n.format("skills.issue.unsafe_entry", SkillDocument.markInvisibleCharacters(in: path))
        case .missingRevision:
            return L10n.tr("skills.issue.missing_revision")
        case .corruptRevision:
            return L10n.tr("skills.issue.corrupt_revision")
        case .keychainMissing:
            return L10n.tr("skills.issue.keychain_missing")
        case .keychainFailed(let status):
            return L10n.format("skills.issue.keychain_failed", String(status))
        case .digestMismatch:
            return L10n.tr("skills.issue.digest_mismatch")
        }
    }
}

extension SkillLibrary: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        let closed = notification.object as? NSWindow ?? window
        window = nil
        query = ""
        clearMessages()
        removal = nil
        cancelImport()
        if !isSaving { discardDraft() }
        guard !offscreen else { return }
        if !NSApp.windows.contains(where: { $0 !== closed && $0.isVisible && $0.styleMask.contains(.titled) }) {
            yieldToPreviousApp()
        }
    }
}

// MARK: - SwiftUI Views

struct SkillLibraryView: View {
    @ObservedObject var library: SkillLibrary
    var hintHost: InWindowHintHost? = nil
    @FocusState private var listFocused: Bool
    @State private var containerWidth: CGFloat = SkillLibrary.defaultContentSize.width
    @State private var hoveredName: String?
    @State private var showsLibrary = true
    @State private var showsProposals = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var l10n = AppLocalization.shared

    private var isCompact: Bool { containerWidth < 720 }

    var body: some View {
        let visible = library.visibleItems
        let selected = library.selectedEntry
        HStack(spacing: 0) {
            sidebar(visible: visible, selectedName: selected?.name)
                .frame(width: isCompact ? 230 : 266)
            Rectangle().fill(SettingsTheme.hairline).frame(width: 1)
            detailPane(selected: selected)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: SkillLibrary.minimumContentSize.width, minHeight: SkillLibrary.minimumContentSize.height)
        .background(SettingsTheme.canvas)
        .foregroundStyle(SettingsTheme.ink)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
            if abs(containerWidth - width) > 1 { containerWidth = width }
        }
        .inWindowHintHost(host: hintHost)
        .environment(\.colorScheme, .dark)
        .followsLook()
        .sheet(item: $library.draft) { _ in
            SkillDraftSheet(library: library)
                .interactiveDismissDisabled()
        }
        .alert(
            library.removal.map { l10n.format("skills.remove.title", SkillDocument.markInvisibleCharacters(in: $0.base.name)) } ?? "",
            isPresented: $library.showsRemovalAlert,
            presenting: library.removal
        ) { removal in
            Button(l10n.tr("skills.draft.cancel"), role: .cancel) { library.removal = nil }
            Button(l10n.tr("skills.remove.confirm"), role: .destructive) { Task { await library.confirmRemoval(removal) } }
        } message: { removal in
            Text(removalMessage(removal.base))
        }
        .onExitCommand {
            if library.draft != nil {
                library.cancelDraft()
            } else {
                NSApp.keyWindow?.performClose(nil)
            }
        }
    }

    private func removalMessage(_ base: SkillEditBase) -> String {
        let files = String(base.files.count)
        return base.isVerified
            ? l10n.format("skills.remove.message", String(base.revision?.revision ?? 0), files)
            : l10n.format("skills.remove.message_draft", files)
    }

    private func sidebar(visible: [SkillLibraryEntry], selectedName: String?) -> some View {
        let pending = library.visibleProposals
        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 6) {
                Text(l10n.tr("skills.sidebar.title"))
                    .font(.system(size: isCompact ? 18 : 21, weight: .semibold))
                    .tracking(-0.2)
                    .fixedSize()
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button { Task { await library.importFolder() } } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 15))
                        .foregroundStyle(Color.uiAccent)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("o")
                .disabled(library.isBusy)
                .inWindowHint(l10n.tr("skills.import.help"), edge: .bottom)
                .accessibilityLabel(l10n.tr("skills.import.button"))
                Button { library.beginNewDraft() } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 15))
                        .foregroundStyle(Color.uiAccent)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("n")
                .disabled(library.isBusy)
                .inWindowHint(l10n.tr("skills.add.help"), edge: .bottom)
                .accessibilityLabel(l10n.tr("skills.add.a11y"))
            }
            .padding(.horizontal, 8)

            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .accessibilityHidden(true)
                TextField(l10n.tr("skills.search.placeholder"), text: $library.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .accessibilityLabel(l10n.tr("skills.search.placeholder"))
                if !library.query.isEmpty {
                    Button { library.query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(SettingsTheme.inkSecondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(l10n.tr("skills.search.clear_a11y"))
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .background(SettingsTheme.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.horizontal, 4)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        // A search never makes what waits for the user disappear.
                        if !library.proposals.isEmpty {
                            groupHeader("skills.proposal.section", count: pending.count, of: library.proposals.count, expanded: $showsProposals)
                            if showsProposals { SkillProposalList(library: library, proposals: pending) }
                            if pending.isEmpty {
                                Button(l10n.tr("skills.proposal.show_all")) { library.query = "" }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color.uiAccent)
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: 24)
                            }
                        }
                        if !visible.isEmpty {
                            groupHeader("skills.proposal.library", count: visible.count, expanded: $showsLibrary)
                        }
                        ForEach(showsLibrary ? visible : []) { entry in
                            let isSelected = entry.name == selectedName
                            let isHovered = hoveredName == entry.name
                            Button {
                                library.select(name: entry.name)
                                listFocused = true
                            } label: {
                                skillRow(entry, isSelected: isSelected, isHovered: isHovered)
                            }
                            .id(entry.name)
                            .buttonStyle(.plain)
                            .onHover { inside in
                                withAnimation(reduceMotion ? nil : SettingsTheme.hoverSpring) {
                                    if inside { hoveredName = entry.name } else if hoveredName == entry.name { hoveredName = nil }
                                }
                            }
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                }
                .focusable()
                .focusEffectDisabled()
                .focused($listFocused)
                .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                    guard showsLibrary else { return .ignored }
                    if let name = library.moveSelection(by: press.key == .upArrow ? -1 : 1) {
                        proxy.scrollTo(name)
                    }
                    return .handled
                }
            }
            .onChange(of: library.query) {
                if !library.query.isEmpty { showsLibrary = true; showsProposals = true }
            }

            VStack(alignment: .leading, spacing: 6) {
                Label(l10n.tr("skills.badge.hidden_capture"), systemImage: "eye.slash.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                Label(l10n.tr("skills.local_only"), systemImage: "lock")
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsTheme.inkSecondary)
            }
            .padding(.horizontal, 6)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 16)
        .background(SettingsTheme.sidebar)
    }

    private func groupHeader(_ key: String, count: Int, of all: Int? = nil, expanded: Binding<Bool>) -> some View {
        let title = l10n.tr(key)
        let count = if let all, all != count { l10n.format("skills.group.count_of", String(count), String(all)) } else { String(count) }
        return Button { expanded.wrappedValue.toggle() } label: {
            HStack(spacing: 6) {
                Text(title)
                Spacer()
                Text(verbatim: count).monospacedDigit()
                Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 12)
            }
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(SettingsTheme.inkSecondary)
            .padding(.horizontal, 10)
            .frame(minHeight: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) (\(count))")
        .accessibilityValue(l10n.tr(expanded.wrappedValue ? "skills.group.expanded" : "skills.group.collapsed"))
        .accessibilityAddTraits(.isHeader)
    }

    private func skillRow(_ entry: SkillLibraryEntry, isSelected: Bool, isHovered: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: entry.isVerified ? "doc.text" : "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(entry.isVerified ? (isSelected ? Color.uiAccent : SettingsTheme.inkSecondary) : Color.uiNotice)
                .frame(width: 28, height: 28)
                .background(SettingsTheme.well, in: Circle())
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(SkillDocument.markInvisibleCharacters(in: entry.name))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(SettingsTheme.ink)
                        .lineLimit(1)
                    if !entry.isVerified {
                        SettingsBadgePill(text: l10n.tr("skills.status.draft"), tone: .warning)
                    }
                }
                Text("/\(SkillDocument.markInvisibleCharacters(in: entry.name))")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            isSelected ? SettingsTheme.rowActive : (isHovered ? SettingsTheme.rowHover : Color.clear),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay {
            if isSelected && listFocused {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.uiAccent, lineWidth: 1.5)
            }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func detailPane(selected: SkillLibraryEntry?) -> some View {
        switch library.loadState {
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)
                Text(l10n.tr("skills.loading"))
                    .font(.system(size: 13))
                    .foregroundStyle(SettingsTheme.inkSecondary)
            }
            .padding(24)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 14) {
                SkillMessages(library: library)
                Label(l10n.tr("skills.load_failed"), systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.red)
                Text(message)
                    .font(.system(size: 12.5))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(l10n.tr("skills.refresh.button")) {
                    Task { await library.reload() }
                }
                .buttonStyle(.bordered)
            }
            .padding(24)
        case .idle, .ready:
            if let selected {
                SkillDetailView(library: library, entry: selected, compact: isCompact, listFocused: listFocused)
                    .id(selected.name)
            } else {
                emptyState
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 14) {
            SkillMessages(library: library)
            Image(systemName: library.items.isEmpty ? "doc.text" : "magnifyingglass")
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(Color.uiAccent)
                .accessibilityHidden(true)

            if let proposal = library.visibleProposals.first {
                Text(l10n.tr("skills.proposal.section"))
                    .font(.system(size: 18, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(l10n.format("skills.proposal.row.a11y", SkillProposalText.kind(proposal), proposal.name, SkillProposalText.author(proposal)))
                    .fixedSize(horizontal: false, vertical: true)
                Button(l10n.tr("skills.proposal.open")) { Task { await library.openProposal(proposal.id) } }
                    .prominentAccentButton()
                    .disabled(library.isBusy)
            } else if library.items.isEmpty && library.query.isEmpty {
                Text(l10n.tr("skills.empty.title"))
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                    .accessibilityAddTraits(.isHeader)
                Text(l10n.tr("skills.empty.subtitle"))
                    .font(.system(size: 13))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button(l10n.tr("skills.add.button")) {
                        library.beginNewDraft()
                    }
                    .prominentAccentButton()
                    Button(l10n.tr("skills.import.button")) {
                        Task { await library.importFolder() }
                    }
                    .buttonStyle(.bordered)
                }
                .controlSize(.large)
                .disabled(library.isBusy)
                .padding(.top, 4)
            } else {
                Text(l10n.tr("skills.empty.no_matches"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                Button(l10n.tr("skills.empty.clear_search")) {
                    library.query = ""
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: 420, alignment: .leading)
        .padding(28)
    }
}

private struct SkillMessages: View {
    @ObservedObject var library: SkillLibrary

    var body: some View {
        if library.readingImport != nil { SkillImportProgress(library: library) }
        if let notice = library.notice { SkillMessageCard(text: notice, isProblem: false) }
        if let problem = library.problem { SkillMessageCard(text: problem, isProblem: true) }
    }
}

private struct SkillDetailView: View {
    @ObservedObject var library: SkillLibrary
    let entry: SkillLibraryEntry
    let compact: Bool
    let listFocused: Bool
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header

                actions
                SkillMessages(library: library)

                if case .draft(let issue) = entry.status {
                    integrityBanner(issue: issue)
                } else if library.review != nil {
                    Button(l10n.tr("skills.review.open")) { Task { await library.openReview() } }
                        .prominentAccentButton()
                        .disabled(library.isBusy)
                }

                if let doc = entry.document, doc.hasHiddenContent || entry.assignments.hasHiddenContent {
                    HiddenContentWarningCard(document: doc)
                }

                if !entry.description.isEmpty {
                    sectionCard(title: l10n.tr("skills.detail.description")) {
                        Text(SkillDocument.markInvisibleCharacters(in: entry.description))
                            .font(.system(size: 13))
                            .foregroundStyle(SettingsTheme.ink)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                metadataCard

                if let doc = entry.document {
                    sectionCard(title: l10n.tr("skills.detail.instructions")) {
                        Text(SkillDocument.markInvisibleCharacters(in: doc.body))
                            .font(.system(size: 13))
                            .lineSpacing(3)
                            .foregroundStyle(SettingsTheme.ink)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    sectionCard(title: l10n.tr("skills.detail.instructions")) {
                        Text(l10n.tr("skills.detail.file_missing"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(SettingsTheme.inkSecondary)
                    }
                }

                if !entry.fileList.isEmpty {
                    sectionCard(title: l10n.tr("skills.detail.files")) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(entry.fileList, id: \.path) { file in
                                HStack {
                                    Text(SkillDocument.markInvisibleCharacters(in: file.path))
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(SettingsTheme.ink)
                                    Spacer(minLength: 8)
                                    Text(l10n.format("skills.detail.bytes_format", String(file.byteCount)))
                                        .font(.system(size: 11.5))
                                        .monospacedDigit()
                                        .foregroundStyle(SettingsTheme.inkSecondary)
                                }
                            }
                        }
                    }
                }

                Text(l10n.tr("skills.detail.no_execution_note"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, compact ? 20 : 28)
            .padding(.vertical, 20)
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 10) {
                titleCluster
                Spacer(minLength: 8)
                statusBadge
            }
            VStack(alignment: .leading, spacing: 8) {
                titleCluster
                statusBadge
            }
        }
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                editButton
                exportButton
                Spacer(minLength: 8)
                removeButton
            }
            VStack(alignment: .leading, spacing: 8) {
                editButton
                exportButton
                removeButton
            }
        }
        .buttonStyle(.bordered)
        .disabled(library.isBusy)
    }

    private var editButton: some View {
        Button { Task { await library.beginEditing() } } label: {
            Label(l10n.tr(entry.isVerified ? "skills.edit.button" : "skills.edit.review_button"), systemImage: "pencil")
                .fixedSize()
        }
        .keyboardShortcut("e")
        .inWindowHint(l10n.tr("skills.edit.help"), edge: .bottom)
    }

    private var exportButton: some View {
        Button { Task { await library.exportSelected() } } label: {
            Label(l10n.tr("skills.export.button"), systemImage: "square.and.arrow.up")
                .fixedSize()
        }
        .keyboardShortcut("e", modifiers: [.command, .shift])
        .disabled(!entry.isVerified)
        .inWindowHint(l10n.tr(entry.isVerified ? "skills.export.help" : "skills.export.help_draft"), edge: .bottom)
        .accessibilityHint(l10n.tr(entry.isVerified ? "skills.export.help" : "skills.export.help_draft"))
    }

    private var removeButton: some View {
        Button(role: .destructive) { Task { await library.requestRemoval() } } label: {
            Label(l10n.tr("skills.remove.button"), systemImage: "trash")
                .fixedSize()
        }
        // While typing in the search field, ⌘⌫ clears the text.
        .keyboardShortcut(listFocused ? KeyboardShortcut(.delete, modifiers: .command) : nil)
        .inWindowHint(l10n.tr("skills.remove.help"), edge: .bottom)
    }

    private var titleCluster: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.text")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(Color.uiSoft)
                .frame(width: 40, height: 40)
                .background(SettingsTheme.well, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(SkillDocument.markInvisibleCharacters(in: entry.name))
                    .font(.system(size: compact ? 18 : 21, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(SettingsTheme.ink)
                    .accessibilityAddTraits(.isHeader)
                Text("/\(SkillDocument.markInvisibleCharacters(in: entry.name))")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(SettingsTheme.inkSecondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var statusBadge: some View {
        HStack(spacing: 5) {
            Image(systemName: entry.isVerified ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .medium))
                .accessibilityHidden(true)
            Text(l10n.tr(entry.isVerified ? "skills.status.verified" : "skills.status.draft"))
                .font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(entry.isVerified ? Color.green : Color.uiNotice)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            Capsule(style: .continuous)
                .fill((entry.isVerified ? Color.green : Color.uiNotice).opacity(0.13))
        )
    }

    private func integrityBanner(issue: SkillIntegrityIssue) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color.uiNotice)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.tr("skills.detail.integrity_failed"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                Text(SkillLibrary.describe(issue))
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsCardBackground())
    }

    private var metadataCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            metaRow(
                label: l10n.tr("skills.detail.required_data"),
                value: entry.assignments.requiredData.isEmpty
                    ? l10n.tr("skills.detail.not_specified")
                    : SkillDocument.markInvisibleCharacters(in: entry.assignments.requiredData.joined(separator: ", "))
            )
            metaRow(
                label: l10n.tr("skills.detail.apps"),
                value: entry.assignments.apps.isEmpty
                    ? l10n.tr("skills.detail.not_specified")
                    : SkillDocument.markInvisibleCharacters(in: entry.assignments.apps.joined(separator: ", "))
            )
            if let author = entry.document?.authorDisplay {
                metaRow(label: l10n.tr("skills.detail.author"), value: SkillDocument.markInvisibleCharacters(in: author))
            }
            if entry.isVerified {
                metaRow(label: l10n.tr("skills.detail.approved_by"), value: SkillLibrary.displayAuthor(entry.author))
            }
            metaRow(
                label: l10n.tr("skills.detail.version"),
                value: entry.revision.map { l10n.format("skills.detail.revision_format", String($0)) }
                    ?? l10n.tr("skills.status.review_needed")
            )
            metaRow(
                label: l10n.tr("skills.detail.integrity"),
                value: entry.isVerified
                    ? "\(l10n.tr("skills.detail.integrity_ok")) (\(entry.combinedDigest.map { String($0.prefix(12)) } ?? ""))"
                    : l10n.tr("skills.status.review_needed"),
                monospaced: entry.isVerified
            )
            if let license = entry.document?.license {
                metaRow(label: l10n.tr("skills.detail.license"), value: SkillDocument.markInvisibleCharacters(in: license))
            }
            if let compatibility = entry.document?.compatibility {
                metaRow(label: l10n.tr("skills.detail.compatibility"), value: SkillDocument.markInvisibleCharacters(in: compatibility))
            }
            if let metadata = entry.document?.metadata, !metadata.isEmpty {
                let formatted = metadata.sorted(by: { $0.key < $1.key }).map { "\($0.key): \($0.value)" }.joined(separator: ", ")
                metaRow(label: l10n.tr("skills.detail.metadata"), value: SkillDocument.markInvisibleCharacters(in: formatted))
            }
            if let allowed = entry.document?.allowedTools {
                VStack(alignment: .leading, spacing: 2) {
                    metaRow(
                        label: l10n.tr("skills.detail.allowed_tools"),
                        value: SkillDocument.markInvisibleCharacters(in: allowed),
                        monospaced: true
                    )
                    Text(l10n.tr("skills.detail.allowed_tools_note"))
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsCardBackground())
    }

    private func metaRow(label: String, value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .frame(width: compact ? 104 : 120, alignment: .leading)
            Text(value)
                .font(.system(size: 12, design: monospaced ? .monospaced : .default))
                .foregroundStyle(SettingsTheme.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func sectionCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(SettingsTheme.ink)
                .accessibilityAddTraits(.isHeader)
            content()
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SettingsCardBackground())
        }
    }
}

private struct HiddenContentWarningCard: View {
    let document: SkillDocument
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(l10n.tr("skills.draft.hidden_warning"), systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.uiNotice)
                .fixedSize(horizontal: false, vertical: true)
            if !document.invisibleCharacters.isEmpty {
                let codes = document.invisibleCharacters.map { "\($0.label) (\($0.count))" }.joined(separator: ", ")
                Text(l10n.format("skills.draft.invisible_chars_format", codes))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(SettingsTheme.inkSecondary)
            }
            if document.htmlCommentCount > 0 {
                Text(l10n.format("skills.draft.comments_format", String(document.htmlCommentCount)))
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(SettingsTheme.inkSecondary)
            }
            if document.yamlCommentCount > 0 {
                Text(l10n.format("skills.draft.yaml_comments_format", String(document.yamlCommentCount)))
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(SettingsTheme.inkSecondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsCardBackground())
    }
}

struct SkillDraftSheet: View {
    @ObservedObject var library: SkillLibrary
    /// Replaced by tests, which leave the clipboard alone.
    var copyText: @MainActor (String) -> Void = SettingsCommandClipboard.writeToPasteboard
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        Group {
            if let draft = library.draft {
                if draft.step == .edit {
                    editView(draft: draft)
                } else {
                    reviewView(draft: draft)
                }
            } else {
                EmptyView()
            }
        }
        .padding(24)
        .frame(minWidth: 460, idealWidth: 540, minHeight: 380)
        .background(SettingsTheme.canvas)
        .foregroundStyle(SettingsTheme.ink)
        .environment(\.colorScheme, .dark)
        .followsLook()
        .alert(l10n.tr("provider.discard.title"), isPresented: $library.confirmsDiscard) {
            Button(l10n.tr("provider.discard.keep_editing"), role: .cancel) {}
            Button(l10n.tr("provider.discard.confirm"), role: .destructive) { library.discardDraft() }
        }
    }

    private func editView(draft: SkillDraftState) -> some View {
        let nameBinding = Binding(
            get: { library.draft?.name ?? "" },
            set: { library.draft?.name = $0 }
        )
        let descBinding = Binding(
            get: { library.draft?.description ?? "" },
            set: { library.draft?.description = $0 }
        )
        let bodyBinding = Binding(
            get: { library.draft?.instructions ?? "" },
            set: { library.draft?.instructions = $0 }
        )
        let rawBinding = Binding(
            get: { library.draft?.rawMarkdown ?? "" },
            set: { library.draft?.rawMarkdown = $0 }
        )
        let dataBinding = Binding(
            get: { library.draft?.requiredDataText ?? "" },
            set: { library.draft?.requiredDataText = $0 }
        )
        let appsBinding = Binding(
            get: { library.draft?.appsText ?? "" },
            set: { library.draft?.appsText = $0 }
        )

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text(l10n.tr(draft.proposal.map(SkillProposalText.titleKey) ?? (draft.imported != nil ? "skills.import.title" : draft.base == nil ? "skills.draft.title_new" : "skills.edit.title")))
                    .font(.system(size: 18, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                SettingsBadgePill(text: l10n.tr("skills.status.draft"), tone: .warning)
                Spacer()
                Label(l10n.tr("skills.badge.hidden_capture"), systemImage: "eye.slash.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(SettingsTheme.inkSecondary)
            }

            AppearanceSegments(label: l10n.tr("skills.draft.mode_a11y"), options: SkillDraftState.InputMode.allCases, selection: draft.mode, title: { mode in
                l10n.tr(mode == .form ? "skills.draft.mode_form" : draft.fixedName == nil ? "skills.draft.mode_raw" : "skills.edit.mode_raw")
            }, onSelect: { mode in
                if mode != draft.mode { library.setDraftMode(mode) }
            })
            .disabled(library.isSaving)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    // Only a skill typed in from scratch: an existing, imported or proposed one already has its text.
                    if draft.fixedName == nil {
                        SkillAuthoringHint(copy: copyText, announce: library.announce)
                    }
                    if draft.mode == .form {
                        fieldBlock(label: l10n.tr("skills.draft.name_label"), hint: l10n.tr(draft.fixedName == nil ? "skills.draft.name_hint" : "skills.edit.name_hint")) {
                            TextField(l10n.tr("skills.draft.name_placeholder"), text: nameBinding)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                                .accessibilityLabel(l10n.tr("skills.draft.name_label"))
                                .disabled(draft.fixedName != nil)
                        }
                        fieldBlock(label: l10n.tr("skills.draft.description_label")) {
                            TextField(l10n.tr("skills.draft.description_placeholder"), text: descBinding)
                                .textFieldStyle(.roundedBorder)
                                .accessibilityLabel(l10n.tr("skills.draft.description_label"))
                        }
                        fieldBlock(label: l10n.tr("skills.draft.instructions_label")) {
                            TextEditor(text: bodyBinding)
                                .font(.system(size: 13))
                                .scrollContentBackground(.hidden)
                                .padding(10)
                                .frame(minHeight: 130)
                                .background(SettingsCardBackground())
                                .accessibilityLabel(l10n.tr("skills.draft.instructions_label"))
                        }
                    } else {
                        fieldBlock(label: l10n.tr("skills.draft.raw_label")) {
                            TextEditor(text: rawBinding)
                                .font(.system(size: 12, design: .monospaced))
                                .scrollContentBackground(.hidden)
                                .padding(10)
                                .frame(minHeight: 180)
                                .background(SettingsCardBackground())
                                .accessibilityLabel(l10n.tr("skills.draft.raw_label"))
                        }
                    }

                    fieldBlock(label: l10n.tr("skills.detail.required_data"), hint: l10n.tr("skills.draft.list_hint")) {
                        TextField(l10n.tr("skills.draft.required_data_placeholder"), text: dataBinding)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(l10n.tr("skills.detail.required_data"))
                    }
                    fieldBlock(label: l10n.tr("skills.detail.apps"), hint: l10n.tr("skills.draft.list_hint")) {
                        TextField(l10n.tr("skills.draft.apps_placeholder"), text: appsBinding)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(l10n.tr("skills.detail.apps"))
                    }
                }
                .disabled(library.isSaving)
            }

            if let error = draft.errorMessage {
                SettingsFieldError(error)
            }

            Text(l10n.tr("skills.draft.privacy_note"))
                .font(.system(size: 11))
                .foregroundStyle(SettingsTheme.inkSecondary)

            HStack(spacing: 10) {
                Spacer()
                Button(l10n.tr("skills.draft.cancel")) {
                    library.cancelDraft()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(library.isSaving)

                Button(l10n.tr("skills.draft.review")) {
                    _ = library.advanceDraftToReview()
                }
                .prominentAccentButton()
                .disabled(library.isSaving)
            }
        }
    }

    private func reviewView(draft: SkillDraftState) -> some View {
        let candidate = draft.reviewedMarkdown ?? ((try? draft.buildCandidateMarkdown()) ?? draft.rawMarkdown)
        let parsed = try? SkillDocument.parse(markdown: candidate)
        let assignments = draft.reviewedAssignments ?? draft.parsedAssignments
        let canApprove = parsed != nil && !library.isSaving && draft.hasReviewedExactBytes()

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text(l10n.tr(draft.proposal.map(SkillProposalText.titleKey) ?? "skills.draft.title_review"))
                    .font(.system(size: 18, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Label(l10n.tr("skills.badge.hidden_capture"), systemImage: "eye.slash.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(SettingsTheme.inkSecondary)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let parsed {
                        if let proposal = draft.proposal { SkillProposalNote(proposal: proposal, base: draft.base) }
                        if let source = draft.imported { SkillImportNote(source: source) }
                        // Before the changes, which may be long: the button to save is always in sight.
                        if parsed.hasHiddenContent || assignments.hasHiddenContent {
                            HiddenContentWarningCard(document: parsed)
                        }
                        if let comparison = draft.comparison {
                            SkillComparisonView(comparison: comparison, assignments: draft.isRemoval ? .empty : assignments)
                        }
                        if draft.needsAssignmentConfirmation { SkillAssignmentConfirmation(library: library) }
                        VStack(alignment: .leading, spacing: 6) {
                            reviewMetaRow(l10n.tr("skills.draft.name_label"), "\(parsed.name) (/\(parsed.name))")
                            if draft.imported != nil || draft.proposal != nil || parsed.authorDisplay != nil {
                                let author = parsed.authorDisplay ?? l10n.tr("skills.detail.not_specified")
                                reviewMetaRow(l10n.tr("skills.detail.author"), SkillDocument.markInvisibleCharacters(in: author))
                            }
                            if !draft.isRemoval {
                                reviewMetaRow(l10n.tr("skills.detail.approved_by"), l10n.tr("skills.detail.author_local"))
                            }
                            reviewMetaRow(
                                l10n.tr("skills.detail.description"),
                                SkillDocument.markInvisibleCharacters(in: parsed.description)
                            )
                            reviewMetaRow(
                                l10n.tr("skills.detail.required_data"),
                                assignments.requiredData.isEmpty
                                    ? l10n.tr("skills.detail.not_specified")
                                    : SkillDocument.markInvisibleCharacters(in: assignments.requiredData.joined(separator: ", "))
                            )
                            reviewMetaRow(
                                l10n.tr("skills.detail.apps"),
                                assignments.apps.isEmpty
                                    ? l10n.tr("skills.detail.not_specified")
                                    : SkillDocument.markInvisibleCharacters(in: assignments.apps.joined(separator: ", "))
                            )
                            if let license = parsed.license {
                                reviewMetaRow(l10n.tr("skills.detail.license"), SkillDocument.markInvisibleCharacters(in: license))
                            }
                            if let compatibility = parsed.compatibility {
                                reviewMetaRow(l10n.tr("skills.detail.compatibility"), SkillDocument.markInvisibleCharacters(in: compatibility))
                            }
                            if !parsed.metadata.isEmpty {
                                let formatted = parsed.metadata.sorted(by: { $0.key < $1.key }).map { "\($0.key): \($0.value)" }.joined(separator: ", ")
                                reviewMetaRow(l10n.tr("skills.detail.metadata"), SkillDocument.markInvisibleCharacters(in: formatted))
                            }
                            if let allowed = parsed.allowedTools {
                                reviewMetaRow(l10n.tr("skills.detail.allowed_tools"), SkillDocument.markInvisibleCharacters(in: allowed))
                                Text(l10n.tr("skills.detail.allowed_tools_note"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(SettingsTheme.inkSecondary)
                            }
                            // The comparison above lists every file.
                            if draft.comparison == nil {
                                reviewMetaRow(
                                    l10n.tr("skills.detail.files"),
                                    "\(SkillLimits.instructionFileName) (\(l10n.format("skills.detail.bytes_format", String(candidate.utf8.count))))"
                                )
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(SettingsCardBackground())

                        VStack(alignment: .leading, spacing: 6) {
                            Text(l10n.tr("skills.draft.source_title"))
                                .font(.system(size: 13, weight: .semibold))
                                .accessibilityAddTraits(.isHeader)
                            Text(parsed.reviewMarkdown)
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(SettingsCardBackground())
                        }
                    }
                }
            }

            if let error = draft.errorMessage {
                SettingsFieldError(error)
            }

            if draft.proposal != nil {
                SkillProposalFooter(library: library, draft: draft, canContinue: canApprove)
            } else {
                approval(draft: draft, canApprove: canApprove)
            }
        }
    }

    private func approval(draft: SkillDraftState, canApprove: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text(l10n.tr("skills.draft.no_scripts_note"))
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if library.review != nil {
                    Spacer(minLength: 0)
                    Button(l10n.tr("skills.run.try_draft")) { library.tryDraft() }
                        .disabled(!canApprove)
                }
            }

            HStack(spacing: 10) {
                Button(l10n.tr("skills.draft.back")) {
                    library.returnDraftToEdit()
                }
                .disabled(library.isSaving)
                Spacer()
                Button(l10n.tr("skills.draft.cancel")) {
                    library.cancelDraft()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(library.isSaving)
                Button {
                    Task { _ = await library.approveDraft() }
                } label: {
                    if library.isSaving {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(l10n.tr("skills.draft.saving"))
                        }
                    } else {
                        Text(l10n.tr("skills.draft.approve"))
                    }
                }
                .prominentAccentButton()
                // The Return that picked the folder must not approve what is in it.
                .keyboardShortcut(draft.imported == nil ? .defaultAction : nil)
                .disabled(!canApprove)
            }
        }
    }

    private func fieldBlock<Content: View>(label: String, hint: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(SettingsTheme.ink)
            content()
            if let hint {
                Text(hint)
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsTheme.inkSecondary)
            }
        }
    }

    private func reviewMetaRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .frame(width: 116, alignment: .leading)
            Text(value)
                .font(.system(size: 12))
                .foregroundStyle(SettingsTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
