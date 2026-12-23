import Foundation

/// Which Shelf entries are highlighted. `order` is always the list as the user sees it (filter and search applied), so
/// nothing that isn't on screen can join a selection of several.
struct ShelfSelection: Equatable {
    private(set) var ids: Set<UUID> = []
    /// Where a range starts: the entry clicked last without ⇧.
    private var anchor: UUID?
    /// The end that the arrow keys move.
    private var lead: UUID?

    init(_ id: UUID? = nil) {
        if let id { ids = [id] }
        anchor = id
        lead = id
    }

    init(ids: Set<UUID>) { self.ids = ids }

    var isMultiple: Bool { ids.count > 1 }

    /// The one selected entry. Nil also when several are selected: none of them is “the selected entry”.
    var single: UUID? { ids.count == 1 ? ids.first : nil }

    /// The highlighted rows. When the selection isn't on the list, the first row stands in for it.
    func shown(in order: [UUID]) -> Set<UUID> {
        let visible = ids.intersection(order)
        return visible.isEmpty ? Set(order.prefix(1)) : visible
    }

    /// The last selected entry can't be taken away: the Shelf always shows one.
    mutating func toggle(_ id: UUID, in order: [UUID]) {
        guard order.contains(id) else { return }
        var next = shown(in: order)
        if next.contains(id) {
            guard next.count > 1 else { return }
            next.remove(id)
        } else {
            next.insert(id)
        }
        ids = next
        anchor = id
        lead = id
    }

    mutating func extend(to id: UUID, in order: [UUID]) {
        guard let end = order.firstIndex(of: id), let first = mark(anchor, in: order),
              let start = order.firstIndex(of: first) else { return }
        ids = Set(order[min(start, end)...max(start, end)])
        anchor = first
        lead = id
    }

    mutating func selectAll(in order: [UUID]) {
        guard !order.isEmpty else { return }
        ids = Set(order)
        anchor = order.first
        lead = order.last
    }

    /// Back to one entry: the one a range would start from.
    mutating func collapse(in order: [UUID]) { self = ShelfSelection(mark(anchor, in: order)) }

    /// One step with an arrow key. Returns the row to scroll to.
    mutating func move(by delta: Int, extending: Bool, in order: [UUID]) -> UUID? {
        guard let from = mark(lead, in: order), let index = order.firstIndex(of: from) else { return nil }
        let target = order[min(max(index + delta, 0), order.count - 1)]
        if extending { extend(to: target, in: order) } else { self = ShelfSelection(target) }
        return target
    }

    mutating func keep(_ remaining: [UUID]) { ids.formIntersection(remaining) }

    /// `id` while it is highlighted, otherwise the first highlighted row.
    private func mark(_ id: UUID?, in order: [UUID]) -> UUID? {
        let highlighted = shown(in: order)
        if let id, highlighted.contains(id) { return id }
        return order.first(where: highlighted.contains)
    }
}
