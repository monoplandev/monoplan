// The move panel: "Move…" in an item row's menu opens it on the rows
// the menu is for, to file them in another list, of their own
// workspace or another one. The web's `MovePalette`
// (`js/web/src/MovePalette.tsx`) in Search's shell (`SearchPanel.swift`):
// the same floating glass under the bar, one field and the rows under
// it, ↑ / ↓ and Return, Escape or a click elsewhere to shut it.
//
// Unlike Search there is nothing to ask the engine: the rows are a
// handful of names (`MainWindowModel.moveOptions`), filtered here as
// typed with the core's `matchesName`, on the list's name or its
// workspace's. With nothing typed every list shows, and it opens with
// the highlight on the list the items are in, ticked, so Return
// straight away moves nothing. A pick is one typed call
// (`MainWindowModel.move`), asked about first when it changes who sees
// the items; the row after them is selected next, so a list is sorted
// with M, a pick, M, a pick.

import AppKit
import Combine
import MonoplanCore
import MonoplanMacKit
import SwiftUI

/// The field's text and the lists it leaves.
final class MoveModel: ObservableObject {
    /// How many items the pick moves.
    let count: Int
    private let options: [MoveOption]

    @Published var query = "" {
        didSet {
            guard query != oldValue else { return }
            // The best match is the top row now.
            rows = Self.filter(options, query)
            highlighted = 0
        }
    }
    @Published private(set) var rows: [MoveOption]
    @Published var highlighted: Int

    init(options: [MoveOption], count: Int) {
        self.options = options
        self.count = count
        rows = options
        highlighted = options.firstIndex(where: \.current) ?? 0
    }

    private static func filter(_ options: [MoveOption], _ query: String) -> [MoveOption] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return options }
        return options.filter { option in
            matchesName(name: option.list.name, query: query)
                || option.workspaceName.map { matchesName(name: $0, query: query) } ?? false
        }
    }

    /// Round the ends, as the web's palette.
    func move(_ by: Int) {
        guard !rows.isEmpty else { return }
        highlighted = (highlighted + by + rows.count) % rows.count
    }

    var picked: MoveOption? { rows.indices.contains(highlighted) ? rows[highlighted] : nil }

    /// Nothing typed: the lists show as a tree, a nested list indented
    /// under its parent (the web's `MovePalette`); a filter's hits are
    /// flat.
    var nested: Bool { query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// Opens, places and shuts the panel. One per window.
final class MovePanelController: NSObject, NSWindowDelegate {
    private let model: MainWindowModel
    private var panel: SearchPanel?
    private var move: MoveModel?
    private var refs: [ItemRef] = []
    private var sizing: AnyCancellable?
    private weak var parent: NSWindow?

    init(model: MainWindowModel) {
        self.model = model
    }

    /// Open on `refs`; `current` is the list they are in, when the
    /// caller knows it (`MainWindowModel.moveOptions`).
    func show(_ refs: [ItemRef], current: (workspace: String?, list: String)?, over window: NSWindow) {
        close()
        let options = model.moveOptions(for: refs, current: current)
        guard !options.isEmpty else { return }
        let move = MoveModel(options: options, count: refs.count)
        let panel = SearchPanel()
        panel.delegate = self
        let view = MoveOverlay(move: move, pick: { [weak self] in self?.pick($0) }, close: { [weak self] in self?.close() })
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        panel.contentView = SearchPanel.backdrop(around: host)
        self.panel = panel
        self.move = move
        self.refs = refs
        parent = window
        let width = min(SearchPanelController.width, window.frame.width - 40)
        place(panel, width: width, height: MoveOverlay.height(move), over: window)
        panel.alphaValue = 0
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        panel.appear()
        sizing = move.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak move] in
                guard let self, let move, let panel = self.panel, let window = self.parent else { return }
                self.place(
                    panel, width: panel.frame.width - SearchPanel.margin * 2, height: MoveOverlay.height(move),
                    over: window)
            }
    }

    /// Where Search's panel is: centred over the window, its top a
    /// fixed drop under the window's, growing downwards.
    private func place(_ panel: NSPanel, width: CGFloat, height: CGFloat, over window: NSWindow) {
        let frame = window.frame
        let rect = NSRect(
            x: frame.midX - width / 2, y: frame.maxY - SearchPanelController.drop - height,
            width: width, height: height)
            .insetBy(dx: -SearchPanel.margin, dy: -SearchPanel.margin)
        guard rect != panel.frame else { return }
        panel.setFrame(rect, display: true)
    }

    /// The list the items are in already moves nothing.
    private func pick(_ option: MoveOption) {
        let refs = refs, window = parent
        close()
        guard !option.current else { return }
        model.move(refs, to: option.workspace, list: option.list.id, window: window, advance: true)
    }

    func close() {
        guard let panel else { return }
        self.panel = nil
        move = nil
        refs = []
        sizing = nil
        panel.delegate = nil
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        parent?.makeKey()
    }

    /// A click anywhere else, or another app, shuts it.
    func windowDidResignKey(_ notification: Notification) {
        close()
    }
}

/// The panel's content: the field, then the lists. Search's measures.
struct MoveOverlay: View {
    @ObservedObject var move: MoveModel
    let pick: (MoveOption) -> Void
    let close: () -> Void

    /// The panel's height for what `move` shows: up to Search's
    /// `visibleRows` rows (scrolling beyond), or the no-match line.
    static func height(_ move: MoveModel) -> CGFloat {
        if move.rows.isEmpty {
            return SearchOverlay.fieldHeight + 1 + SearchOverlay.messageHeight
        }
        let rows = CGFloat(min(move.rows.count, SearchOverlay.visibleRows))
        return SearchOverlay.fieldHeight + 1 + rows * SearchOverlay.rowHeight + SearchOverlay.listPadding * 2
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.turn.down.right")
                    .foregroundStyle(.textSecondary)
                SearchField(
                    text: $move.query,
                    placeholder: move.count > 1 ? String(localized: "Move items") : String(localized: "Move item"),
                    onMove: { move.move($0) },
                    onSubmit: { if let option = move.picked { pick(option) } },
                    onCancel: close)
            }
            .padding(.horizontal, 14)
            .frame(height: SearchOverlay.fieldHeight)
            Divider()
            if !move.rows.isEmpty {
                results
            } else {
                Text("No matching lists")
                    .foregroundStyle(.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: SearchOverlay.messageHeight)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// The rows, identified by position, as Search's are: that is what
    /// the highlight and `scrollTo` go by.
    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(move.rows.indices, id: \.self) { index in
                        let option = move.rows[index]
                        MoveRowView(option: option, highlighted: index == move.highlighted, nested: move.nested)
                            .frame(height: SearchOverlay.rowHeight)
                            .contentShape(Rectangle())
                            .onTapGesture { pick(option) }
                    }
                }
                .padding(.vertical, SearchOverlay.listPadding)
                .padding(.horizontal, 8)
            }
            // It opens on the items' own list, which may be far down.
            .onAppear { proxy.scrollTo(move.highlighted) }
            .onChange(of: move.highlighted) { _, index in
                proxy.scrollTo(index)
            }
        }
    }
}

/// One list on one line, as a list in Search's results: its glyph (the
/// Inbox's, or a list's icon in its colour) and its name, then at the
/// right its workspace when that is a shared one, and a tick on the
/// list the items are in. The highlighted row is lit as Search's is.
/// With nothing typed a nested list is indented under its parent.
private struct MoveRowView: View {
    let option: MoveOption
    let highlighted: Bool
    let nested: Bool

    /// A nested list's indent: the icon's column and the gap after it.
    private static let childIndent: CGFloat = 30

    var body: some View {
        HStack(spacing: 10) {
            icon
                .frame(width: 20, height: 20)
                .padding(.leading, nested ? CGFloat(option.list.depth) * Self.childIndent : 0)
            Text(verbatim: option.list.name)
                .lineLimit(1)
            Spacer(minLength: 0)
            if let workspace = option.workspaceName {
                Text(verbatim: workspace)
                    .foregroundStyle(Color.ink(.textSecondary, onSelection: highlighted))
                    .lineLimit(1)
                    .frame(maxWidth: 170, alignment: .trailing)
                    .layoutPriority(1)
            }
            if option.current {
                Image(systemName: "checkmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color.ink(.textSecondary, onSelection: highlighted))
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 10)
        .frame(maxHeight: .infinity)
        .foregroundStyle(Color.ink(.textPrimary, onSelection: highlighted))
        .environment(\.onSelection, highlighted)
        .background {
            if highlighted {
                RoundedRectangle(cornerRadius: 6).fill(Color.selection)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(option.current ? .isSelected : [])
    }

    @ViewBuilder private var icon: some View {
        if option.list.id == MainWindowModel.inbox {
            NavIcon(image: NavArt.inbox)
        } else {
            ListGlyph(icon: option.list.icon)
        }
    }
}
