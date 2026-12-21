import CoreGraphics
import Foundation

/// Depth from the gap (`spec/nested-lists-plan.md` "Drag", the web's
/// `core/depth.ts`): an optional policy that lets sideways movement pick
/// how deep a drop lands, for a tree of at most `maxDepth` levels drawn
/// as flat rows. The vertical position picks the gap as before; this
/// clamps the depth to what that gap allows.
public struct DndDepthPolicy {
    /// Points of sideways movement per level; also the placeholder's
    /// indent and the rails' step.
    public var indent: CGFloat
    /// The deepest a row may sit (1 for one level of nesting).
    public var maxDepth: Int
    /// A row's own depth, 0 at top level.
    public var depthOf: (String) -> Int
    /// The rows that ride along when `key` is dragged (its shown
    /// children), in order. They leave the list with it and are never
    /// candidate gaps.
    public var childrenOf: (String) -> [String]
    /// Whether a dragged `key` must stay at top level: it has children,
    /// shown or not. The web reads this off `childrenOf`, so a folded
    /// parent there could be offered a nesting drop the core refuses;
    /// here the host says. Defaults to `childrenOf` being non-empty.
    public var hasChildren: ((String) -> Bool)?

    public init(
        indent: CGFloat,
        maxDepth: Int,
        depthOf: @escaping (String) -> Int,
        childrenOf: @escaping (String) -> [String],
        hasChildren: ((String) -> Bool)? = nil
    ) {
        self.indent = indent
        self.maxDepth = maxDepth
        self.depthOf = depthOf
        self.childrenOf = childrenOf
        self.hasChildren = hasChildren
    }

    /// Whether a drag of `keys` may nest: none of them has children.
    public func canNest(_ keys: [String]) -> Bool {
        !keys.contains { hasChildren?($0) ?? !childrenOf($0).isEmpty }
    }
}

public struct DndDepthDrop: Equatable {
    /// The gap, an index into the collapsed order (its count: the end).
    public var index: Int
    public var depth: Int
    /// At depth > 0, the rows of the group the drop joins: its
    /// top-level row and the rows under it, in order. Empty at depth 0.
    public var group: [String]

    public init(index: Int, depth: Int, group: [String]) {
        self.index = index
        self.depth = depth
        self.group = group
    }
}

/// Resolve a drop at gap `index` of `order` (the collapsed order) for a
/// drag that started at `startDepth` and has moved `dx` points sideways.
/// `canNest` is false when a dragged row has children: it stays at top
/// level.
///
///     min   = depth of the row below the gap (0 if none)
///     max   = 0 if the drag can't nest,
///             otherwise min(depth of the row above + 1, maxDepth)
///     depth = clamp(startDepth + round(dx / indent), min, max)
///
/// A gap where `min > max` (inside a group, for a drag that can't nest)
/// takes no drop: the index moves down to the first gap past the group.
public func dndResolveDepthDrop(
    order: [String],
    index: Int,
    startDepth: Int,
    dx: CGFloat,
    canNest: Bool,
    policy: DndDepthPolicy
) -> DndDepthDrop {
    func depthAt(_ i: Int) -> Int {
        order.indices.contains(i) ? policy.depthOf(order[i]) : 0
    }
    func bounds(_ i: Int) -> (min: Int, max: Int) {
        let lo = i < order.count ? depthAt(i) : 0
        let above = i > 0 ? depthAt(i - 1) + 1 : 0
        return (lo, canNest ? min(above, policy.maxDepth) : 0)
    }
    var i = max(0, min(index, order.count))
    var b = bounds(i)
    while b.min > b.max, i < order.count {
        i += 1
        b = bounds(i)
    }
    // JS `Math.round`: halves go up, so -0.5 is 0.
    let wanted = startDepth + Int((dx / policy.indent + 0.5).rounded(.down))
    let depth = max(b.min, min(wanted, b.max))
    var group: [String] = []
    if depth > 0 {
        // The nearest row above at a shallower depth heads the group.
        var head = i - 1
        while head >= 0, depthAt(head) >= depth { head -= 1 }
        if head >= 0 {
            group.append(order[head])
            var j = head + 1
            while j < order.count, depthAt(j) >= depth {
                group.append(order[j])
                j += 1
            }
        }
    }
    return DndDepthDrop(index: i, depth: depth, group: group)
}

/// The keys a drag of `selected` carries: each selected row followed
/// by the rows that ride along with it, in `order`, each once.
public func dndWithRiders(order: [String], selected: [String], policy: DndDepthPolicy) -> [String] {
    var carried = Set(selected)
    for key in selected { carried.formUnion(policy.childrenOf(key)) }
    return order.filter { carried.contains($0) }
}
