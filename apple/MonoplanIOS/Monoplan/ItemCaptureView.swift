// Capture: a sheet on an item that does not exist yet, opened by
// the bottom bar's add button with the keyboard up. It is laid out as
// the item's page (`ItemView`) so that becoming one moves nothing: a
// title field, the list it will land in, and the pills that add its
// other fields.
//
// The rule is the web capture's (js/web/src/TaskDialog.tsx, `promote`)
// and the Mac panel's (`MainWindow.swift`, `editCapture`): nothing is
// written while the title is being typed, and the item is created the
// moment the title is left with text in it, or a field is given a
// value with no title typed (the item is then untitled, its title
// typed on its page whenever). From then on the sheet is that item's
// page, and nothing typed is lost to a closed sheet or a killed app.
//
// With a title typed, "left" is, on a phone:
//
// - Return: create and close the sheet (the quick capture).
// - The keyboard going down any other way: create, stay on the item.
// - A tap on a pill (Date, Location, Subtask, ...), the list field or
//   the notes: create, and open that editor on it (for a subtask, the
//   item's page with the caret in its first subtask's field; for "Upload file", the
//   picker chosen from the pill's menu).
// - The sheet closing (a drag down): create.
// - The app going to the background: create, stay on the item.
//
// With no title, every field is still there to set, and its editor
// comes up over the capture as it does over an item's page: the date's
// page, the place and assignee sheets, the subtasks field, the file
// pickers. Opening one makes nothing; the value picked in it does (a
// day, a place, a member, a subtask sent, a file), so an editor left
// with nothing picked leaves the capture as it was (`ensureItem`).
//
// Four fields are held before the item exists, and written with it.
// The date, when the capture comes from the Calendar: the day its bar
// said (`CaptureTarget.when`), shown under the list with a cross that
// drops it. The list: with no title yet, the list field opens the list
// editor (`ItemListEditor`) over the capture, and the item is created
// in what was picked. The workflow state: the bar's status menu, which
// opens without leaving the title, offers the open states (an item is
// not created already closed). And the notes, typed where the item's
// page has them: a capture with notes and no title is created, untitled,
// when the sheet closes or the app goes to the background.
//
// A capture with no title, no notes and nothing picked creates nothing,
// whichever way the sheet is left.
// A date phrase in the title ("dentist friday 8:30") is written on the
// new item as its date suggestion (`WhenPhrase`), answered on its page.

import MonoplanCore
import MonoplanMacKit
import SwiftUI

struct ItemCaptureView: View {
    @EnvironmentObject private var model: AppModel
    let target: CaptureTarget
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var text = ""
    /// The notes the item will be created with.
    @State private var notes = ""
    @FocusState private var focus: Field?

    private enum Field {
        case title, notes
    }

    /// An editor up as a sheet over the capture, no item yet.
    private enum Sheet: Identifiable {
        case place, assignee
        var id: Self { self }
    }
    /// Where the item will be created; the picker changes it.
    @State private var list: ListRef
    /// The day the item will be created on (`YYYY-MM-DD`), all day:
    /// the Calendar's, until the cross drops it.
    @State private var when: String?
    /// The workflow state the item will be created in; the bar's
    /// status menu changes it.
    @State private var state: ItemState = .backlog
    /// The item this capture became: the sheet shows its page from
    /// then on.
    @State private var promoted: ItemRef?
    /// The editor to open on the item as it appears.
    @State private var startEditing: ItemView.Editor?
    @State private var error: String?
    /// The list editor is up, a sheet over this one (no title yet, so
    /// no item).
    @State private var pickingList = false
    /// The place or assignee editor is up over the capture.
    @State private var editing: Sheet?
    /// The date's page is pushed over the capture.
    @State private var dateOpen = false
    /// The "Subtask" pill was tapped with no title: the subtasks field
    /// is shown, the caret in it. Left with nothing sent, it goes again.
    @State private var subtasksOpen = false
    @State private var addingSubtask = false
    @State private var subtasksActive = false
    /// The attachment picker that is up over the capture, if one is.
    @State private var attaching: AttachSource?
    /// Whether the create has been sent. A reference, so the several
    /// ways of leaving the title that fire together (Return drops the
    /// focus and closes the sheet) see one another's claim at once.
    @State private var draft = Draft()

    private final class Draft {
        var sent = false
        /// Writes waiting on the item the create is making; nil when
        /// it failed.
        var waiting: [(ItemRef?) -> Void] = []
    }

    /// What follows the create.
    private enum After {
        /// Show the item's page, in this editor if one is named.
        case stay(ItemView.Editor?)
        /// Close the sheet.
        case close
    }

    init(target: CaptureTarget) {
        self.target = target
        _list = State(initialValue: target.list)
        _when = State(initialValue: target.when)
    }

    /// What the status menu offers: the open states, in ladder order.
    private static let states: [ItemState] = [.backlog, .todo, .inProgress, .review]

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The title has been left: create the item if it has a title
    /// (`orNotes`: or notes, when the capture itself is being left).
    private func settle(_ after: After, orNotes: Bool = false) {
        guard !trimmed.isEmpty || (orNotes && !typedNotes.isEmpty) else { return }
        create(after)
    }

    /// The notes to create the item with: none when only blank.
    private var typedNotes: String {
        notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : notes
    }

    /// Create the item, if it has not been created already, with what
    /// the capture holds; its title may be empty. A failed create
    /// leaves the capture as it was, with the reason under the title.
    private func create(_ after: After) {
        guard promoted == nil, !draft.sent else { return }
        let title = trimmed
        draft.sent = true
        error = nil
        let suggested = WhenPhrase.find(in: title)?.when
        // A sheet that has gone by then takes no harm from this.
        model.addItem(
            text: title, to: list, state: state, when: when, whenSuggested: suggested, notes: typedNotes
        ) { ref, failure in
            let waiting = draft.waiting
            draft.waiting = []
            if let ref {
                switch after {
                case .stay(let editor):
                    startEditing = editor
                    promoted = ref
                case .close:
                    dismiss()
                }
            } else {
                draft.sent = false
                error = failure
            }
            for write in waiting { write(ref) }
        }
    }

    /// A field was given a value: `then` writes it on the item, which
    /// is made for it if there is none yet (untitled with no title
    /// typed), its page then open in `editor` if one is named.
    /// `failed` is called instead when the item could not be made.
    private func ensureItem(
        editing editor: ItemView.Editor? = nil,
        _ then: @escaping (ItemRef) -> Void, failed: @escaping () -> Void = {}
    ) {
        if let promoted { return then(promoted) }
        draft.waiting.append { ref in
            if let ref { then(ref) } else { failed() }
        }
        create(.stay(editor))
    }

    /// A tap on a field's way in. With a title it is left like any
    /// other way: the item is created and the editor opens on it. With
    /// none, `over` brings the editor up over the capture.
    private func open(_ editor: ItemView.Editor, over: () -> Void) {
        if trimmed.isEmpty {
            over()
        } else {
            settle(.stay(editor))
        }
    }

    /// The capture as an item, for an editor that reads one.
    private var draftInfo: ItemInfo {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let item = Item(
            id: "", text: trimmed, listId: list.listId, state: state, lifecycleAt: now,
            createdAt: now, createdBy: nil, assignee: nil, startedAt: nil, doneAt: nil, binnedAt: nil,
            when: when, whenZone: nil, whenSuggested: nil, event: false, duration: nil, place: nil)
        return ItemInfo(
            item: item, notes: "", subtasks: [], files: [], listName: nil, listIcon: nil, starred: false)
    }

    var body: some View {
        Group {
            if let promoted {
                ItemView(ref: promoted, startEditing: startEditing)
            } else {
                page
            }
        }
        // Back to the title once the list is picked.
        .sheet(isPresented: $pickingList, onDismiss: { focus = .title }) {
            NavigationStack {
                ItemListEditor(
                    itemTitle: nil, lists: listOptions, current: list.listId,
                    workspace: model.sharedWorkspaceName(list.docId),
                    // Nothing exists yet, so another workspace's list
                    // just re-aims the capture: nothing moves.
                    others: model.otherLists(thanDoc: list.docId),
                    pick: { list = $0 },
                    pickOther: { list = $0 },
                    done: { pickingList = false })
            }
            .presentationDragIndicator(.visible)
            .environmentObject(model)
        }
        // The place and assignee editors with no item yet: a pick
        // makes it. Left with nothing picked, back to the title.
        .sheet(item: $editing, onDismiss: { if promoted == nil { focus = .title } }) { editor in
            NavigationStack {
                switch editor {
                case .place:
                    ItemPlaceEditor(
                        pick: { place, exact in
                            ensureItem { model.setPlace($0, place: place, exact: exact) }
                        },
                        done: { editing = nil })
                case .assignee:
                    ItemAssigneeEditor(
                        itemTitle: trimmed, members: model.members[list.docId], current: nil,
                        // "Unassigned" is what it already is.
                        pick: { who in
                            if let who { ensureItem { model.setAssignee($0, assignee: who) } }
                        },
                        done: { editing = nil })
                }
            }
            .presentationDetents(editor == .assignee ? [.medium, .large] : [.large])
            .presentationDragIndicator(.visible)
            .environmentObject(model)
        }
        // The date's page with no item yet: a day picked makes it, and
        // the page stays up on it.
        .navigationDestination(isPresented: $dateOpen) {
            CaptureDatePage(
                promoted: promoted, draft: draftInfo,
                ensure: { ensureItem($0) },
                clearHeld: { when = nil },
                close: { dateOpen = false })
                .environmentObject(model)
        }
        .attachesFiles($attaching) { urls in
            ensureItem { model.attachFiles($0, urls: urls) }
        }
        // The sheet closing, or a page pushed over the capture.
        .onDisappear { settle(.stay(nil), orNotes: true) }
        .onChange(of: scenePhase) {
            if scenePhase == .background { settle(.stay(nil), orNotes: true) }
        }
    }

    private var page: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Wraps like the title it becomes. A wrapping field
                // takes Return as a line break, so Return is caught as
                // it lands: it creates the item and closes the sheet.
                TextField("Title", text: $text, axis: .vertical)
                    .font(.title2.weight(.semibold))
                    .focused($focus, equals: .title)
                    .submitLabel(.done)
                    .onChange(of: text) {
                        guard text.contains(where: \.isNewline) else { return }
                        text = text.split(whereSeparator: \.isNewline).joined(separator: " ")
                        settle(.close)
                    }
                    // Into the notes, the caret goes on to the item's.
                    .onChange(of: focus) { was, now in
                        if was == .title { settle(.stay(now == .notes ? .notes : nil)) }
                    }
                if let error {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
                VStack(alignment: .leading, spacing: 14) {
                    listField
                    if let when { dateField(when) }
                    // The item's own pills, every field still to add.
                    ItemPillRow(
                        date: when == nil ? { open(.date) { dateOpen = true } } : nil,
                        place: { open(.place) { editing = .place } },
                        subtask: subtasksOpen ? nil : {
                            open(.subtasks) {
                                addingSubtask = true
                                subtasksOpen = true
                            }
                        },
                        assign: model.sharedWorkspaceName(list.docId) == nil
                            ? nil : { open(.assignee) { editing = .assignee } },
                        attach: model.canAttachFiles
                            ? { source in open(source == .photos ? .photos : .files) { attaching = source } } : nil
                    )
                }
                Divider()
                // The item's subtasks field, opened by the pill with no
                // title: the first subtask sent makes the item, and its
                // page takes over with the caret still in the field.
                if subtasksOpen {
                    ItemSubtasksField(
                        subtasks: [],
                        startAdding: $addingSubtask,
                        active: $subtasksActive,
                        add: { text, ticked, done in
                            ensureItem(
                                editing: .subtasks,
                                { model.addSubtask($0, text: text, ticked: ticked, done: done) },
                                failed: done)
                        },
                        setText: { _, _ in }, setDone: { _, _ in }, move: { _, _ in }, remove: { _ in }
                    )
                    .padding(.vertical, -10)
                    .onChange(of: subtasksActive) {
                        if !subtasksActive { subtasksOpen = false }
                    }
                    Divider()
                }
                // The item's notes, typed where its page has them and
                // held for it. With a title typed, the caret going in
                // leaves the title: the item is created and the caret
                // is in its notes.
                TextField("Notes", text: $notes, axis: .vertical)
                    .focused($focus, equals: .notes)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
                    .contentShape(Rectangle())
                    .onTapGesture { focus = .notes }
                    .accessibilityLabel("Notes")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(itemPageMargin)
        }
        .scrollBounceBehavior(.basedOnSize)
        .navigationBarTitleDisplayMode(.inline)
        // The item's status control, where it will be: the box is
        // only drawn (nothing to tick yet), the menu picks the state
        // the item is created in.
        .toolbar {
            SheetStatusControl {
                ItemCheckbox(state: .backlog).accessibilityHidden(true)
            } menu: {
                ItemStateMenu(states: Self.states, picked: state, label: state.label) { state = $0 }
            }
        }
        .onAppear { focus = .title }
    }

    /// The list the item will be created in, as the item page draws
    /// its list field. With a title typed, a tap leaves the title like
    /// any other: the item is created and the list editor opens on it.
    /// With none, the editor comes up to pick where the item will
    /// land.
    private var listField: some View {
        Button {
            if trimmed.isEmpty {
                pickingList = true
            } else {
                settle(.stay(.list))
            }
        } label: {
            HStack(spacing: 6) {
                FieldRow(text: list.name) { ListIcon(listId: list.listId, emoji: list.icon) }
                Spacer(minLength: 8)
                SharedWorkspaceBadge(name: model.sharedWorkspaceName(list.docId))
                Image(systemName: "chevron.right")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .itemField()
        }
        .buttonStyle(.plain)
        .accessibilityHint("Chooses the list the item goes in")
    }

    /// The day the item will be created on, drawn as the list field
    /// is. With a title typed, a tap creates the item and opens its
    /// date's page; with none, the page comes up over the capture, and
    /// a change made there creates it. The cross drops the date, title
    /// or none.
    private func dateField(_ day: String) -> some View {
        HStack(spacing: 6) {
            FieldRow(text: ItemView.dayText(day)) { Image(systemName: "calendar") }
            Spacer(minLength: 8)
            Button {
                when = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.tertiary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Clear date")
        }
        .itemField()
        .onTapGesture { open(.date) { dateOpen = true } }
    }

    /// The workspace's lists, with the target itself when it is not
    /// among them yet (the index has not loaded), so there is always
    /// a row to tick.
    private var listOptions: [ListRef] {
        let lists = model.lists(inDoc: list.docId)
        return lists.contains(where: { $0.listId == list.listId }) ? lists : lists + [list]
    }
}

/// The date's page over a capture: `ItemDatePage` for an item that may
/// not exist yet. Until it does, the boxes show what the capture holds
/// (`draft`) and a write makes the item first (`ensure`); once it does
/// (`promoted`, read), this is that item's date page, the same boxes
/// carrying on.
private struct CaptureDatePage: View {
    @EnvironmentObject private var model: AppModel
    let promoted: ItemRef?
    let draft: ItemInfo
    let ensure: (@escaping (ItemRef) -> Void) -> Void
    /// The capture's held date was taken off.
    let clearHeld: () -> Void
    let close: () -> Void

    var body: some View {
        let item = promoted.flatMap { model.itemDetails[$0.key] }
        ItemDateEditor(
            ref: promoted ?? ItemRef(docId: nil, itemId: "", title: ""),
            item: item ?? draft, abandon: close,
            ensure: item == nil ? ensure : nil,
            clearHeld: item == nil ? clearHeld : nil)
            .navigationTitle("Date")
            .navigationSubtitle(item.map { ItemTitle.shown($0.text) } ?? draft.text)
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: model.changeCount) {
                if let promoted { model.refreshItem(promoted) }
            }
    }
}
