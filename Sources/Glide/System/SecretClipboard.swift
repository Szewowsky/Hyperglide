import AppKit

/// The few things done to a pasteboard here, so that tests never touch a real one.
@MainActor
protocol SecretBoard: AnyObject {
    var changeCount: Int { get }
    /// Replaces everything with one item. Returns the change count it left, or nil when it didn't take it or something
    /// else was written meanwhile.
    func replace(with values: [NSPasteboard.PasteboardType: String], onlyThisMac: Bool) -> Int?
    func empty()
}

extension NSPasteboard: SecretBoard {
    func replace(with values: [NSPasteboard.PasteboardType: String], onlyThisMac: Bool) -> Int? {
        // Otherwise Universal Clipboard would offer it on the user's other devices.
        let item = NSPasteboardItem()
        for (type, value) in values where !item.setString(value, forType: type) { return nil }
        let stamp = prepareForNewContents(with: onlyThisMac ? .currentHostOnly : [])
        guard changeCount == stamp, writeObjects([item]) else {
            if changeCount == stamp { clearContents() }
            return nil
        }
        return changeCount == stamp ? stamp : nil
    }

    func empty() { clearContents() }
}

/// Hands a secret over through the clipboard: marked as concealed, which the Shelf and clipboard managers leave alone, and
/// taken away after a minute, unless something newer is there.
@MainActor
final class SecretClipboard: ObservableObject {
    static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    static let lifetime: Duration = .seconds(60)

    @Published private(set) var holdsSecret = false
    private let board: SecretBoard
    private let sleep: @Sendable (Duration) async throws -> Void
    private var stamp: Int?
    private var wiping: Task<Void, Never>?

    init(board: SecretBoard, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.board = board
        self.sleep = sleep
    }

    func copySecret(_ secret: String) -> Bool {
        guard let stamp = board.replace(with: [.string: secret, Self.concealed: ""], onlyThisMac: true) else { return false }
        forget()
        self.stamp = stamp
        holdsSecret = true
        wiping = Task { [weak self, sleep] in
            do { try await sleep(Self.lifetime) } catch { return }
            guard !Task.isCancelled else { return }
            self?.wipe()
        }
        return true
    }

    /// Something that isn't secret, on the user's request.
    func copy(_ text: String) -> Bool { copyStamped(text) != nil }

    /// The same, for a text that may have to be taken back: returns the change count it left, or nil when not copied.
    func copyStamped(_ text: String) -> Int? {
        guard let stamp = board.replace(with: [.string: text], onlyThisMac: false) else { return nil }
        forget()
        return stamp
    }

    /// Only the text that left this change count. Whatever came later stays, a secret with its own minute too.
    func takeBack(_ stamp: Int) {
        if board.changeCount == stamp { board.empty() }
    }

    /// Only the entry written here. Whatever came later stays.
    func wipe() {
        if let stamp, board.changeCount == stamp { board.empty() }
        forget()
    }

    private func forget() {
        wiping?.cancel()
        wiping = nil
        stamp = nil
        if holdsSecret { holdsSecret = false }
    }
}
