// Nested lists in the sidebar and the list pickers
// (`spec/nested-lists-plan.md`), the port of the web's
// `js/web/src/listTree.ts`. The core resolves every list's parent
// (`ListInfo.parent`); this only lays the active lists out in tree
// order, each top-level list in the doc's order followed by its
// children in the doc's order, and maps a sidebar drop to
// `Engine.place_list` calls. Nothing here decides who is under whom.
//
// Foundation-only, so it takes lists as `ListTreeEntry` (an id and its
// resolved parent), not `ListInfo`.

import Foundation

/// A list as the tree needs it: active (archived lists left out by the
/// caller), with the core's resolved parent.
public struct ListTreeEntry: Equatable {
    public var id: String
    public var parent: String?

    public init(id: String, parent: String? = nil) {
        self.id = id
        self.parent = parent
    }
}

public struct ListTreeRow: Equatable {
    public var id: String
    /// 0 at top level, 1 under a parent. Never deeper.
    public var depth: Int
    /// The list it is shown under, at depth 1.
    public var parent: String?
    /// Active lists shown under this one (folded or not).
    public var childCount: Int

    public init(id: String, depth: Int, parent: String? = nil, childCount: Int = 0) {
        self.id = id
        self.depth = depth
        self.parent = parent
        self.childCount = childCount
    }
}

public enum ListTree {
    /// `lists` (active, in the doc's order) in tree order. With
    /// `folded`, the children of a folded parent are left out; the
    /// parent row stays, with its `childCount`.
    public static func rows(_ lists: [ListTreeEntry], folded: (String) -> Bool = { _ in false }) -> [ListTreeRow] {
        // The core never names an archived or nested list as a parent,
        // so a child's parent is always a top-level active row; one that
        // isn't (rows caught mid-update) shows at top level rather than
        // vanishing.
        let topLevel = Set(lists.filter { $0.parent == nil }.map(\.id))
        func shownUnder(_ l: ListTreeEntry) -> String? {
            l.parent.flatMap { topLevel.contains($0) ? $0 : nil }
        }
        var children: [String: [String]] = [:]
        for l in lists {
            if let p = shownUnder(l) { children[p, default: []].append(l.id) }
        }
        var out: [ListTreeRow] = []
        for l in lists where shownUnder(l) == nil {
            let kids = children[l.id] ?? []
            out.append(ListTreeRow(id: l.id, depth: 0, childCount: kids.count))
            if folded(l.id) { continue }
            out += kids.map { ListTreeRow(id: $0, depth: 1, parent: l.id) }
        }
        return out
    }

    public struct Placement: Equatable {
        public var id: String
        public var parent: String?
        public var before: String?

        public init(id: String, parent: String?, before: String?) {
            self.id = id
            self.parent = parent
            self.before = before
        }
    }

    /// The `place_list` calls for a sidebar move of `keys` to the gap
    /// above `before` (nil: the end), in `rows` (the shown tree), in
    /// order.
    ///
    /// With `depth` (a drag under the dnd's depth policy, which clamped
    /// it): at 1 the lists join the group of the nearest top-level row
    /// above the gap, above the row under the gap when that is in the
    /// group, else at the group's end; at 0 they go to top level above
    /// the row under the gap. Without (a keyboard move): the group of
    /// the row under the gap, and a list with children (`hasChildren`)
    /// dropped inside a group lands at top level after it. A moved child
    /// whose parent moves too rides along with no call of its own.
    public static func drop(
        rows: [ListTreeRow],
        keys: [String],
        before beforeKey: String?,
        depth: Int?,
        hasChildren: (String) -> Bool
    ) -> [Placement] {
        let byId = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let moved = keys.filter { byId[$0] != nil }
        let movedSet = Set(moved)
        let leads = moved.filter { id in
            byId[id]!.parent.map { !movedSet.contains($0) } ?? true
        }
        let rest = rows.filter { !movedSet.contains($0.id) }
        let below = beforeKey.flatMap { byId[$0] }
        if let depth {
            let belowAt = below.flatMap { b in rest.firstIndex { $0.id == b.id } } ?? rest.count
            let above = belowAt > 0 ? rest[belowAt - 1] : nil
            let parent: String? = depth >= 1 ? above.flatMap { $0.depth == 0 ? $0.id : $0.parent } : nil
            let before = parent != nil ? (below?.depth == 1 ? below?.id : nil) : below?.id
            return leads.map { Placement(id: $0, parent: parent, before: before) }
        }
        // The first top-level row after `group`'s rows in `rest`, or nil.
        func afterGroup(_ group: String) -> String? {
            guard let at = rest.firstIndex(where: { $0.id == group }) else { return nil }
            return rest[(at + 1)...].first { $0.depth == 0 }?.id
        }
        return leads.map { id in
            guard let below else { return Placement(id: id, parent: nil, before: nil) }
            if below.depth == 1, let p = below.parent {
                return hasChildren(id) || id == p
                    ? Placement(id: id, parent: nil, before: afterGroup(p))
                    : Placement(id: id, parent: p, before: below.id)
            }
            return Placement(id: id, parent: nil, before: below.id)
        }
    }
}
