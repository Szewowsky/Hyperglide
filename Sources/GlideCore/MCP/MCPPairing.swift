import Foundation

/// The question shown in Hyperglide: does the user see the same code in their client?
public struct MCPPairingCard: Equatable, Sendable, Identifiable {
    public let id: UUID
    /// For comparing by eye. It isn't a password: nothing accepts it.
    public let code: String
    /// Of a permanent connection: its name in Hyperglide. Otherwise what the client says about itself, cleaned up for
    /// display; any client can say the same.
    public let clientName: String?
    public let connectionID: String?
    /// The approval lasts until the user disconnects it, not only until this channel closes.
    public let isPermanent: Bool
    /// What the user can allow now, each off at first: only what some tool ready in this version needs.
    public let offered: [MCPGrant]
    /// What the user allowed last time. A reminder; it turns nothing on.
    public let lastGrants: Set<MCPGrant>
    /// On the `MCPClock`.
    public let deadline: UInt64
}

public enum MCPClock {
    /// Nanoseconds that also pass while the Mac sleeps and that a changed date doesn't move.
    public static let now: @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }
}

/// The one card that may wait for an answer, and who was refused. What an approved channel may do is up to `MCPAccess`.
/// No clocks or timers of its own: every call says what time it is.
struct MCPPairing {
    enum Status: Equatable {
        /// `secondsLeft` is rounded up.
        case waiting(code: String, secondsLeft: Int)
        /// The user said no. Stays until the channel ends, so a client can't ask again and again.
        case denied
        /// Another channel's card waits for the user. No code and no queue.
        case busy
    }

    static let cardLifetime: UInt64 = 60 * NSEC_PER_SEC

    private let lifetime: UInt64
    private(set) var card: MCPPairingCard?
    private var asking: UUID?
    private var denied: Set<UUID> = []

    init(lifetime: UInt64 = cardLifetime) {
        self.lifetime = lifetime
    }

    /// The state of a channel that isn't approved. Without a card or a "no" it starts an attempt, unless a card already
    /// waits. Reading an attempt in progress changes neither its code nor its time.
    /// - Parameter makeCard: a new card with the given deadline.
    mutating func status(of channel: UUID, now: UInt64, makeCard: (UInt64) -> MCPPairingCard) -> Status {
        if denied.contains(channel) { return .denied }
        expire(now: now)
        if card != nil, asking != channel { return .busy }
        let current = card ?? makeCard(now + lifetime)
        card = current
        asking = channel
        let left = (current.deadline - now + NSEC_PER_SEC - 1) / NSEC_PER_SEC
        return .waiting(code: current.code, secondsLeft: Int(left))
    }

    /// Whether `status` could bring up a new card for this channel.
    mutating func mayAsk(_ channel: UUID, now: UInt64) -> Bool {
        expire(now: now)
        return card == nil && !denied.contains(channel)
    }

    /// The user's answer to the card they saw, and the channel it was about. nil when that card is gone: a late click
    /// never answers another one.
    mutating func answer(_ id: UUID, approve: Bool, now: UInt64) -> UUID? {
        expire(now: now)
        guard let card, card.id == id, let channel = asking else { return nil }
        if !approve { denied.insert(channel) }
        dropCard()
        return channel
    }

    mutating func expire(now: UInt64) {
        if let card, card.deadline <= now { dropCard() }
    }

    mutating func close(_ channel: UUID) {
        denied.remove(channel)
        if asking == channel { dropCard() }
    }

    private mutating func dropCard() {
        card = nil
        asking = nil
    }

    @Sendable static func randomCode() -> String {
        // The system's generator is cryptographic and `random(in:)` has no bias.
        String(format: "%06d", Int.random(in: 0...999_999))
    }

    /// A name from outside, safe to show on a card: one line, no invisible or direction-changing characters.
    static func displayable(_ text: String?) -> String? {
        guard let text else { return nil }
        let hidden: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator,
                                                    .surrogate, .privateUse, .unassigned]
        let visible = String(String.UnicodeScalarView(text.unicodeScalars.prefix(512).filter {
            !hidden.contains($0.properties.generalCategory)
        }))
        let trimmed = String(visible.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        return trimmed.isEmpty ? nil : trimmed
    }
}
