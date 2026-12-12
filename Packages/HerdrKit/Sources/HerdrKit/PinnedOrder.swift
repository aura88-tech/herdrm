import Foundation

/// The order of pinned agents, kept on this Mac and changed by dragging. An id that
/// is not in the list sorts after every listed one.
public enum PinnedOrder {
    public static func rank(of id: String, in order: [String]) -> Int {
        order.firstIndex(of: id) ?? Int.max
    }

    /// `order` with `group` (the pinned ids of one tab, kept together) moved in front of
    /// or behind `target` (another tab's). Nil when there is nothing to do: an empty or
    /// unknown group or target, or the two overlap.
    public static func moving(
        _ group: [String],
        onto target: [String],
        placeAfter: Bool,
        in order: [String]
    ) -> [String]? {
        guard !group.isEmpty, !target.isEmpty,
              Set(group).isDisjoint(with: target),
              group.allSatisfy(order.contains), target.allSatisfy(order.contains)
        else { return nil }
        var rest = order.filter { !group.contains($0) }
        let positions = target.compactMap { rest.firstIndex(of: $0) }
        guard let anchor = placeAfter ? positions.max().map({ $0 + 1 }) : positions.min() else { return nil }
        rest.insert(contentsOf: group, at: anchor)
        return rest
    }
}
