/// Where the selection goes when rows leave a list: filing one item
/// after another (the move panel) goes on to the next.
public enum RowAdvance {
    /// The row after the last of `leaving` in `order`; the nearest one
    /// above it when nothing follows. Nil when none of `leaving` is in
    /// `order`, or no row is left.
    public static func next(in order: [String], leaving: Set<String>) -> String? {
        guard let last = order.lastIndex(where: leaving.contains) else { return nil }
        if last + 1 < order.count { return order[last + 1] }
        return order.last { !leaving.contains($0) }
    }
}
