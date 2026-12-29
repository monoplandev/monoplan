// A workspace's lists in the sidebar, on `DndListView` (`apple/MonoplanDnd`,
// the web's list component on AppKit): drag one to reorder or nest,
// through `Engine.placeList` (no keyboard reorder: the sidebar never
// takes focus, 2026-12-20) (spec/mac-dnd-plan.md phase 3, the list
// reorder half). The web's nav does the same with its own component
// (`nav.tsx` `onReorder`).
//
// Nested lists (`spec/nested-lists-plan.md`, the web's `nav.tsx` and
// `listTree.ts`): the rows are in tree order (`ListTree`), a child
// indented by the icon slot and its gap. A parent shows a caret in
// place of its icon on hover, which folds the group without opening
// the list; no cue at rest. The fold is this Mac's, by list id
// (`MainWindowModel.foldedLists`), and a folded parent shows the
// selection while one of its children is open. The drag is on the
// dnd's depth policy: a parent's shown children ride with it, the
// sideways distance picks the depth where the gap allows, the list it
// would go under is outlined as a right-clicked row is, a folded
// parent hovered for 600 ms unfolds (and stays so), and the drop maps
// through `ListTree.drop` to one `placeList` call.
//
// The rest of the sidebar stays a SwiftUI `List`: the lenses (the one
// Inbox among them) and each workspace's heading.
// This is one row of that list, as tall as its lists, set into the
// `List` with no row insets and `bleed` wider than the cell each side,
// so its rows and their selection line up with the system rows above
// and below (measured off-screen against a sidebar `List`, macOS 26,
// 2026-11-22: cell x 16–204 of a 220 pt sidebar, selection 10–210,
// radius 8, icon column centred 27.25, title at 42, 28 pt rows).
//
// Items dragged from the list on screen drop onto these rows too: the
// block is one `SidebarDropZone` (`SidebarDrop.swift`), lighting the
// row under the drag.
//
// Its selection is its own: the list shown, when it is one of these.
// The `List` has no selection either: its rows draw their own grey
// selection to match these (`MainWindowView.sidebar`).

import AppKit
import MonoplanCore
import MonoplanDnd
import MonoplanDndCore
import MonoplanMacKit
import SwiftUI

struct SidebarLists: NSViewRepresentable {
    /// A count's type size, the lens rows' too: a point under the
    /// labels' 13.
    static let countSize: CGFloat = 12
    /// A sidebar row's height (`sidebarRowSize` small, with `navRow`'s
    /// 4 pt more).
    static let rowHeight: CGFloat = 28
    /// How far the rows reach past the `List`'s cell either side: the
    /// system's selection does.
    static let bleed: CGFloat = 6

    /// The workspace these are the lists of; nil is Home.
    let workspace: String?
    /// The workspace's active lists, in its order (`NavSection.userLists`).
    let lists: [ListInfo]
    /// The rows shown: `lists` in tree order, a folded group's children
    /// left out (`MainWindowModel.sidebarRows`).
    let rows: [ListTreeRow]
    /// Lists whose group is folded on this Mac.
    let folded: Set<String>
    /// The list shown, if it is one of these.
    let selected: String?
    /// Each list's open count at its trailing edge (the preference).
    let counts: Bool
    /// The window is key: the labels in `PaneColor.navText`, else the
    /// dimmer `navTextInactive`.
    let active: Bool
    /// Paper or Glass: the selected and hovered rows' fills
    /// (`PaneColor.navSelected` / `navHover`).
    let theme: ThemePreference
    let select: (String) -> Void
    /// A drop, as `ListTree.drop` mapped it. False when it changes
    /// nothing (the rows go back to the tree as it is).
    let place: ([ListTree.Placement]) -> Bool
    /// Fold or unfold the group under a list.
    let setFolded: (String, Bool) -> Void
    /// Archive, from the row's right-click menu (it confirms first
    /// when the list has open items).
    let archive: (ListInfo) -> Void
    /// Delete, from the row's right-click menu (it confirms first).
    let delete: (ListInfo) -> Void
    /// Write a list's icon (`ListIcon.stored`; nil clears it), from
    /// the picker the row's "Change Icon…" opens.
    let setIcon: (ListInfo, String?) -> Void
    /// The window's drop zones: each row here takes dropped items.
    let drops: SidebarDrops

    /// The block's height for `count` lists.
    static func height(_ count: Int) -> CGFloat { CGFloat(count) * rowHeight }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> DndListView {
        var config = DndConfig()
        config.itemHeight = Self.rowHeight
        // One list at a time is shown, and dragged.
        config.multi = false
        let list = DndListView(config: config)
        list.scrolls = false
        // The sidebar never has the keyboard (`MainSplit`'s
        // `focusContent`): a click picks a list and the keyboard goes
        // to its rows.
        list.takesFocus = false
        list.dataSource = context.coordinator
        list.delegate = context.coordinator
        list.selectionInset = 0
        list.selectionRadius = 8
        // The SwiftUI rows' selection, focused or not, as the web
        // nav's; its colour is the theme's (`apply`).
        list.applyTokens(ground: .surface1)
        // A list's menu is that list's, selected or not: outlined
        // always, with no wash (the web's `.nav-item[data-expanded]`).
        list.menuActsOnSelection = false
        list.menuWashColor = nil
        // A nav row's fill is neutral, never the blue: the nav's own
        // inks stay on it.
        list.lightSelectionAppearance = nil
        list.darkSelectionAppearance = nil
        // The list a nesting drop goes under is outlined as a
        // right-clicked row is (the web's `data-drop-group-head`).
        list.outlinesDropGroupHead = true
        context.coordinator.attach(list)
        drops.add(context.coordinator)
        return list
    }

    func updateNSView(_ list: DndListView, context: Context) {
        context.coordinator.apply(self, to: list)
    }

    final class Coordinator: NSObject, DndListDataSource, DndListDelegate, SidebarDropZone {
        var parent: SidebarLists
        private var rows: [String: ListInfo] = [:]
        /// The rows shown, in tree order, and by id.
        private var tree: [ListTreeRow] = []
        private var treeRows: [String: ListTreeRow] = [:]
        /// The row the pointer is on: a parent's caret shows there.
        private var hovered: String?
        /// A list drag is over a folded parent: it unfolds when this
        /// fires (the web's 600 ms).
        private var unfoldTimer: Timer?
        private var unfoldFor: String?
        /// Inside `apply`: the list's own notices are not the user's.
        private var applying = false
        private weak var list: DndListView?
        /// On the row items would drop on, under the rows (which are
        /// clear), as the drop slot's shade is.
        private let highlight = SidebarDropHighlight()
        /// The list `highlight` is on.
        private var lit: String?
        /// Under the row the pointer is on, as the SwiftUI rows' hover
        /// fill; never the selected row, which has its own.
        private let hover = SidebarHoverShade()
        /// Tells where the pointer is over the block.
        private let tracker = SidebarHoverTracker()
        /// A drag from these rows is under way: no hover till it ends.
        private var dragging = false
        /// The icon picker, while it is up.
        private var iconPopover: NSPopover?

        init(_ parent: SidebarLists) {
            self.parent = parent
        }

        func attach(_ list: DndListView) {
            self.list = list
            // Depth from the gap (`DndDepthPolicy`): the rows' depth,
            // a parent's shown children riding with it, and any parent,
            // folded or not, kept at top level.
            list.depthPolicy = DndDepthPolicy(
                indent: SidebarListRow.childIndent,
                maxDepth: 1,
                depthOf: { [weak self] in self?.treeRows[$0]?.depth ?? 0 },
                childrenOf: { [weak self] key in self?.tree.filter { $0.parent == key }.map(\.id) ?? [] },
                hasChildren: { [weak self] in (self?.treeRows[$0]?.childCount ?? 0) > 0 }
            )
            highlight.isHidden = true
            list.addSubview(highlight, positioned: .below, relativeTo: list.scrollView)
            hover.isHidden = true
            list.addSubview(hover, positioned: .below, relativeTo: highlight)
            tracker.frame = list.bounds
            tracker.autoresizingMask = [.width, .height]
            tracker.moved = { [weak self] in self?.placeHover(at: $0) }
            list.addSubview(tracker, positioned: .below, relativeTo: hover)
        }

        // MARK: Hover

        /// The shade to the row under `point` (the window's
        /// coordinates), or away: off the rows, on the selected row,
        /// or with a button down (a drag, from here or from the items).
        private func placeHover(at point: NSPoint?) {
            guard let list, let point, let window = list.window, !dragging, NSEvent.pressedMouseButtons == 0,
                  SidebarDrops.shows(list.bounds, of: list, at: point, in: window),
                  let key = list.key(at: list.convert(point, from: nil)),
                  let index = list.order.firstIndex(of: key)
            else {
                setHovered(nil)
                hover.isHidden = true
                return
            }
            setHovered(key)
            guard !list.selectedKeys.contains(key) else {
                hover.isHidden = true
                return
            }
            hover.frame = NSRect(
                x: 0, y: CGFloat(index) * SidebarLists.rowHeight,
                width: list.bounds.width, height: SidebarLists.rowHeight)
            hover.isHidden = false
        }

        /// The row the caret shows on, if it is a parent.
        private func setHovered(_ key: String?) {
            guard key != hovered else { return }
            let was = hovered
            hovered = key
            let parents = [was, key].compactMap { $0 }.filter { (treeRows[$0]?.childCount ?? 0) > 0 }
            if !parents.isEmpty { list?.reloadRows(parents) }
        }

        /// The caret on a parent's row: fold or unfold its group,
        /// without opening the list.
        fileprivate func toggleFold(_ id: String) {
            parent.setFolded(id, !parent.folded.contains(id))
        }

        /// The same for where the pointer rests: the rows or the
        /// selection changed under it.
        private func refreshHover() {
            placeHover(at: list?.window?.mouseLocationOutsideOfEventStream)
        }

        // MARK: SidebarDropZone

        func dropTarget(at point: NSPoint, in window: NSWindow) -> SidebarDropTarget? {
            guard let list, SidebarDrops.shows(list.bounds, of: list, at: point, in: window),
                  let key = list.key(at: list.convert(point, from: nil))
            else { return nil }
            return .list(workspace: parent.workspace, list: key)
        }

        func showDrop(_ target: SidebarDropTarget?) {
            if case .list(_, let id)? = target { lit = id } else { lit = nil }
            placeHighlight()
        }

        /// The rows do not scroll and are all one height: a row's frame
        /// is its place in the order.
        private func placeHighlight() {
            guard let list, let lit, let index = list.order.firstIndex(of: lit) else {
                highlight.lit = false
                highlight.isHidden = true
                return
            }
            highlight.frame = NSRect(
                x: 0, y: CGFloat(index) * SidebarLists.rowHeight,
                width: list.bounds.width, height: SidebarLists.rowHeight)
            highlight.isHidden = false
            highlight.lit = true
        }

        func apply(_ next: SidebarLists, to list: DndListView) {
            applying = true
            defer { applying = false }
            let rethemed = parent.theme != next.theme || list.selectionColor !== PaneColor.navSelected(next.theme)
            parent = next
            if rethemed {
                let fill = PaneColor.navSelected(next.theme)
                list.selectionColor = fill
                list.dormantSelectionColor = fill
                hover.color = PaneColor.navHover(next.theme)
            }
            rows = Dictionary(next.lists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            tree = next.rows
            treeRows = Dictionary(tree.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            // Mid-drag too: a group unfolded under the drag, and the
            // list re-derives its slot over the new rows.
            list.setOrder(tree.map(\.id))
            list.reloadRows()
            sync(list)
            // The lists changed under a drag.
            if lit != nil { placeHighlight() }
            // The rows take the new fill on `render`, and draw it only
            // when told to.
            if rethemed { Self.redraw(list) }
            refreshHover()
        }

        private static func redraw(_ view: NSView) {
            view.needsDisplay = true
            view.subviews.forEach(redraw)
        }

        /// The row showing the selection: the list shown, or its parent
        /// when the list is in a folded group, so the selection never
        /// leaves the sidebar.
        private var selectedRow: String? {
            guard let shown = parent.selected, rows[shown] != nil else { return nil }
            if treeRows[shown] != nil { return shown }
            return rows[shown]?.parent.flatMap { treeRows[$0] == nil ? nil : $0 }
        }

        /// The list's selection to the model's: the list shown (or its
        /// folded parent), or none. Not the user's: the notice it sends
        /// is ignored.
        private func sync(_ list: DndListView) {
            let wasApplying = applying
            applying = true
            defer { applying = wasApplying }
            let wanted = selectedRow.map { [$0] } ?? []
            guard list.selectedKeys != wanted else { return }
            if wanted.isEmpty {
                list.model.selection.clear()
            } else {
                list.model.selection.setSelectedKeys(wanted)
            }
            list.render()
        }

        // MARK: DndListDataSource

        func dndListMakeRowContent(_ list: DndListView) -> NSView { SidebarListRow() }

        func dndList(_ list: DndListView, configure content: NSView, key: String, state: DndRowState) {
            guard let content = content as? SidebarListRow, let info = rows[key] else { return }
            let row = treeRows[key]
            let isParent = (row?.childCount ?? 0) > 0
            content.show(
                info, count: parent.counts, active: parent.active, theme: parent.theme, selected: state.selected,
                depth: state.depth,
                caret: isParent ? SidebarListRow.Caret(
                    folded: parent.folded.contains(key), shown: !dragging && hovered == key) : nil)
            content.onCaret = { [weak self] in self?.toggleFold(key) }
        }

        // MARK: DndListDelegate

        func dndListSelectionDidChange(_ list: DndListView) {
            guard !applying else { return }
            if let key = list.selectedKeys.first {
                if key != parent.selected { parent.select(key) }
            } else {
                // Escape, or a ⌘-click on the shown row: a list is still
                // shown, so it stays selected. After this notice, not
                // inside it.
                DispatchQueue.main.async { [weak self, weak list] in
                    guard let self, let list else { return }
                    self.sync(list)
                }
            }
        }

        /// A drop: mapped as the web's `listDrop` to `placeList` calls
        /// (one, since a drag is of one list and its riders). When it
        /// changes nothing the rows go back to the tree as it stands.
        func dndList(_ list: DndListView, didMove move: DndMove) {
            let placements = ListTree.drop(
                rows: tree, keys: move.keys, before: move.before, depth: move.depth,
                hasChildren: { [treeRows] in (treeRows[$0]?.childCount ?? 0) > 0 })
            if placements.isEmpty || !parent.place(placements) {
                list.setOrder(tree.map(\.id))
            }
        }

        func dndList(_ list: DndListView, dragDidBegin keys: [String]) {
            dragging = true
            hover.isHidden = true
            setHovered(nil)
        }

        /// A folded parent under the drag for 600 ms unfolds, so its
        /// gaps can take the drop; it stays unfolded.
        func dndList(_ list: DndListView, dragDidMoveTo windowPoint: NSPoint, keys: [String]) {
            let key = list.key(at: list.convert(windowPoint, from: nil))
            guard let key, (treeRows[key]?.childCount ?? 0) > 0, parent.folded.contains(key) else {
                stopUnfold()
                return
            }
            guard unfoldFor != key else { return }
            stopUnfold()
            unfoldFor = key
            unfoldTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let id = self.unfoldFor else { return }
                    self.stopUnfold()
                    self.parent.setFolded(id, false)
                }
            }
        }

        private func stopUnfold() {
            unfoldTimer?.invalidate()
            unfoldTimer = nil
            unfoldFor = nil
        }

        func dndListDragDidEnd(_ list: DndListView) {
            dragging = false
            stopUnfold()
            // Once the rows have settled where they were dropped.
            DispatchQueue.main.async { [weak self] in self?.refreshHover() }
        }

        func dndList(_ list: DndListView, menuFor keys: [String]) -> NSMenu? {
            guard let info = keys.first.flatMap({ rows[$0] }) else { return nil }
            let menu = NSMenu()
            menu.addItem(SidebarMenuItem(String(localized: "Change Icon…")) { [weak self] in
                // Once the menu has gone: a popover shown while it
                // tracks closes with it.
                DispatchQueue.main.async { self?.showIconPicker(for: info) }
            })
            menu.addItem(.separator())
            menu.addItem(SidebarMenuItem(String(localized: "Archive")) { [weak self] in
                self?.parent.archive(info)
            })
            menu.addItem(SidebarMenuItem(String(localized: "Delete")) { [weak self] in
                self?.parent.delete(info)
            })
            return menu
        }

        // MARK: Icon

        /// The icon picker, to the right of the list's row (the web's
        /// "Change icon", `nav.tsx`). A swatch writes at once and
        /// leaves it up; an icon writes and closes it.
        private func showIconPicker(for info: ListInfo) {
            guard let list, list.window != nil, let index = list.order.firstIndex(of: info.id) else { return }
            iconPopover?.close()
            let popover = NSPopover()
            popover.behavior = .transient
            let picker = ListIconPicker(icon: ListIcon(stored: info.icon)) { [weak self, weak popover] icon, close in
                self?.parent.setIcon(info, icon.stored)
                if close { popover?.close() }
            }
            popover.contentViewController = NSHostingController(rootView: picker)
            iconPopover = popover
            let row = NSRect(
                x: 0, y: CGFloat(index) * SidebarLists.rowHeight,
                width: list.bounds.width, height: SidebarLists.rowHeight)
            popover.show(relativeTo: row, of: list, preferredEdge: .maxX)
        }
    }
}

/// The fill under a hovered row, the shape of its selection. Takes no
/// clicks.
private final class SidebarHoverShade: NSView {
    var color: NSColor = .clear {
        didSet { needsDisplay = true }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = color.cgColor
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// As large as the lists' block, under its rows: says where the
/// pointer is over it (the window's coordinates), nil once it has
/// left. A view of its own with the tracking area rebuilt in
/// `updateTrackingAreas`: one added to the list for the coordinator
/// to own was seldom told of the pointer (2026-12-19). Takes no clicks.
private final class SidebarHoverTracker: NSView {
    var moved: (NSPoint?) -> Void = { _ in }
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let next = NSTrackingArea(
            rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(next)
        area = next
        // The block moved under a still pointer (the sidebar scrolled,
        // a group folded): no event says so.
        guard let window else { return }
        let point = window.mouseLocationOutsideOfEventStream
        moved(bounds.contains(convert(point, from: nil)) ? point : nil)
    }

    override func mouseEntered(with event: NSEvent) { moved(event.locationInWindow) }
    override func mouseMoved(with event: NSEvent) { moved(event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { moved(nil) }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class SidebarMenuItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire(_:)), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not built from a nib") }

    @objc private func fire(_ sender: Any?) { run() }
}

/// One list's row: its icon (`ListIcon`, in its colour or the
/// quieter `PaneColor.navIcon`), then the name, then the open count if
/// the preference shows it. The SwiftUI rows' layout (`navRow` with a `Label`), in AppKit. In the
/// row's coordinates (it starts `bleed` left of the cell).
private final class SidebarListRow: NSView {
    /// The centre of the `Label`'s icon column.
    private static let iconCentre: CGFloat = 17.25
    /// The title's text, less the label's 2 pt padding.
    private static let titleX: CGFloat = 30
    /// A nested list's indent: the icon slot and its gap, so its icon
    /// sits under its parent's title (the web's 24 px on its 16 px
    /// icon); the drag's depth step too.
    static let childIndent: CGFloat = titleX - (iconCentre - 8)

    /// A parent's caret: shown in place of the icon on hover, pointing
    /// right while the group is folded.
    struct Caret {
        var folded: Bool
        var shown: Bool
    }
    /// The count's trailing edge, padding included.
    private static let countTrail: CGFloat = 7
    /// The baseline, from the row's top.
    private static let baseline: CGFloat = 18.5
    private static let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
    private static let countFont = NSFont.monospacedDigitSystemFont(ofSize: SidebarLists.countSize, weight: .regular)

    private let glyph = NSImageView(image: NavArt.list)
    private let caret = SidebarCaretButton()
    private let title = NSTextField(labelWithString: "")
    private let count = NSTextField(labelWithString: "")
    private var depth = 0
    var onCaret: () -> Void = {}

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        glyph.imageScaling = .scaleProportionallyUpOrDown
        title.font = Self.font
        title.lineBreakMode = .byTruncatingTail
        title.cell?.truncatesLastVisibleLine = true
        count.font = Self.countFont
        count.alignment = .right
        caret.target = self
        caret.action = #selector(caretClicked)
        caret.isHidden = true
        for view in [glyph, caret, title, count] { addSubview(view) }
    }

    @objc private func caretClicked() { onCaret() }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    func show(
        _ list: ListInfo, count shown: Bool, active: Bool, theme: ThemePreference, selected: Bool,
        depth: Int, caret state: Caret?
    ) {
        self.depth = depth
        let icon = ListIcon(stored: list.icon)
        glyph.image = icon.image
        title.stringValue = list.name
        let open = Int(list.open)
        count.stringValue = shown && open > 0 ? "\(open)" : ""
        count.isHidden = count.stringValue.isEmpty
        // As the web nav: the selected row in `text_primary`, the rest
        // in the nav's ink; the SwiftUI rows' colours
        // (`MainWindowView.sidebar`).
        let ink = !active ? PaneColor.navTextInactive(theme) : selected ? .textPrimary : PaneColor.navText(theme)
        title.textColor = ink
        let iconInk = PaneColor.navIcon(theme, active: active, selected: selected)
        glyph.contentTintColor = icon.tint ?? iconInk
        count.textColor = .textMuted
        let caretShown = state?.shown == true
        caret.isHidden = !caretShown
        glyph.isHidden = caretShown
        if let state {
            caret.folded = state.folded
            caret.contentTintColor = iconInk
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let textTop = (Self.baseline - Self.font.ascender).rounded()
        let textHeight = ceil(Self.font.ascender - Self.font.descender + Self.font.leading)
        let indent = CGFloat(depth) * Self.childIndent
        glyph.frame = NSRect(x: indent + Self.iconCentre - 8, y: (bounds.height - 16) / 2, width: 16, height: 16)
        caret.frame = glyph.frame.insetBy(dx: -2, dy: -2)
        var trailing = width - Self.countTrail
        if !count.isHidden {
            // The cell's width, not `intrinsicContentSize`'s: a label's
            // intrinsic width leaves out the cell's 2 pt inset each side,
            // which clips the last digit of a three-digit count. The
            // frame reaches the inset past `trailing`, so the digits end
            // there, as the SwiftUI rows' `Text`.
            let w = ceil(count.cell?.cellSize.width ?? count.intrinsicContentSize.width)
            let inset: CGFloat = 2
            // On the title's baseline, the smaller type set lower.
            let drop = (Self.font.ascender - Self.countFont.ascender).rounded()
            count.frame = NSRect(x: trailing + inset - w, y: textTop + drop, width: w, height: textHeight - drop)
            trailing -= w - inset + 4
        }
        let titleX = indent + Self.titleX
        title.frame = NSRect(x: titleX, y: textTop, width: max(0, trailing - titleX), height: textHeight)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .row }
    override func accessibilityLabel() -> String? {
        count.isHidden ? title.stringValue : "\(title.stringValue), \(count.stringValue)"
    }
}

/// A parent row's caret, in place of its icon on hover: folds the
/// group without opening the list (a button, so the press is its own,
/// not the row's). The workspace heading's chevron, pointing down while
/// the group is open.
private final class SidebarCaretButton: NSButton {
    var folded = false {
        didSet { if folded != oldValue || image == nil { sync() } }
    }

    init() {
        super.init(frame: .zero)
        isBordered = false
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        setButtonType(.momentaryChange)
        sync()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not built from a nib") }

    private func sync() {
        let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        image = NSImage(systemSymbolName: folded ? "chevron.right" : "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        let label = folded ? String(localized: "Show Nested Lists") : String(localized: "Hide Nested Lists")
        setAccessibilityLabel(label)
    }
}
