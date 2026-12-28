// Search, as Spotlight's bar: a floating panel over the window's top
// with one field (at the system's text size, not Spotlight's large
// type) and the results under it. The toolbar's magnifying glass and Edit › Find… (⌘F) open it;
// Escape, a click anywhere else, or a pick shuts it.
//
// It works as iOS's search does (spec/search.md; `Engine.find`): the
// built-in pages whose localized names match (the core's
// `matchesName`), then lists, then items, ranked across every open
// workspace, every word matching and the last one as a prefix. With
// nothing typed it is the web palette's default menu (spec/search.md
// "Palette-level entries"): every built-in page, Inbox first, then each
// workspace's active lists as the sidebar has them. ↑ and ↓ move
// the highlight, Return opens it; a page or list shows in the window,
// an item opens its panel over where its row lives
// (`MainWindowModel.open`).
//
// The panel is a borderless child window of the main one, so it moves
// with it and is gone when it closes; the system's glass behind it,
// and the `shadow` token around that (`PanelShadow`), not the window's
// own shadow, which is cast from the panel's whole rectangle and showed
// behind the rounded corners. It
// arrives with a short fade and a slight zoom (`SearchPanel.appear`).

import AppKit
import Combine
import MonoplanCore
import MonoplanMacKit
import SwiftUI

/// What one result row opens.
enum SearchRow: Identifiable {
    /// A built-in page with a label, the Inbox among them.
    case lens(Lens)
    case hit(FindHit)

    var id: String {
        switch self {
        case .lens(let lens): return "lens/\(lens)"
        case .hit(let hit): return "\(hit.docId ?? "")/\(hit.kind)/\(hit.id)"
        }
    }
}

/// The field's text and what it found.
final class SearchModel: ObservableObject {
    @Published var query = "" {
        didSet { if query != oldValue { refresh() } }
    }
    @Published private(set) var rows: [SearchRow] = []
    @Published var highlighted = 0
    /// The rows shown are the last query's, held until the engine
    /// answers for what is typed: there was nothing to show for it yet
    /// (no page matches, no earlier hits), and the panel keeps its
    /// layout rather than folding to the bare field and back. Empty
    /// rows are held the same way, so "no results" stays up between
    /// two queries that find nothing.
    private var held = false

    private let window: MainWindowModel
    /// The hits of the last answer, kept until the next one lands.
    private var hits: [FindHit] = []

    static let limit: UInt32 = 50

    init(window: MainWindowModel) {
        self.window = window
        publish("", keep: false)
    }

    var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The built-in pages whose label matches (all of them for an empty
    /// query): not doc entities, so the index never has them and they
    /// are matched here with its rule. Inbox leads, the one Inbox of
    /// every workspace. The Bin only while it has something, as in the
    /// sidebar.
    private func builtIns(_ query: String) -> [SearchRow] {
        var pages: [(String, SearchRow)] = [
            (String(localized: "Inbox"), .lens(.inbox)),
            (String(localized: "Upcoming"), .lens(.agenda)),
            (String(localized: "Starred"), .lens(.starred)),
            (String(localized: "Done"), .lens(.done)),
        ]
        // Assigned only while something is, whether or not the sidebar
        // has it (`navAssignedShownKey`).
        if !window.assigned.isEmpty { pages.insert((String(localized: "Assigned"), .lens(.assigned)), at: 2) }
        if !window.binned.isEmpty { pages.append((String(localized: "Bin"), .lens(.bin))) }
        // The Files page always: its sidebar row is off by default.
        pages.append((String(localized: "Files"), .lens(.files)))
        return pages.filter { query.isEmpty || matchesName(name: $0.0, query: query) }.map(\.1)
    }

    /// The default menu's lists: every workspace's active lists, in the
    /// sidebar's order, as the list hits a query would give.
    private func activeLists() -> [SearchRow] {
        window.sections.flatMap { section in
            section.userLists.map { list in
                .hit(FindHit(
                    kind: .list, id: list.id, title: list.name,
                    docId: section.workspace.docId,
                    docName: section.workspace.home ? nil : section.workspace.name,
                    listId: nil, listName: nil, state: nil, icon: list.icon,
                    archived: false, score: 0))
            }
        }
    }

    private func refresh() {
        let query = trimmed
        guard !query.isEmpty else {
            hits = []
            held = false
            publish(query, keep: false)
            return
        }
        // The pages at once; the old hits stay under them until the
        // engine answers for this query. With neither, what is showing
        // stays as it is.
        if builtIns(query).isEmpty && hits.isEmpty {
            held = true
        } else {
            held = false
            publish(query, keep: false)
        }
        window.find(query, limit: Self.limit) { [weak self] found in
            guard let self, query == self.trimmed else { return }
            self.hits = found ?? []
            // Held rows were another query's: the highlight starts over.
            let keep = !self.held
            self.held = false
            self.publish(query, keep: keep)
        }
    }

    /// The rows for `query`. The highlight goes back to the top as the
    /// query changes, the best match being what Return should open;
    /// when the engine's answer lands for the same query (`keep`), a
    /// row moved to by hand stays highlighted.
    private func publish(_ query: String, keep: Bool) {
        let old = keep && rows.indices.contains(highlighted) ? rows[highlighted].id : nil
        rows = builtIns(query) + (query.isEmpty ? activeLists() : hits.map(SearchRow.hit))
        highlighted = rows.firstIndex { $0.id == old } ?? 0
    }

    func move(_ by: Int) {
        guard !rows.isEmpty else { return }
        highlighted = min(max(highlighted + by, 0), rows.count - 1)
    }

    /// What Return opens: nothing while the rows are held, they are
    /// not for what is typed.
    var picked: SearchRow? { !held && rows.indices.contains(highlighted) ? rows[highlighted] : nil }
}

/// Opens, places and shuts the panel. One per window.
final class SearchPanelController: NSObject, NSWindowDelegate {
    private let model: MainWindowModel
    private var panel: SearchPanel?
    private var search: SearchModel?
    private var sizing: AnyCancellable?
    private weak var parent: NSWindow?

    static let width: CGFloat = 480
    /// From the window's top edge to the panel's: just under the bar.
    static let drop: CGFloat = 96

    init(model: MainWindowModel) {
        self.model = model
    }

    var isShown: Bool { panel != nil }

    /// When a click elsewhere last shut it. A click on the toolbar's
    /// button shuts it that way just before the button's action, which
    /// should then leave it shut rather than open it again.
    private var resignedAt = Date.distantPast

    func toggle(over window: NSWindow) {
        if isShown {
            close()
        } else if Date().timeIntervalSince(resignedAt) > 0.3 {
            show(over: window)
        }
    }

    func show(over window: NSWindow) {
        guard panel == nil else {
            panel?.makeKeyAndOrderFront(nil)
            return
        }
        let search = SearchModel(window: model)
        let panel = SearchPanel()
        panel.delegate = self
        let view = SearchOverlay(search: search, pick: { [weak self] in self?.pick($0) }, close: { [weak self] in self?.close() })
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        panel.contentView = SearchPanel.backdrop(around: host)
        self.panel = panel
        self.search = search
        parent = window
        let width = min(Self.width, window.frame.width - 40)
        place(panel, width: width, height: SearchOverlay.height(search), over: window)
        panel.alphaValue = 0
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        panel.appear()
        sizing = search.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak search] in
                guard let self, let search, let panel = self.panel, let window = self.parent else { return }
                self.place(panel, width: panel.frame.width - SearchPanel.margin * 2, height: SearchOverlay.height(search), over: window)
            }
    }

    /// Centred over the window, its top a fixed drop under the window's
    /// top, growing downwards. `width` and `height` are the glass's;
    /// the panel is that and the shadow's margin on every side.
    private func place(_ panel: NSPanel, width: CGFloat, height: CGFloat, over window: NSWindow) {
        let frame = window.frame
        let rect = NSRect(
            x: frame.midX - width / 2, y: frame.maxY - Self.drop - height, width: width, height: height)
            .insetBy(dx: -SearchPanel.margin, dy: -SearchPanel.margin)
        guard rect != panel.frame else { return }
        panel.setFrame(rect, display: true)
    }

    private func pick(_ row: SearchRow) {
        close()
        switch row {
        case .lens(let lens): model.select(lens: lens)
        case .hit(let hit): model.open(hit)
        }
    }

    func close() {
        guard let panel else { return }
        self.panel = nil
        search = nil
        sizing = nil
        panel.delegate = nil
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        parent?.makeKey()
    }

    /// A click anywhere else, or another app, shuts it.
    func windowDidResignKey(_ notification: Notification) {
        resignedAt = Date()
        close()
    }
}

/// A borderless panel that still takes the keyboard.
class SearchPanel: NSPanel {
    /// Quick entry's adds `.nonactivatingPanel`, which has to be there
    /// from the start: set later, the window server is not told.
    init(styleMask: NSWindow.StyleMask = [.borderless]) {
        super.init(contentRect: .zero, styleMask: styleMask, backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        // The shadow is `PanelShadow`'s, around the rounded glass.
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = true
        // Its arrival is `appear`'s, not the system's.
        animationBehavior = .none
    }

    static let appearDuration: TimeInterval = 0.14
    /// The size it grows from, as a share of its own.
    static let appearScale: CGFloat = 0.97

    /// Fades the panel in from clear while its content grows the last
    /// few percent about its centre. The zoom is on the content's layer
    /// alone (the window's frame never moves, so nothing lays out
    /// again) and is left out under Reduce Motion.
    func appear() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.appearDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1
        }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let content = contentView else { return }
        content.wantsLayer = true
        guard let layer = content.layer else { return }
        // About the centre whatever the layer's anchor: the offset from
        // the anchor to the middle, scaled, and back.
        let bounds = layer.bounds
        let dx = bounds.midX - (bounds.minX + bounds.width * layer.anchorPoint.x)
        let dy = bounds.midY - (bounds.minY + bounds.height * layer.anchorPoint.y)
        var from = CATransform3DMakeTranslation(dx, dy, 0)
        from = CATransform3DScale(from, Self.appearScale, Self.appearScale, 1)
        from = CATransform3DTranslate(from, -dx, -dy, 0)
        let zoom = CABasicAnimation(keyPath: "transform")
        zoom.fromValue = CATransform3DConcat(from, layer.transform)
        zoom.toValue = layer.transform
        zoom.duration = Self.appearDuration
        zoom.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(zoom, forKey: "appear")
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    static let radius: CGFloat = 16
    /// The clear band around the glass that the shadow falls in.
    static let margin: CGFloat = 64

    /// The system's glass behind `content`, rounded, a margin in from
    /// the panel's edges with the shadow under it.
    static func backdrop(around content: NSView) -> NSView {
        let surface = glass(around: content)
        let shadow = PanelShadow()
        let root = NSView()
        for view in [shadow, surface] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            shadow.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            shadow.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            shadow.topAnchor.constraint(equalTo: root.topAnchor),
            shadow.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            surface.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: margin),
            surface.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -margin),
            surface.topAnchor.constraint(equalTo: root.topAnchor, constant: margin),
            surface.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -margin),
        ])
        return root
    }

    /// Liquid Glass on macOS 26, the popover material before it. Also
    /// the ground of the item panel's floating lists (`FloatingList`).
    static func glass(around content: NSView, radius: CGFloat = SearchPanel.radius) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = radius
            glass.contentView = content
            return glass
        }
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.maskImage = roundedMask(radius)
        content.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            content.topAnchor.constraint(equalTo: effect.topAnchor),
            content.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        return effect
    }

    /// A stretchable rounded rectangle, for the effect view's mask.
    private static func roundedMask(_ radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}

/// The `shadow` token around a panel's rounded glass: one layer per
/// layer of the token, each cast from the glass's shape (grown or
/// shrunk by its spread) and cut away under the glass itself, which is
/// see-through and would show it. The glass is `margin` in from this
/// view's edges, its corners `radius`.
final class PanelShadow: NSView {
    private var casts: [(layer: CALayer, spread: CGFloat)] = []
    private let margin: CGFloat
    private let radius: CGFloat

    init(margin: CGFloat = SearchPanel.margin, radius: CGFloat = SearchPanel.radius) {
        self.margin = margin
        self.radius = radius
        super.init(frame: .zero)
        wantsLayer = true
        let hole = CAShapeLayer()
        hole.fillRule = .evenOdd
        layer?.mask = hole
        for token in ShadowToken.layers {
            let cast = CALayer()
            cast.shadowOpacity = 1
            cast.shadowRadius = CGFloat(token.blur) / 2
            cast.shadowOffset = CGSize(width: 0, height: -CGFloat(token.y))
            layer?.addSublayer(cast)
            casts.append((cast, CGFloat(token.spread)))
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let glass = bounds.insetBy(dx: margin, dy: margin)
        for (index, cast) in casts.enumerated() {
            cast.layer.frame = bounds
            // The colour here, not at init: it follows the appearance.
            effectiveAppearance.performAsCurrentDrawingAppearance {
                cast.layer.shadowColor = ShadowToken.layers[index].nsColor.cgColor
            }
            let shape = glass.insetBy(dx: -cast.spread, dy: -cast.spread)
            let radius = min(max(self.radius + cast.spread, 0), shape.width / 2, shape.height / 2)
            cast.layer.shadowPath = shape.width > 0 && shape.height > 0
                ? CGPath(roundedRect: shape, cornerWidth: radius, cornerHeight: radius, transform: nil)
                : nil
        }
        let path = CGMutablePath()
        path.addRect(bounds)
        path.addRoundedRect(
            in: glass, cornerWidth: min(self.radius, glass.width / 2, glass.height / 2),
            cornerHeight: min(self.radius, glass.width / 2, glass.height / 2))
        (layer?.mask as? CAShapeLayer)?.frame = bounds
        (layer?.mask as? CAShapeLayer)?.path = path
        CATransaction.commit()
    }
}

/// The panel's content: the field, then the results.
struct SearchOverlay: View {
    @ObservedObject var search: SearchModel
    let pick: (SearchRow) -> Void
    let close: () -> Void

    static let fieldHeight: CGFloat = 40
    static let rowHeight: CGFloat = 30
    static let visibleRows = 8
    static let listPadding: CGFloat = 8
    static let messageHeight: CGFloat = 52

    /// The panel's height for what `search` shows: up to `visibleRows`
    /// rows (scrolling beyond), or the no-results line.
    static func height(_ search: SearchModel) -> CGFloat {
        if search.rows.isEmpty {
            return fieldHeight + 1 + messageHeight
        }
        let rows = CGFloat(min(search.rows.count, visibleRows))
        return fieldHeight + 1 + rows * rowHeight + listPadding * 2
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.textSecondary)
                SearchField(
                    text: $search.query,
                    placeholder: String(localized: "Search"),
                    onMove: { search.move($0) },
                    onSubmit: { if let row = search.picked { pick(row) } },
                    onCancel: close)
            }
            .padding(.horizontal, 14)
            .frame(height: Self.fieldHeight)
            Divider()
            if !search.rows.isEmpty {
                results
            } else {
                Text("No Results")
                    .foregroundStyle(.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: Self.messageHeight)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// The rows, identified by position alone: that is also what the
    /// highlight and `scrollTo` go by. A second identity (the hit's id
    /// on the `ForEach`, the index as `.id` for scrolling) left a lazy
    /// stack holding stale rows that did not redraw as the highlight
    /// reached them, once the engine's hits shifted the rows under the
    /// pages shown first. A plain stack: at most `limit` hits plus the
    /// pages, nothing to gain from laziness.
    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(search.rows.indices, id: \.self) { index in
                        let row = search.rows[index]
                        SearchRowView(row: row, highlighted: index == search.highlighted)
                            .frame(height: Self.rowHeight)
                            .contentShape(Rectangle())
                            .onTapGesture { pick(row) }
                    }
                }
                .padding(.vertical, Self.listPadding)
                .padding(.horizontal, 8)
            }
            .onChange(of: search.highlighted) { _, index in
                proxy.scrollTo(index)
            }
        }
    }
}

/// One result on one line: a page or list after its glyph, or an item
/// after a checkbox showing its state (display only). At the row's
/// right, where it lives: the item's list, the workspace when it is not
/// Personal, the Bin, and "Archived" for an archived list or an item in
/// one; a long title is cut short before that is. A binned
/// item is struck through. The highlighted row is lit as a selected
/// row of the main list is: the `selection` fill, and everything on it
/// in its on-selection ink (`spec/colors.md`, "On the selection").
private struct SearchRowView: View {
    let row: SearchRow
    let highlighted: Bool

    /// The main list's selection (`ItemList`): the `selection` fill at
    /// its radius, with the on-selection inks over it.
    static let selectionRadius: CGFloat = 6
    /// The most the right-hand note takes from the title.
    static let noteWidth: CGFloat = 170

    var body: some View {
        HStack(spacing: 10) {
            icon
                .frame(width: 20, height: 20)
            title
                .lineLimit(1)
            Spacer(minLength: 0)
            if !note.isEmpty {
                Text(verbatim: note)
                    .foregroundStyle(Color.ink(.textSecondary, onSelection: highlighted))
                    .lineLimit(1)
                    .frame(maxWidth: Self.noteWidth, alignment: .trailing)
                    .layoutPriority(1)
            }
        }
        .padding(.horizontal, 10)
        .frame(maxHeight: .infinity)
        .foregroundStyle(Color.ink(.textPrimary, onSelection: highlighted))
        .environment(\.onSelection, highlighted)
        .background {
            if highlighted {
                RoundedRectangle(cornerRadius: Self.selectionRadius).fill(Color.selection)
            }
        }
    }

    @ViewBuilder private var icon: some View {
        switch row {
        case .lens(.inbox): NavIcon(image: NavArt.inbox)
        case .lens(.starred): NavIcon(image: StarArt.outline)
        case .lens(.agenda): NavIcon(image: NavArt.calendar)
        case .lens(.assigned): NavIcon(image: NavArt.person)
        case .lens(.done): NavIcon(image: NavArt.done)
        case .lens(.bin): NavIcon(image: NavArt.bin)
        case .lens(.files): NavIcon(image: NavArt.file)
        case .hit(let hit):
            switch hit.kind {
            case .list:
                ListGlyph(icon: hit.icon)
            case .item:
                ItemCheckbox(state: hit.state?.itemState ?? .backlog)
            }
        }
    }

    @ViewBuilder private var title: some View {
        switch row {
        case .lens(.inbox): Text("Inbox")
        case .lens(.starred): Text("Starred")
        case .lens(.agenda): Text("Upcoming")
        case .lens(.assigned): Text("Assigned")
        case .lens(.done): Text("Done")
        case .lens(.bin): Text("Bin")
        case .lens(.files): Text("Files")
        case .hit(let hit):
            // A list always has a name; an item may have no title.
            Group {
                switch hit.kind {
                case .item: ItemTitleText(hit.title)
                case .list: Text(verbatim: hit.title)
                }
            }
            .strikethrough(hit.state == .binned)
        }
    }

    private var note: String {
        guard case .hit(let hit) = row else { return "" }
        var parts = [hit.listName, hit.docName].compactMap { $0 }
        if hit.state == .binned { parts.append(String(localized: "Bin")) }
        if hit.archived { parts.append(String(localized: "Archived")) }
        return parts.joined(separator: " · ")
    }
}

extension HitState {
    /// The workflow state a hit's checkbox shows; a binned item's is
    /// masked by the bin, so it reads as not done.
    var itemState: ItemState {
        switch self {
        case .backlog, .binned: return .backlog
        case .todo: return .todo
        case .inProgress: return .inProgress
        case .review: return .review
        case .done: return .done
        case .cancelled: return .cancelled
        }
    }
}

/// The field: an `NSTextField`, so ↑, ↓, Return and Escape reach
/// the panel rather than the field editor. Focused as it lands in the
/// panel. The move panel's too (`MovePanel.swift`).
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let onMove: (Int) -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> NSTextField {
        let field = FocusingField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.placeholderString = placeholder
        field.cell?.usesSingleLineMode = true
        field.cell?.lineBreakMode = .byTruncatingTail
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SearchField

        init(_ parent: SearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): parent.onMove(-1)
            case #selector(NSResponder.moveDown(_:)): parent.onMove(1)
            case #selector(NSResponder.insertNewline(_:)): parent.onSubmit()
            case #selector(NSResponder.cancelOperation(_:)): parent.onCancel()
            default: return false
            }
            return true
        }
    }

    private final class FocusingField: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                window.makeFirstResponder(self)
            }
        }
    }
}
