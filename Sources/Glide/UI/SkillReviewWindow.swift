import AppKit
import Combine
import GlideCore
import SwiftUI
import UniformTypeIdentifiers

/// The one window the user pointed to. It carries nothing that was read from it.
struct SkillWindowHandle: Hashable, Sendable {
    let identity: String
}

/// Lets the user point to a window, and only then reads that one.
@MainActor
protocol SkillWindowSource: AnyObject {
    /// Nil when the user changed their mind. Reads no window, not even its title.
    func pointToWindow() async -> SkillWindowHandle?
    /// Confirm the chosen window and tab, focus and permission without reading their content.
    func canRead(_ window: SkillWindowHandle) -> Bool
    /// One local reading. Nil when the window gave no answer.
    func read(_ window: SkillWindowHandle) async -> SkillWindowReading?
}

/// The only things a run may do to a window. It has no way to type freely, use a key, the clipboard or a coordinate.
@MainActor
protocol SkillWindowHands: AnyObject {
    /// Brings the chosen window forward. False when it is gone.
    func activate(_ window: SkillWindowHandle) async -> Bool
    /// Finds exactly this control again and presses it once. False when anything about it differs, or nobody can tell.
    func press(_ control: SkillControl, in window: SkillWindowHandle) async -> Bool
    /// Finds exactly this field again, in the same film and channel and still with the value it had, and makes this one edit once.
    /// It sets the value of the control itself. False when anything differs, or nobody can tell.
    func change(_ edit: SkillFieldEdit, in window: SkillWindowHandle) async -> Bool
    /// Pause or end. Release control and stop watching. Any gap must be reported as nil in the next reading's `passed`.
    func release()
}

/// The only thing a run may do to a file sheet. It tells nothing of what stands in one: there is no list, no folder, no picture.
@MainActor
protocol SkillFileHands: AnyObject {
    /// What is known about a file sheet over this window, from the system and never from a name alone. `none` also when the
    /// window itself is surely gone, but not while a sheet that was just asked for may still come.
    func sheet(over window: SkillWindowHandle) async -> SkillFileSheet.Look
    /// The chosen window and tab are still there, and Hyperglide may still act on them. For the moment when the sheet is open:
    /// it reads neither the form nor the sheet, and the keyboard is in the sheet.
    func mayGive(over window: SkillWindowHandle) -> Bool
    /// Gives exactly this file to exactly this sheet and confirms it, once. False when anything differs, or nobody can tell.
    func choose(_ file: URL, in sheet: String, over window: SkillWindowHandle) async -> Bool
}

/// What handing over a picture needs. Without it the user picks every file.
@MainActor
struct SkillFileSetup {
    let hands: any SkillFileHands
    let copies: SkillHandoverStore
    /// Nil when the user changed their mind.
    var chooseOriginal: @MainActor (NSWindow?) async -> URL? = SkillReviewWindow.askForImage
}

/// What a run needs besides the review. Without it a review has no start.
@MainActor
struct SkillRunSetup {
    /// Off, a review gives every field to the user and a run gets no way to change one. On, it needs a source that notes what
    /// passes between two readings (`SkillWindowReading.passed`). The app has neither yet.
    var fillsFields = false
    let hands: any SkillWindowHands
    /// A new session for this AI with this system prompt. Never the one of the bar.
    let makeSession: @MainActor (SkillRecipient, String) -> ClaudeSessioning?
    /// Another task is running or waiting for an answer.
    let isBusyElsewhere: @MainActor () -> Bool
    /// The AI that could take over when these reached their limit. Only ever offered: it gets nothing without a new review and OK.
    var successor: @MainActor (_ limited: [SkillRecipient]) -> SkillRecipient? = { _ in nil }
    var files: SkillFileSetup?
}

/// Why a skill stands still until the user decides. Time, movement, voice and replies never end it.
struct SkillInterruption: Equatable {
    enum Cause: Equatable {
        /// The mouse or the keyboard, in another app.
        case takeover
        /// Another command. Its words stay here: neither the skill's model nor the bar's gets them before a decision.
        case command(String, InputSource)
    }

    let cause: Cause
    let shownAt: TimeInterval
}

/// What a review needs from outside. The app has none yet, so the library shows no way into a review: a reader of real
/// windows waits for its own trial, and no real form is in the production catalogue.
@MainActor
struct SkillReviewSetup {
    let windows: any SkillWindowSource
    var catalogue = SkillFormCatalogue.production
    /// The AI in use, asked again at every check.
    let recipient: @MainActor () -> SkillRecipient
    var run: SkillRunSetup?
    /// Optional public start consent card presenter on the command bar (spec v6 §8).
    /// When set, `askToStart()` shows only `SkillPublicSummary` on the bar instead of a duplicate question in the review window.
    var barStartCard: (@MainActor (SkillPublicSummary) async -> SkillStartCardOutcome)? = nil
    var cancelBarStartCard: (@MainActor () -> Void)? = nil
}

/// The state of one private review. The review itself only reads and compares. A start is tied to the `digest` of `plan`,
/// which is there only while it matches everything on screen, and hands over to a `SkillRun`.
@MainActor
final class SkillReviewModel: ObservableObject {
    enum Failure: Equatable {
        case unreadable
        case verificationUnavailable
        /// The answer came from another window than the one pointed to.
        case otherWindow
        /// The approved version is not the one this review opened with. Only a new review helps.
        case skillChanged
        /// The agent's request is over: refused, timed out, cancelled, or without its consents. Its data is gone from here.
        case requestOver
        /// An entry the agent pointed at isn't what its role takes. Ends the request too.
        case wrongMaterial

        var isFinal: Bool { [.skillChanged, .requestOver, .wrongMaterial].contains(self) }
    }

    /// Why there was no start.
    enum StartNotice: Equatable {
        case changed, busy, expired
        /// A new task has to wait: the file sheet of the skill is open, or nobody can tell.
        case sheetOpen
    }

    enum Stage: Equatable {
        case start, pointing, checking
        /// Something was edited after the last check.
        case edited
        case checked(SkillReviewPlan)
        case failed(Failure)
    }

    @Published private(set) var stage: Stage = .start
    @Published private(set) var request: SkillReviewRequest
    @Published private(set) var data: [SkillFieldRole: String] = [:]
    @Published private(set) var tagsChoice: SkillTagsChoice?
    /// The picture for the thumbnail. Its bytes are the ones the user approves.
    @Published private(set) var image: SkillImageMaterial?
    @Published private(set) var imageProblem: SkillImageMaterial.Problem?
    @Published private(set) var isChoosingImage = false
    /// The entries of the Shelf an agent pointed at are being read.
    @Published private(set) var isTakingMaterials = false
    /// Those that couldn't be read. The user picks them.
    @Published private(set) var missingMaterials: Set<SkillFieldRole> = []
    /// The forms that got a picture. Each copy stays until this window is closed, because the page may read it as late as at Save.
    @Published private(set) var keptForms: [SkillKeptForm] = []
    /// What the window or the recipient changed between the last two checks.
    @Published private(set) var changedFields: [SkillFieldRole] = []
    @Published private(set) var recipientChanged = false
    /// The question before a start, and the plan it is about.
    @Published private(set) var question: SkillStartQuestion?
    @Published private(set) var isAttemptRefused = false
    @Published private(set) var startNotice: StartNotice?
    /// Between the OK and the run: the window comes forward and everything is checked once more.
    @Published private(set) var isStarting = false { didSet { noteWork() } }
    /// The run of this review, also after it ended.
    @Published private(set) var run: SkillRun? { didSet { noteWork() } }
    @Published private(set) var interruption: SkillInterruption? { didSet { noteWork() } }
    /// The user's words that led to "Change the data", shown next to the data. Nothing else uses them.
    @Published private(set) var note: String?
    /// The press nobody confirmed in the run the user came back from.
    @Published private(set) var doubtfulMove: SkillNavigation?
    /// The field nobody confirmed there.
    @Published private(set) var doubtfulField: SkillFieldRole?

    let skill: VerifiedSkillSnapshot
    let roles: [SkillFieldRole]
    /// Only of a start that an agent asked for. After its end the user can go on alone, but only while the agent keeps its consents.
    let agent: SkillAgentRequest?
    /// What came from the Shelf, to tell it from what the user typed.
    private var given: [SkillFieldRole: String] = [:]
    private var givenImage: SkillImageRecord?
    /// The entries that what is here still comes from. Not those the user replaced with something of their own.
    private var entries: [SkillFieldRole: (id: UUID, content: SkillShelfMaterial)] = [:]
    private var readEntry: (@MainActor (UUID) async -> SkillShelfMaterial?)?
    private let setup: SkillReviewSetup
    private let verify: (String) async throws -> VerifiedSkillSnapshot
    private let announce: @MainActor (String) -> Void
    private var window: SkillWindowHandle?
    private var bound: SkillReviewTarget?
    private var lastPlan: SkillReviewPlan?
    private var questionTimeout: Task<Void, Never>?
    private var barStartTask: Task<Void, Never>?
    private var runState: AnyCancellable?
    private var runFile: AnyCancellable?
    /// What the user said yes to, while its start can still be continued.
    private var approved: SkillReviewPlan? { didSet { noteWork() } }
    /// Sent at the very moment when another command would no longer interrupt a run (`runAtWork`), whatever ended it.
    static let runIsOver = PassthroughSubject<SkillUtterance, Never>()
    private var wasAtWork = false
    /// Between two values that only together say whether the run is at work.
    private var isBetweenSteps = false
    /// How many runs the user has said yes to since the launch, in every review. The newest one has this number.
    private(set) static var runsBegun = 0
    private var number = 0
    private var endedAt: TimeInterval?
    /// As long as a double Esc may take (`UserActivityMonitor`).
    private static let restAfterEnd: TimeInterval = 1
    /// The AIs that reached their limit and that the user agreed to replace in this review.
    private var limited: [SkillRecipient] = []
    /// Made for the run at work and not given to any form yet.
    private var unusedCopy: SkillHandoverCopy?
    private var copies: [SkillHandoverCopy] = []
    /// Outlives this review.
    var sheets: SkillSheetGuard?
    /// Another command the user chose over the skill. By then nothing of the skill is left.
    var onNewTask: @MainActor (String, InputSource) -> Void = { _, _ in }
    /// Replaced by tests.
    var uptime: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var currentInput: @MainActor () -> DeliberateDecisionInput? = { NSApp?.currentEvent.map(DeliberateDecisionInput.init(event:)) }
    var isVoiceOverRunning: @MainActor () -> Bool = { NSWorkspace.shared.isVoiceOverEnabled }
    var sleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// An answer that belongs to an older number is thrown away.
    private var generation = 0
    private var isClosed = false

    init(skill: VerifiedSkillSnapshot, request: SkillReviewRequest, agent: SkillAgentRequest? = nil, setup: SkillReviewSetup,
         verify: @escaping (String) async throws -> VerifiedSkillSnapshot, announce: @escaping @MainActor (String) -> Void) {
        self.skill = skill
        self.request = request
        self.agent = agent
        self.setup = setup
        self.verify = verify
        self.announce = announce
        roles = SkillReviewPlan.needs(of: skill.revision.assignments).roles
    }

    var plan: SkillReviewPlan? {
        if case .checked(let plan) = stage { return plan }
        return nil
    }

    var recipient: SkillRecipient { plan?.recipient ?? currentRecipient() }
    var hasWindow: Bool { window != nil }
    var isBusy: Bool { stage == .pointing || stage == .checking }
    var canCheck: Bool {
        !isStarting && !isBusy && !isChoosingImage && !isTakingMaterials && !request.isTooLong && !isOver && !isClosed && run == nil && interruption == nil
    }
    /// Nothing more can happen in this review.
    var isOver: Bool {
        if case .failed(let failure) = stage { return failure.isFinal }
        return false
    }
    /// The user looks at it, and no question or run is there.
    var isReviewing: Bool { run == nil && !isStarting && question == nil && interruption == nil }
    /// Also while it waits for the user's decision.
    var isRunning: Bool { run?.isRunning == true || interruption != nil }
    /// Every step under way has ended, so the user's decision can be carried out.
    var isSettled: Bool { !isStarting }
    /// Who could take over after a limit.
    var successor: SkillRecipient? {
        guard let run, run.ending == .modelLimit else { return nil }
        return successor(of: limited + [run.plan.recipient])
    }
    /// Something is there for Stop to stop.
    var isWorking: Bool { question != nil || canInterrupt }
    var canInterrupt: Bool { !isClosed && run?.ending == nil && ((isStarting && approved != nil) || isRunning) }
    /// The number of the run that another command would interrupt now.
    var runAtWork: Int? { canInterrupt ? number : nil }
    /// The second press of a double Stop or Esc comes now, and "Finish" is where Stop was.
    var hasJustEnded: Bool { endedAt.map { uptime() - $0 < Self.restAfterEnd } ?? false }
    var offersRuns: Bool { setup.run != nil }
    var canStart: Bool { offersRuns && plan?.canStart == true && canCheck && question == nil }
    /// Something the user typed would be lost with the window.
    var hasInput: Bool { data != given || image?.record != givenImage || (!request.origin.isAgent && !request.goal.isEmpty) }

    var offersFiles: Bool { setup.run?.files != nil }
    /// A form got a picture, so closing this window takes the file away from the page.
    var keepsCopies: Bool { !keptForms.isEmpty }
    /// This form may still use a copy that isn't the approved picture any more, so nothing here may tell the user to save.
    func isDamaged(_ plan: SkillReviewPlan) -> Bool { keptForms.contains { $0.isForm(of: plan) && $0.isDamaged } }

    // MARK: Edits. Each one takes the result away.

    /// Text roles only. The user picks a file in the form.
    func setData(_ text: String, for role: SkillFieldRole) {
        guard !isClosed, !isOver, run == nil, role.kind != .image, roles.contains(role), !data[role, default: ""].utf8.elementsEqual(text.utf8) else { return }
        agent?.noteActivity()
        missingMaterials.remove(role)
        entries[role] = nil
        if interruption != nil { changeData() }
        data[role] = text.isEmpty ? nil : text
        invalidate()
    }

    /// The user picks the original in the system's own window. It is read once and stays where it is, unchanged.
    func chooseImage(over window: NSWindow?) async {
        guard canCheck, question == nil, roles.contains(.thumbnail), let files = setup.run?.files else { return }
        isChoosingImage = true
        agent?.noteActivity()
        let file = await files.chooseOriginal(window)
        agent?.noteActivity()
        let result: Result<SkillImageMaterial, Error>?
        if let file {
            do { result = .success(try await SkillImageMaterial.read(file)) } catch { result = .failure(error) }
        } else {
            result = nil
        }
        isChoosingImage = false
        guard !isClosed, !isOver, let result else { return }
        switch result {
        case .success(let material): setImage(material)
        case .failure(let error):
            // The picture chosen before stays.
            imageProblem = error as? SkillImageMaterial.Problem ?? .unreadable
            announce(SkillReviewText.imageProblem(imageProblem ?? .unreadable))
        }
    }

    func setImage(_ material: SkillImageMaterial?) {
        guard !isClosed, !isOver, run == nil, !isStarting, interruption == nil, offersFiles, roles.contains(.thumbnail) else { return }
        agent?.noteActivity()
        missingMaterials.remove(.thumbnail)
        entries[.thumbnail] = nil
        image = material
        imageProblem = nil
        invalidate()
    }

    /// What an agent asked for stays as it came.
    func setGoal(_ goal: String) {
        guard !isClosed, run == nil, !request.origin.isAgent, !request.goal.utf8.elementsEqual(goal.utf8) else { return }
        if interruption != nil { changeData() }
        request.goal = goal
        invalidate()
    }

    func chooseTags(_ choice: SkillTagsChoice) async {
        guard canCheck, tagsChoice != choice, let plan, plan.blockers.isEmpty,
              let tags = plan.steps.first(where: { $0.subject == .field(.tags) }),
              case .tags(let old) = tags.now, !old.isEmpty, tags.after != nil else { return }
        tagsChoice = choice
        invalidate()
        await check()
    }

    /// The AI in use, or the one that replaces it after a limit. Asked again at every check, so a change of either needs a new OK.
    private func currentRecipient() -> SkillRecipient {
        let own = setup.recipient()
        return limited.contains(own) ? successor(of: limited) ?? own : own
    }

    private func successor(of limited: [SkillRecipient]) -> SkillRecipient? {
        guard let next = setup.run?.successor(limited), !limited.contains(next) else { return nil }
        return next
    }

    private func invalidate() {
        approved = nil
        generation += 1
        dropQuestion()
        startNotice = nil
        if window != nil, !isOver, stage != .pointing { stage = .edited }
    }

    // MARK: A start an agent asked for

    /// Reads what the agent's identifiers stand for. Only after the user has opened the review.
    func takeMaterials(_ read: @escaping @MainActor (UUID) async -> SkillShelfMaterial?) async {
        guard let agent, !agent.start.materials.isEmpty else { return }
        isTakingMaterials = true
        defer { isTakingMaterials = false }
        readEntry = read
        for material in agent.start.materials where material.role.kind != .image || offersFiles {
            guard !isClosed, !isOver, mayGoOn() else { return }
            let found = await read(material.id)
            guard !isClosed, !isOver, mayGoOn() else { return }
            switch (material.role.kind, found) {
            case (_, nil): missingMaterials.insert(material.role)
            case (.image, .image(let data)):
                let name = L10n.tr("skills.agent.shelf_image")
                let picture = await Task.detached(priority: .userInitiated) { try? SkillImageMaterial(data: data, name: name) }.value
                guard !isClosed, !isOver, mayGoOn() else { return }
                // What the user picked meanwhile stays.
                guard image == nil else { continue }
                guard let picture else { missingMaterials.insert(material.role); continue }
                image = picture
                givenImage = picture.record
                entries[material.role] = (material.id, .image(data))
                invalidate()
            case (.text, .text(let text)), (.tags, .text(let text)):
                guard data[material.role] == nil else { continue }
                data[material.role] = text
                given[material.role] = text
                entries[material.role] = (material.id, .text(text))
                invalidate()
            default: return endAgentRequest(.failed(.roleRefused), as: .wrongMaterial)
            }
        }
        agent.noteActivity()
    }

    /// The roles whose entry is gone, can't be verified or holds something else than what was taken from it.
    private func changedEntries() async -> [SkillFieldRole] {
        guard let readEntry else { return [] }
        var changed: [SkillFieldRole] = []
        for (role, entry) in entries where await readEntry(entry.id)?.isSame(as: entry.content) != true { changed.append(role) }
        return changed
    }

    /// Nothing of an entry that changed is used. The user gives that material, as when it couldn't be read at all.
    private func dropEntry(for role: SkillFieldRole) {
        entries[role] = nil
        if role.kind == .image {
            (image, givenImage) = (nil, nil)
        } else {
            (data[role], given[role]) = (nil, nil)
        }
        missingMaterials.insert(role)
    }

    /// Asked before every reading, effect and message. False when the agent left or lost a consent this start needs. Then
    /// everything of it ends here, whichever of the two is noticed first.
    private func mayGoOn() -> Bool {
        guard let agent, !agent.isAllowed else { return true }
        endAgentRequest(.interrupted)
        return false
    }

    /// Works at once. A run stops and its result stays in sight; a review that has no run loses everything of the agent.
    func endAgentRequest(_ end: MCPSkillEnd, as failure: Failure = .requestOver) {
        guard let agent, !isClosed else { return }
        agent.finish(end)
        halt()
        guard run == nil, !isOver else { return }
        forgetRequest()
        fail(failure)
    }

    /// Everything of the agent's request, with what the user added to it.
    private func forgetRequest() {
        generation += 1
        window = nil
        bound = nil
        lastPlan = nil
        data = [:]
        given = [:]
        entries = [:]
        readEntry = nil
        image = nil
        givenImage = nil
        imageProblem = nil
        missingMaterials = []
        changedFields = []
        note = nil
        request = SkillReviewRequest(origin: request.origin)
    }

    /// The user refused, or let the question pass. For an agent that is the end of the choice (spec v6 §4).
    private func endsAgentRequest(_ end: MCPSkillEnd) -> Bool {
        guard let agent, agent.end == nil else { return false }
        endAgentRequest(end)
        return true
    }

    private static func end(of ending: SkillRun.Ending) -> MCPSkillEnd {
        switch ending {
        case .lastStep, .fileChosen, .refused: return .yourTurn
        case .stopped: return .interrupted
        case .windowLost, .windowChanged, .notConfirmed, .fileUnavailable, .fileChanged, .sheetUnknown, .materialChanged, .skillChanged, .recipientChanged, .modelLimit,
             .modelFailed, .tooLong: return .failed(.incomplete)
        }
    }

    // MARK: Pointing and checking

    func pointToWindow() async {
        guard canCheck, mayGoOn() else { return }
        agent?.noteActivity()
        let before = stage
        dropQuestion()
        startNotice = nil
        stage = .pointing
        let picked = await setup.windows.pointToWindow()
        guard !isClosed, stage == .pointing else { return }
        guard let picked else {
            // The data may have been edited meanwhile, so an old result doesn't come back.
            stage = window == nil ? before : .edited
            return
        }
        guard !picked.identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            window = nil
            return fail(.otherWindow)
        }
        window = picked
        (doubtfulMove, doubtfulField) = (nil, nil)
        bound = nil
        lastPlan = nil
        tagsChoice = nil
        stage = .edited
        await check()
    }

    private func verifyRevision(_ mine: Int) async -> Bool {
        let failure: Failure
        do {
            let current = try await verify(skill.document.name)
            guard mine == generation else { return false }
            if current == skill { return true }
            failure = .skillChanged
        } catch SkillLibraryError.integrityFailed(.keychainFailed) {
            failure = .verificationUnavailable
        } catch {
            failure = .skillChanged
        }
        if mine == generation { fail(failure) }
        return false
    }

    /// Everything from the beginning: the skill, the window, the target and the data.
    func check() async {
        guard canCheck, let window, mayGoOn() else { return }
        agent?.noteActivity()
        await check(window)
    }

    private func check(_ window: SkillWindowHandle) async {
        generation += 1
        let mine = generation
        dropQuestion()
        startNotice = nil
        stage = .checking
        guard await verifyRevision(mine), mine == generation, mayGoOn() else { return }
        guard setup.windows.canRead(window) else { return fail(.unreadable) }
        let reading = await setup.windows.read(window)
        guard mine == generation, mayGoOn() else { return }
        guard let reading, setup.windows.canRead(window) else { return fail(.unreadable) }
        guard reading.windowIdentity == window.identity else {
            self.window = nil
            return fail(.otherWindow)
        }
        let changed = await changedEntries()
        guard mine == generation, mayGoOn() else { return }
        for role in changed { dropEntry(for: role) }
        guard await verifyRevision(mine), mine == generation, mayGoOn() else { return }
        guard setup.windows.canRead(window) else { return fail(.unreadable) }
        let recipient = currentRecipient()
        func makePlan() -> SkillReviewPlan {
            SkillReviewPlan(skill: skill.revision, request: request, recipient: recipient, reading: reading,
                            bound: bound, data: data, tagsChoice: tagsChoice, catalogue: setup.catalogue,
                            fillsFields: setup.run?.fillsFields ?? true, image: image?.record, givesFiles: offersFiles)
        }
        var plan = makePlan()
        changedFields = lastPlan.map(plan.fieldsChanged) ?? []
        if tagsChoice != nil, changedFields.contains(.tags) || !plan.blockers.isEmpty {
            tagsChoice = nil
            plan = makePlan()
        }
        // Another film stays a conflict until the user takes it on purpose.
        if !plan.blockers.contains(.targetChanged) { bound = bound.map(plan.target.filled) ?? plan.target }
        recipientChanged = lastPlan.map { $0.recipient != plan.recipient } ?? false
        lastPlan = plan
        stage = .checked(plan)
        announce(SkillReviewText.status(of: self).text)
    }

    func cancelCheck() {
        guard stage == .checking else { return }
        invalidate()
    }

    /// The user means the film, channel or page that is open now.
    func acceptTarget() async {
        guard canCheck, let plan, plan.blockers == [.targetChanged] else { return }
        bound = plan.target
        // The old list may belong to another film.
        tagsChoice = nil
        await check()
    }

    // MARK: The start and the run

    /// Only asks. Nothing starts and nothing is sent before a deliberate yes.
    func askToStart() {
        guard canStart, let plan, let run = setup.run, mayGoOn() else { return }
        agent?.noteActivity()
        guard !run.isBusyElsewhere() else { return refuseStart(.busy) }
        startNotice = nil
        isAttemptRefused = false
        if let barStartCard = setup.barStartCard {
            let question = SkillStartQuestion(digest: plan.digest, shownAt: uptime(), isOnBar: true)
            self.question = question
            let mine = generation
            let summary = plan.publicSummary
            barStartTask = Task { [weak self] in
                let outcome = await barStartCard(summary)
                guard !Task.isCancelled, let self, self.question?.id == question.id else { return }
                self.barStartTask = nil
                switch outcome {
                case .approved:
                    guard mine == self.generation, !self.isClosed,
                          let approved = self.plan, approved.digest == question.digest else {
                        self.dropQuestion(cancelBar: false)
                        if !self.isClosed { self.refuseStart(.changed) }
                        return
                    }
                    self.dropQuestion(cancelBar: false)
                    _ = self.beginApproved(approved)
                case .busy:
                    self.dropQuestion(cancelBar: false)
                    self.refuseStart(.busy)
                case .expired:
                    self.dropQuestion(cancelBar: false)
                    self.refuseStart(.expired)
                case .declined:
                    self.dropQuestion(cancelBar: false)
                    _ = self.endsAgentRequest(.denied)
                }
            }
            return
        }
        let question = SkillStartQuestion(digest: plan.digest, shownAt: uptime())
        self.question = question
        questionTimeout = Task { [weak self] in
            await self?.sleep(.seconds(CommandPanelController.confirmTimeout))
            guard !Task.isCancelled, let self, self.question == question else { return }
            self.dropQuestion()
            self.refuseStart(.expired)
        }
    }

    /// Works at once.
    func declineStart() {
        guard question != nil else { return }
        dropQuestion()
        _ = endsAgentRequest(.denied)
    }

    /// A fresh click or Space on the button, 0.4 s after the question came up. Never Return, a repeat, voice or an agent's press.
    @discardableResult
    func approveStart() -> Task<Void, Never>? {
        guard let question, !question.isOnBar, let approved = plan, approved.digest == question.digest else { return nil }
        guard uptime() - question.shownAt < CommandPanelController.confirmTimeout else {
            dropQuestion()
            refuseStart(.expired)
            return nil
        }
        guard isDeliberate(shownAt: question.shownAt, button: "skills.run.start") else { return nil }
        dropQuestion()
        return beginApproved(approved)
    }

    private func beginApproved(_ plan: SkillReviewPlan) -> Task<Void, Never> {
        agent?.report(.running)
        note = nil
        approved = plan
        Self.runsBegun += 1
        number = Self.runsBegun
        return begin { await $0.start(plan, generation: $1) }
    }

    /// A fresh click or Space, 0.4 s after the buttons came up.
    private func isDeliberate(shownAt: TimeInterval, button: String) -> Bool {
        if DeliberateDecisionInput.admits(currentInput(), shownAt: shownAt, now: uptime(), voiceOver: isVoiceOverRunning(),
                                          minimumAge: CommandPanelController.confirmReturnDelay) { return true }
        if !isAttemptRefused {
            isAttemptRefused = true
            announce(L10n.format("bar.confirm.attempt_refused_no_return", L10n.tr(button)))
        }
        return false
    }

    private func begin(_ work: @escaping @MainActor (SkillReviewModel, _ generation: Int) async -> Void) -> Task<Void, Never> {
        isStarting = true
        let mine = generation
        return Task {
            defer {
                isStarting = false
                if isReviewing { agent?.report(.inReview) }
            }
            await work(self, mine)
        }
    }

    /// Brings the window forward, checks everything once more and starts only what was approved, to the last byte.
    private func start(_ approved: SkillReviewPlan, generation mine: Int) async {
        guard mine == generation, !isClosed, let setupRun = setup.run, let window, mayGoOn() else { return }
        guard !setupRun.isBusyElsewhere() else { return refuseStart(.busy) }
        var handedOver = false
        defer { if !handedOver { setupRun.hands.release() } }
        let isInFront = await setupRun.hands.activate(window)
        guard !isClosed, mine == generation, mayGoOn() else { return }
        guard isFree() else { return }
        guard isInFront else { return fail(.unreadable) }
        await check(window)
        guard !isClosed, generation == mine + 1, self.window == window, let plan else { return }
        guard plan.digest == approved.digest, plan.canStart else { return refuseStart(.changed) }
        guard !setupRun.isBusyElsewhere() else { return refuseStart(.busy) }
        guard mayGoOn() else { return }
        let windows = setup.windows
        // An agent's consents are asked again at each of these, so also right before every message to the model.
        let isAllowed: @MainActor () -> Bool = { [weak self] in self?.mayGoOn() == true }
        var change: (@MainActor (SkillFieldEdit) async -> Bool)?
        if setupRun.fillsFields { change = { isAllowed() ? await setupRun.hands.change($0, in: window) : false } }
        let run = SkillRun(plan: plan, document: skill.document, catalogue: setup.catalogue, window: SkillRunWindow(
            canRead: { isAllowed() && windows.canRead(window) }, read: { isAllowed() ? await windows.read(window) : nil },
            press: { isAllowed() ? await setupRun.hands.press($0, in: window) : false },
            change: change, release: { setupRun.hands.release() },
            materialsStand: { [weak self] in
                guard let changed = await self?.changedEntries() else { return false }
                return isAllowed() && changed.isEmpty
            }
        ), files: plan.attachment == nil ? nil : fileGiver(over: window), recipient: { [weak self] in self?.currentRecipient() ?? approved.recipient },
           makeSession: setupRun.makeSession, sleep: sleep)
        // The view follows the run through this model.
        runState = run.$state.sink { [weak self, weak run] state in
            guard let self else { return }
            self.objectWillChange.send()
            switch state { // The run itself still has the old one.
            case .ready: break
            case .ended: self.noteWork(false)
            default: self.noteWork(true)
            }
            if let run, case .ended(let ending) = state {
                self.agent?.finish(Self.end(of: ending))
                self.endedAt = self.uptime()
                self.announce(SkillReviewText.ended(ending, of: run, isDamaged: self.isDamaged(run.plan)).spoken)
            }
        }
        runFile = run.$file.sink { [weak self] file in
            switch file {
            case .opening: self?.sheets?.opened(over: window)
            case .chosen:
                self?.sheets?.closed(over: window)
                self?.updateLastCopy { $0.isChosen = true }
            case .tried, .given, nil: break
            }
        }
        handedOver = true
        betweenSteps {
            self.approved = nil
            self.run = run
        }
        (doubtfulMove, doubtfulField) = (nil, nil)
        agent?.hasRun = true
        await run.start()
    }

    // MARK: The copy of the picture

    private func fileGiver(over window: SkillWindowHandle) -> SkillFileGiver? {
        guard let files = setup.run?.files, let image else { return nil }
        return SkillFileGiver(prepare: { [weak self] record in
            guard let self, self.mayGoOn(), self.image == image, image.record == record, self.unusedCopy == nil else { return false }
            guard let copy = try? await files.copies.prepare(image) else { return false }
            guard !self.isClosed, self.unusedCopy == nil else {
                copy.remove()
                return false
            }
            self.unusedCopy = copy
            return true
        }, isIntact: { [weak self] in
            // After it was given, the last one kept is this one.
            guard let self, let copy = self.unusedCopy ?? self.copies.last, copy.record == image.record else { return false }
            let isIntact = copy.isIntact()
            // The run and the note about the copy never disagree.
            if !isIntact { self.copyWasDamaged(copy.id, isAnnounced: false) }
            return isIntact
        }, discard: { [weak self] in
            self?.dropUnusedCopy()
        }, sheet: { [weak self] in
            guard self?.mayGoOn() == true else { return .unreadable }
            return await files.hands.sheet(over: window)
        }, mayGive: { [weak self] in
            self?.isClosed == false && self?.mayGoOn() == true && files.hands.mayGive(over: window)
        }, choose: { [weak self] sheet in
            guard let self, self.mayGoOn(), let plan = self.run?.plan, let copy = self.unusedCopy, copy.record == image.record else { return .withheld }
            // A copy that changed, or that nobody can watch, goes nowhere.
            let id = copy.id
            guard copy.watch({ [weak self] in self?.copyWasDamaged(id) }) else { return .withheld }
            // Before the sheet gets it: from here on nobody can be sure that the page doesn't need it.
            self.unusedCopy = nil
            self.keep(copy, for: plan)
            return await files.hands.choose(copy.url, in: sheet, over: window) ? .given : .unknown
        })
    }

    private func keep(_ copy: SkillHandoverCopy, for plan: SkillReviewPlan) {
        copies.append(copy)
        let kept = SkillKeptForm.Copy(id: copy.id, record: copy.record)
        if let index = keptForms.firstIndex(where: { $0.isForm(of: plan) }) {
            keptForms[index].copies.append(kept)
        } else {
            keptForms.append(SkillKeptForm(window: plan.windowIdentity, target: plan.target, copies: [kept]))
        }
    }

    private func updateLastCopy(_ change: (inout SkillKeptForm.Copy) -> Void) {
        guard let id = copies.last?.id else { return }
        update(id, change)
    }

    private func update(_ id: UUID, _ change: (inout SkillKeptForm.Copy) -> Void) {
        for form in keptForms.indices {
            guard let index = keptForms[form].copies.firstIndex(where: { $0.id == id }) else { continue }
            change(&keptForms[form].copies[index])
        }
    }

    private func dropUnusedCopy() {
        unusedCopy?.remove()
        unusedCopy = nil
    }

    /// Each copy by itself. `isAnnounced`: false when the end of the run says it anyway.
    private func copyWasDamaged(_ id: UUID, isAnnounced: Bool = true) {
        guard !isClosed, let form = keptForms.first(where: { $0.copies.contains { $0.id == id && !$0.isDamaged } }) else { return }
        update(id) { $0.isDamaged = true }
        // The form has a newer picture instead of this one.
        guard isAnnounced, form.inUse.contains(where: { $0.id == id }) else { return }
        announce(L10n.tr("skills.file.damaged"))
    }

    /// Works at once, also before the run itself has begun.
    func stopRun() {
        let end: MCPSkillEnd? = run != nil || !isWorking ? nil : question != nil ? .denied : .interrupted
        halt()
        if let end { _ = endsAgentRequest(end) }
    }

    private func halt() {
        if isWorking { endedAt = uptime() }
        startNotice = nil
        dropQuestion()
        interruption = nil
        approved = nil
        if isStarting, run == nil { invalidate() }
        run?.stop()
    }

    /// Back to the review after a run. Another run needs a new check and a new OK.
    func reviewAgain() {
        guard !isClosed, run?.ending != nil else { return }
        leaveRun()
        invalidate()
        // Before the user types anything that would be thrown away with the rest.
        _ = mayGoOn()
    }

    /// The same review with the next AI as the recipient. It starts from nothing: a new check, a new OK and a new conversation.
    func reviewWithSuccessor() {
        guard !isClosed, let run, successor != nil else { return }
        limited.append(run.plan.recipient)
        reviewAgain()
    }

    private func noteWork() {
        if !isBetweenSteps { noteWork(canInterrupt) }
    }

    /// The caller goes on at once with what tells the rest.
    private func betweenSteps(_ change: () -> Void) {
        isBetweenSteps = true
        change()
        isBetweenSteps = false
    }

    private func noteWork(_ isAtWork: Bool) {
        if wasAtWork, !isAtWork { Self.runIsOver.send(SkillUtterance(run: number, begun: number)) }
        wasAtWork = isAtWork
    }

    private func leaveRun() {
        guard let run else { return }
        runState = nil
        runFile = nil
        run.stop()
        doubtfulMove = run.moves.last.flatMap { $0.isConfirmed ? nil : $0.navigation }
        doubtfulField = run.fields.last { !$0.isConfirmed }?.role
        self.run = nil
    }

    // MARK: Interrupted by the user

    /// The user took the mouse or the keyboard.
    func userTookOver() { interrupt(.takeover) }

    /// Another command while a skill works or waits for a decision. True when it stays here: nobody else may act on it.
    func hold(_ words: String, source: InputSource) -> Bool { interrupt(.command(words, source)) }

    @discardableResult
    private func interrupt(_ cause: SkillInterruption.Cause) -> Bool {
        guard canInterrupt else { return false }
        // The way to the buttons goes by mouse, and it doesn't take the command back.
        if interruption != nil, cause == .takeover { return true }
        isAttemptRefused = false
        startNotice = nil
        if let run {
            generation += 1
            run.pause()
        } else if isStarting, interruption == nil {
            // Cancel only the pending check. The decision to continue will recheck this same approval.
            generation += 1
            if !isOver { stage = .edited }
        }
        interruption = SkillInterruption(cause: cause, shownAt: uptime())
        announce(SkillReviewText.interrupted(cause).spoken)
        return true
    }

    /// The same data and approval. The user's added words are dropped. The skill, the window, the values, the permission and the
    /// AI are checked again, and any difference ends in a new review.
    @discardableResult
    func continueUnchanged() -> Task<Void, Never>? {
        guard let interruption, isSettled, isDeliberate(shownAt: interruption.shownAt, button: "skills.run.continue"), mayGoOn(), isFree() else { return nil }
        betweenSteps { self.interruption = nil }
        isAttemptRefused = false
        startNotice = nil
        if let run { return begin { await $0.resume(run, generation: $1) } }
        guard let approved else {
            noteWork()
            return nil
        }
        return begin { await $0.start(approved, generation: $1) }
    }

    private func resume(_ run: SkillRun, generation mine: Int) async {
        guard mine == generation, run.canResume, let hands = setup.run?.hands, let window else { return }
        guard isFree() else { return run.stop() }
        var handedOver = false
        defer { if !handedOver { hands.release() } }
        let isInFront = await hands.activate(window)
        guard mine == generation, run.canResume else { return }
        guard await verifyRevision(mine) else { return }
        guard mine == generation, run.canResume else { return }
        guard isFree() else { return run.stop() }
        handedOver = true
        await run.resume(isInFront: isInFront)
    }

    /// Ends the skill and goes back to the data. A new start needs a new check and a new OK. Works at once.
    func changeData() {
        guard let interruption else { return }
        if case .command(let words, _) = interruption.cause { note = words }
        self.interruption = nil
        approved = nil
        leaveRun()
        invalidate()
        if mayGoOn() { agent?.report(.inReview) }
    }

    /// Ends the skill and hands the command over, to a conversation of its own that knows nothing of the skill. Not while the file
    /// sheet of the skill is open or nobody can tell: then the skill and the command go on waiting.
    @discardableResult
    func startNewTask() -> Task<Void, Never>? {
        guard let interruption, case .command(let words, let source) = interruption.cause, isSettled,
              isDeliberate(shownAt: interruption.shownAt, button: "skills.run.new_task"), isFree() else { return nil }
        guard let sheets, sheets.mayBeOpen else {
            stopRun()
            onNewTask(words, source)
            return nil
        }
        return Task {
            let isGone = await sheets.isGone()
            // Another decision or another command came first.
            guard self.interruption == interruption, isSettled, isFree() else { return }
            guard isGone else { return refuseStart(.sheetOpen) }
            stopRun()
            onNewTask(words, source)
        }
    }

    private func isFree() -> Bool {
        guard setup.run?.isBusyElsewhere() == true else { return true }
        refuseStart(.busy)
        return false
    }

    private func dropQuestion(cancelBar: Bool = true) {
        let wasOnBar = question?.isOnBar == true
        questionTimeout?.cancel()
        questionTimeout = nil
        barStartTask?.cancel()
        barStartTask = nil
        question = nil
        isAttemptRefused = false
        if cancelBar && wasOnBar {
            setup.cancelBarStartCard?()
        }
    }

    private func refuseStart(_ notice: StartNotice) {
        if notice == .expired, endsAgentRequest(.expired) { return }
        agent?.noteActivity()
        startNotice = notice
        announce(SkillReviewText.status(of: self).text)
    }

    private func fail(_ failure: Failure) {
        let ended = failure == .skillChanged && agent?.end == nil ? agent : nil
        tagsChoice = nil
        // A run that waits doesn't outlive this. What it did in the form stays in sight, and the result says why it ended.
        if let run, run.isPaused {
            if run.hasActed { run.endForChangedSkill() } else { leaveRun() }
        }
        if let ended {
            ended.finish(.failed(.skillChanged))
            forgetRequest()
        }
        stage = .failed(failure)
        if run == nil { announce(SkillReviewText.status(of: self).text) }
    }

    /// Forgets everything private and removes the copies. A late answer finds nothing to write to.
    func close() {
        // Closing the window refuses what was only asked for.
        agent?.finish(canInterrupt ? .interrupted : .denied)
        halt()
        dropUnusedCopy()
        copies.forEach { $0.remove() }
        copies = []
        keptForms = []
        image = nil
        imageProblem = nil
        runState = nil
        runFile = nil
        run = nil
        dropQuestion()
        startNotice = nil
        note = nil
        (doubtfulMove, doubtfulField) = (nil, nil)
        limited = []
        isClosed = true
        generation += 1
        window = nil
        bound = nil
        lastPlan = nil
        data = [:]
        given = [:]
        entries = [:]
        readEntry = nil
        givenImage = nil
        missingMaterials = []
        tagsChoice = nil
        changedFields = []
        request = SkillReviewRequest()
        stage = .start
    }
}

struct SkillStartQuestion: Equatable {
    let id = UUID()
    let digest: String
    let shownAt: TimeInterval
    var isOnBar = false
}

/// The private window of a review. It asks to be left out of recordings before anything private is put into it, whatever
/// the user chose to show, and its title names no skill. Menus and alerts follow it through `CaptureMenuVisibility`.
@MainActor
final class SkillReviewWindow: NSObject, ObservableObject, NSWindowDelegate {
    @Published var confirmsDiscard = false
    /// The page may still need the copy of the picture, so closing asks first.
    @Published var confirmsCopyRemoval = false
    private(set) var model: SkillReviewModel?
    private(set) var window: NSWindow?
    /// Whether a skill acts in another window right now. False while it waits for the user.
    var onActing: @MainActor (Bool) -> Void = { _ in }
    /// See `SkillReviewModel.onNewTask`. The window is closed by then, with everything private in it. Only the summary of a
    /// picture that a form got stays open, because closing it would take the file away from the page.
    var onNewTask: @MainActor (String, InputSource) -> Void = { _, _ in }
    /// Nil where no run gives files.
    let sheets: SkillSheetGuard?

    private let setup: SkillReviewSetup
    private let verify: (String) async throws -> VerifiedSkillSnapshot
    private let offscreen: Bool
    private let announce: @MainActor (String) -> Void
    private let yieldToPreviousApp: @MainActor () -> Void
    private let makeWindow: @MainActor (NSRect, NSWindow.StyleMask) -> NSWindow
    private var localization: AnyCancellable?
    private var running: AnyCancellable?
    private var acting: AnyCancellable?
    /// Stops noticing keys, clicks and scrolling in the review of an agent's start.
    private var stopNoticing: (@MainActor () -> Void)?
    /// Hands over the user's events in Hyperglide until the result is called. Replaced by tests, so none of them listens to real ones.
    var noticeEvents: @MainActor (_ onEvent: @escaping @MainActor (NSEvent) -> Void) -> @MainActor () -> Void = { onEvent in
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]) { event in
            onEvent(event)
            return event
        }
        return { if let monitor { NSEvent.removeMonitor(monitor) } }
    }

    static let defaultContentSize = NSSize(width: 640, height: 600)
    static let minimumContentSize = NSSize(width: 480, height: 420)

    init(setup: SkillReviewSetup, verify: @escaping (String) async throws -> VerifiedSkillSnapshot, offscreen: Bool = false,
         announce: @escaping @MainActor (String) -> Void, yieldToPreviousApp: @escaping @MainActor () -> Void,
         makeWindow: @escaping @MainActor (NSRect, NSWindow.StyleMask) -> NSWindow = {
             UIEditableWindow(contentRect: $0, styleMask: $1, backing: .buffered, defer: true)
         }) {
        self.setup = setup
        self.verify = verify
        self.offscreen = offscreen
        self.announce = announce
        self.yieldToPreviousApp = yieldToPreviousApp
        self.makeWindow = makeWindow
        sheets = setup.run?.files.map { SkillSheetGuard(hands: $0.hands) }
        // Before the first copy of this process.
        setup.run?.files?.copies.removeLeftovers()
    }

    /// A form got a picture and its copy is still kept for it. Quitting asks about it.
    var keepsCopies: Bool { model?.keepsCopies == true }
    /// A form may still need its copy, or a file sheet that a skill opened may still wait. Quitting ends both unfinished.
    var hasOpenHandover: Bool { keepsCopies || sheets?.mayBeOpen == true }
    /// Quitting now would cut a skill off, leave its file sheet behind, or take a file away from a page that may still need it.
    var updateBlocker: UpdateBlocker? {
        if model?.isWorking == true { return .task }
        return sheets?.mayBeOpen == true ? .skillSheet : keepsCopies ? .skillFile : nil
    }

    var offersRuns: Bool { setup.run != nil }
    /// No review is there that still means something to the user: not even a summary, typed data or an unfinished file. A file
    /// sheet that a run left behind is another matter: only `sheets.isGone()` can tell, and that looks at another window.
    var isFreeForAgent: Bool { model.map { $0.isOver && !$0.isWorking && !$0.keepsCopies && !$0.hasInput } ?? true }

    /// False when the request is too long, or another review with something typed in it is open. Reads nothing.
    /// `agent`: the start this review is for. It never changes anything that is already there.
    /// `verify`: for a skill that isn't in the library yet.
    @discardableResult
    func open(_ skill: VerifiedSkillSnapshot, request: SkillReviewRequest = SkillReviewRequest(), agent: SkillAgentRequest? = nil,
              verify: ((String) async throws -> VerifiedSkillSnapshot)? = nil) -> Bool {
        guard !request.isTooLong, agent == nil || (isFreeForAgent && sheets?.mayBeOpen != true) else { return false }
        if let model {
            // Only reuse an already-open review when both the skill revision AND the full request match;
            // different arguments must never be silently dropped.
            if !model.isOver,
               model.skill == skill,
               model.request == request,
               !request.origin.isAgent {
                show()
                return true
            }
            if model.hasInput || model.isWorking || model.keepsCopies {
                show()
                confirmsDiscard = !model.isWorking && !model.keepsCopies
                confirmsCopyRemoval = !model.isWorking && model.keepsCopies
                return false
            }
            closeNow()
        }
        let model = SkillReviewModel(skill: skill, request: request, agent: agent, setup: setup, verify: verify ?? self.verify, announce: announce)
        model.sheets = sheets
        model.onNewTask = { [weak self] words, source in
            if self?.keepsCopies != true { self?.closeNow() }
            self?.onNewTask(words, source)
        }
        self.model = model
        let window = makeWindow(NSRect(origin: .zero, size: Self.defaultContentSize), [.titled, .closable, .resizable, .miniaturizable])
        // First of all, before any content.
        window.sharingType = .none
        window.isRestorable = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = SettingsTheme.nsCanvas
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        if !offscreen { window.collectionBehavior.insert(.moveToActiveSpace) }
        localization = AppLocalization.shared.$revision.sink { [weak window] _ in
            window?.title = L10n.format("skills.review.window_title", Brand.name)
        }
        let host = NSHostingView(rootView: SkillReviewView(model: model, controller: self))
        host.sizingOptions = []
        window.contentView = host
        window.contentMinSize = Self.minimumContentSize
        window.setContentSize(Self.defaultContentSize)
        window.center()
        window.delegate = self
        self.window = window
        // Stop stays at hand while Hyperglide moves in another window. The keyboard stays there too.
        // A start that was refused stays in sight as well.
        running = model.$run.combineLatest(model.$isStarting, model.$startNotice, model.$interruption)
            .sink { [weak window] run, isStarting, notice, interruption in
                window?.level = run != nil || isStarting || notice != nil || interruption != nil ? .floating : .normal
            }
        // `isStarting` lasts as long as the work itself, also after a pause.
        acting = model.$isStarting.combineLatest(model.$interruption).map { $0 && $1 == nil }.removeDuplicates()
            .sink { [weak self] isActing in
                self?.onActing(isActing)
                if !isActing { self?.showWithoutKeyboard() }
            }
        if let agent { watch(agent, model) }
        show()
        return true
    }

    private func watch(_ agent: SkillAgentRequest, _ model: SkillReviewModel) {
        stopNoticing?()
        stopNoticing = noticeEvents { [weak self, weak agent] event in
            if let window = self?.window, Self.isActivity(event, in: window) { agent?.noteActivity() }
        }
        agent.watchIdle(isReviewing: { [weak model] in model?.isReviewing == true }, onIdle: { [weak self, weak model] in
            guard let self, let model, self.model === model else { return }
            model.endAgentRequest(.expired)
            // A form may still need the copy of its picture.
            guard !self.keepsCopies else { return }
            if let window = self.window, let sheet = window.attachedSheet { window.endSheet(sheet) }
            self.closeNow()
        })
    }

    /// Also in a sheet over it, such as a question or the choice of a picture.
    static func isActivity(_ event: NSEvent, in review: NSWindow) -> Bool {
        guard !UISyntheticInputFilter.isSynthetic(event) else { return false }
        var touched = event.window
        while let window = touched, window !== review { touched = window.sheetParent }
        return touched != nil
    }

    private func show() {
        guard let window else { return }
        if offscreen {
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderFrontRegardless()
        } else {
            NSApp.activate()
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// The choice, or the result, comes into sight. The keyboard stays where the user is.
    private func showWithoutKeyboard() {
        guard let window, window.isVisible || window.isMiniaturized, !offscreen else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.orderFrontRegardless()
    }

    /// The first close only stops a run, so its result can still be read. A second one that follows at once, or a key held down,
    /// was still meant for Stop.
    func requestClose() {
        if model?.isWorking == true { model?.stopRun(); return }
        guard model?.hasJustEnded != true, model?.currentInput()?.isRepeat != true else { return }
        if keepsCopies { confirmsCopyRemoval = true; return }
        if model?.run != nil { return closeNow() }
        if model?.hasInput == true { confirmsDiscard = true } else { closeNow() }
    }

    /// The copies of pictures go with it.
    func closeNow() {
        confirmsDiscard = false
        confirmsCopyRemoval = false
        window?.close()
    }

    static func askForImage(over window: NSWindow?) async -> URL? {
        guard let window else { return nil }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.png, .jpeg]
        panel.prompt = L10n.tr("skills.file.panel.choose")
        panel.message = L10n.tr("skills.file.panel.message")
        panel.sharingType = .none
        return await withCheckedContinuation { continuation in
            panel.beginSheetModal(for: window) { continuation.resume(returning: $0 == .OK ? panel.url : nil) }
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        requestClose()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        let closed = window
        model?.close()
        model = nil
        window = nil
        localization = nil
        running = nil
        acting = nil
        stopNoticing?()
        stopNoticing = nil
        onActing(false)
        confirmsDiscard = false
        confirmsCopyRemoval = false
        closed?.contentView = nil
        guard !offscreen, !NSApp.windows.contains(where: { $0 !== closed && $0.isVisible && $0.styleMask.contains(.titled) }) else { return }
        yieldToPreviousApp()
    }
}
