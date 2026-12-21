// The item panel's list row, and its picker. At rest it is the item's
// list drawn as a field, as on the iOS page (`ItemView.listField`):
// full width, a faint fill, the panel's box (`panelBox`); the date
// and place rows under it have the fill only under the pointer. A click turns the
// field into a search box and drops the lists under it, floating over
// the panel's rows as the place field's list does (`PlaceField.swift`):
// one run of rows, the item's workspace's lists with the current one
// ticked, then every other workspace's, as the iOS list editor
// (apple/MonoplanIOS/Monoplan/ItemListEditor.swift). A shared
// workspace's list names its workspace in the row, after the list's
// own name, muted; Personal's lists name none. Typing narrows the rows
// to the lists (or workspaces) whose name contains the text.
//
// A click on a row moves the item there, across workspaces when the
// list is another one's (spec/sharing-plan.md "Cross-doc move"). The
// arrow keys move the highlight; Return takes the highlighted row,
// else the first one left by what was typed; Escape, the caret
// leaving the box or a click elsewhere in the window shuts it with
// nothing changed. A binned item stays put.
//
// From macOS 15 the list is the system's text suggestions
// (`ListSuggestions`, as the place field's): its surface, which can
// pass the window's edge, and its keys; it has no "No lists match"
// line. Before macOS 15 the list is ours, an overlay inside the window.

import MonoplanCore
import MonoplanMacKit
import SwiftUI

/// What the field shows at rest: the list picked, as the item panel
/// shows an item's and the quick entry bar the list it adds to.
struct ListFieldValue {
    let listId: String
    let label: String
    let icon: String?
    /// A dated item's Inbox draws as the calendar (`ItemPanel.listIcon`).
    let dated: Bool
    /// Nothing can be picked (a binned item).
    let locked: Bool
}

extension ListFieldValue {
    init(_ item: ItemInfo) {
        self.init(
            listId: item.item.listId, label: item.listLabel, icon: item.listIcon,
            dated: item.item.when != nil, locked: item.item.binnedAt != nil)
    }
}

struct ListField: View {
    let current: ListFieldValue
    /// The item's workspace when it is a shared one.
    let workspaceName: String?
    /// The item's workspace's lists.
    let lists: [PanelList]
    /// Every other open workspace's lists, after the item's own.
    let others: [PanelListGroup]
    /// Another list of the item's workspace was picked: its id.
    let pick: (String) -> Void
    /// A list of another workspace was picked: the workspace (as a
    /// typed call takes it, nil being Home) and the list's id.
    let pickAcross: (String?, String) -> Void
    /// The picker opened, and shut with a pick or without.
    var opened: () -> Void = {}
    var closed: () -> Void = {}
    /// What VoiceOver says a click on the field does.
    var hint = Text("Moves the item to another list")
    /// The field at rest has its fill always, else only under the
    /// pointer (the quick entry bar's).
    var filled = true

    @State private var picking = false
    @State private var query = ""
    @State private var highlight: Int?
    @FocusState private var focused: Bool
    /// The search box has had the caret since it opened: only then is
    /// the caret leaving it a reason to shut.
    @State private var armed = false

    /// One row: a list, the workspace it is in when that is another
    /// than the item's, and the workspace's name when it is shared.
    private struct Entry: Identifiable {
        let list: PanelList
        let other: Bool
        let workspace: String?
        let workspaceName: String?

        var id: String { "\(other ? workspace ?? "home" : "")/\(list.id)" }
    }

    private var dated: Bool { current.dated }

    private var entries: [Entry] {
        lists.map { Entry(list: $0, other: false, workspace: nil, workspaceName: workspaceName) }
            + others.flatMap { group in
                group.lists.map {
                    Entry(
                        list: $0, other: true, workspace: group.workspace,
                        workspaceName: group.shared ? group.name : nil)
                }
            }
    }

    /// The rows the typed text leaves: those whose list or workspace
    /// name contains it, case and accents aside.
    private var matches: [Entry] { matches(for: query) }

    /// Nothing typed: the lists show as a tree, children indented
    /// under their parent (the web's pickers); a filter's hits are
    /// flat.
    private var typedNothing: Bool { query.trimmingCharacters(in: .whitespaces).isEmpty }

    private func matches(for query: String) -> [Entry] {
        let typed = query.trimmingCharacters(in: .whitespaces)
        guard !typed.isEmpty else { return entries }
        return entries.filter {
            $0.list.name.localizedStandardContains(typed)
                || ($0.workspaceName?.localizedStandardContains(typed) ?? false)
        }
    }

    var body: some View {
        Group {
            if picking {
                // The list hangs from a zero-height strip on the box's
                // bottom edge, so it takes no room and grows downwards
                // at its own height (as `PlaceField`'s). The panel
                // puts this row above its later ones (`zIndex`).
                searchBox.overlay(alignment: .bottomLeading) {
                    if #unavailable(macOS 15.0) {
                        Color.clear
                            .frame(height: 0)
                            .overlay(alignment: .topLeading) {
                                dropdown.padding(.top, 6)
                            }
                    }
                }
                .background(ClickOutside(action: finish))
            } else {
                shown
            }
        }
        .onChange(of: query) { old, new in
            // A row of the system's list was taken: it wrote its
            // marked text into the box. The row is one of those the
            // text before it left.
            if let index = ListSuggestions.taken(new) {
                let offered = matches(for: old)
                return offered.indices.contains(index) ? take(offered[index]) : finish()
            }
            highlight = nil
        }
        .onChange(of: focused) {
            if focused {
                armed = true
            } else if armed {
                finish()
            }
        }
    }

    // MARK: Rows

    /// The item's list, and its workspace's name when that is a shared
    /// one: the shared glyph, then the name in the same font, muted.
    private var shown: some View {
        Button {
            picking = true
            opened()
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                ItemPanel.listIcon(current.listId, icon: current.icon, dated: dated)
                    .foregroundStyle(.textSecondary)
                    .frame(width: 20)
                Text(verbatim: current.label).lineLimit(1)
                if let workspaceName {
                    WorkspaceTag(name: workspaceName, highlighted: false)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote)
                    .foregroundStyle(.textSecondary)
            }
            .panelBox(filled: filled)
        }
        .buttonStyle(.plain)
        .disabled(current.locked)
        .accessibilityHint(hint)
    }

    private var searchBox: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.textSecondary)
                .frame(width: 20)
            TextField("Search lists", text: $query)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .focused($focused)
                .onSubmit(submit)
                .onExitCommand(perform: finish)
                .onKeyPress(.downArrow) { step(1) }
                .onKeyPress(.upArrow) { step(-1) }
                .modifier(
                    ListSuggestions(
                        rows: matches.map { entry in
                            ListSuggestions.Row(
                                list: entry.list, workspaceName: entry.workspaceName,
                                ticked: !entry.other && entry.list.id == current.listId,
                                nested: typedNothing)
                        },
                        dated: dated))
        }
        .panelBox()
        // The caret, a turn after the box appears: asked for while the
        // field is still being installed, the window hands the caret to
        // its first field instead (the item's title).
        .onAppear { DispatchQueue.main.async { focused = true } }
    }

    /// The lists, in a box under the search box and as wide: as tall
    /// as its rows up to a cap, scrolling past it.
    private var dropdown: some View {
        let rows = matches
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, entry in
                        ListRow(
                            entry.list, dated: dated, workspaceName: entry.workspaceName,
                            ticked: !entry.other && entry.list.id == current.listId,
                            highlighted: highlight == index, nested: typedNothing
                        ) {
                            take(entry)
                        }
                        .onHover { if $0 { highlight = index } }
                        .id(entry.id)
                    }
                    if rows.isEmpty {
                        Text("No lists match")
                            .foregroundStyle(.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                    }
                }
                .padding(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)
            // The arrow keys can walk the highlight out of sight.
            .onChange(of: highlight) {
                guard let highlight, rows.indices.contains(highlight) else { return }
                proxy.scrollTo(rows[highlight].id)
            }
        }
        .background(.surface1, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.border))
        .tokenShadow()
    }

    // MARK: Picking

    private func step(_ by: Int) -> KeyPress.Result {
        // The system's list walks itself.
        if #available(macOS 15.0, *) { return .ignored }
        let count = matches.count
        guard count > 0 else { return .ignored }
        highlight = max(0, min(count - 1, (highlight.map { $0 + by }) ?? (by > 0 ? 0 : count - 1)))
        return .handled
    }

    private func submit() {
        let rows = matches
        if let highlight, rows.indices.contains(highlight) {
            take(rows[highlight])
        } else if !query.trimmingCharacters(in: .whitespaces).isEmpty, let first = rows.first {
            take(first)
        } else {
            finish()
        }
    }

    private func take(_ entry: Entry) {
        if entry.other {
            pickAcross(entry.workspace, entry.list.id)
        } else if entry.list.id != current.listId {
            pick(entry.list.id)
        }
        finish()
    }

    /// Back to the field as it was: no text, no list.
    private func finish() {
        query = ""
        highlight = nil
        let wasPicking = picking
        picking = false
        armed = false
        focused = false
        if wasPicking { closed() }
    }
}

/// One list in the picker: its icon, its name, its workspace after it
/// when that is a shared one, and a tick on the item's own.
private struct ListRow: View {
    let list: PanelList
    let dated: Bool
    let workspaceName: String?
    let ticked: Bool
    let highlighted: Bool
    let nested: Bool
    let action: () -> Void

    init(
        _ list: PanelList, dated: Bool, workspaceName: String?, ticked: Bool, highlighted: Bool, nested: Bool,
        action: @escaping () -> Void
    ) {
        self.list = list
        self.dated = dated
        self.workspaceName = workspaceName
        self.ticked = ticked
        self.highlighted = highlighted
        self.nested = nested
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            ListLabel(list: list, dated: dated, workspaceName: workspaceName, ticked: ticked, nested: nested)
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                highlighted ? Color.surfaceActive : .clear,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(ticked ? .isSelected : [])
    }
}

/// A shared workspace after its list's name: the shared glyph, then
/// the name in the list name's font, muted. First to truncate.
private struct WorkspaceTag: View {
    let name: String
    let highlighted: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            PanelGlyph(image: NavArt.shared, size: 13).accessibilityHidden(true)
            Text(verbatim: name).lineLimit(1)
        }
        .foregroundStyle(.textSecondary)
        .layoutPriority(-1)
    }
}

/// A list's icon, its name, its workspace after it when that is a
/// shared one, and a tick on the item's own. `nested`: a nested list
/// is indented by the icon and its gap, under its parent.
struct ListLabel: View {
    /// The icon's column and the gap after it.
    static let childIndent: CGFloat = 28

    let list: PanelList
    let dated: Bool
    let workspaceName: String?
    let ticked: Bool
    var nested = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            ItemPanel.listIcon(list.id, icon: list.icon, dated: dated)
                .foregroundStyle(.textSecondary)
                .frame(width: 20)
            Text(verbatim: list.name)
                .lineLimit(1)
                .foregroundStyle(.textPrimary)
            if let workspaceName {
                WorkspaceTag(name: workspaceName, highlighted: false)
            }
            Spacer(minLength: 0)
            if ticked {
                Image(systemName: "checkmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.textSecondary)
            }
        }
        .padding(.leading, nested ? CGFloat(list.depth) * Self.childIndent : 0)
    }
}

/// The lists as the system's suggestions under the search box (macOS
/// 15 on); before that nothing, and the field hangs its own list. The
/// system says which row was taken only by writing that row's text
/// into the box, so each row's text is its list's name, then a
/// character that cannot be typed and shows as nothing, then one more
/// such character per row before it.
private struct ListSuggestions: ViewModifier {
    struct Row {
        let list: PanelList
        let workspaceName: String?
        let ticked: Bool
        let nested: Bool
    }

    let rows: [Row]
    let dated: Bool

    private static let mark: Character = "\u{2063}"
    private static let countMark: Character = "\u{2064}"

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.textInputSuggestions {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    ListLabel(
                        list: row.list, dated: dated, workspaceName: row.workspaceName, ticked: row.ticked,
                        nested: row.nested)
                        .textInputCompletion(
                            row.list.name + String(Self.mark) + String(repeating: Self.countMark, count: index))
                }
            }
        } else {
            content
        }
    }

    /// The place among the rows of the one whose marked text `text`
    /// is, if it is one's.
    static func taken(_ text: String) -> Int? {
        guard let cut = text.firstIndex(of: mark) else { return nil }
        return text[cut...].dropFirst().prefix { $0 == countMark }.count
    }
}
