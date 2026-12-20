// An item's page: the web client's task dialog (js/web/src/TaskDialog.tsx)
// laid out top to bottom: status, title, list, the fields it has
// (planned date, place, assignee, files) as a row each, a row of pills
// that add the ones it does not (`ItemPillRow`), then subtasks, notes
// and the activity log. Read from
// `Engine.item` and reread on every doc change while shown.
// It is a pushed page: a row pushes it onto Home's navigation stack
// (`HomeView`; the Map's sheet pushes it onto its own), and the back
// button or a swipe from the edge leaves it. Its navigation bar's
// buttons are the system's Liquid Glass: beside the back button the
// status control (the checkbox ticks and reopens the item, the state
// label beside it opens a menu of the workflow states); at the right
// the star, which stars and unstars it, and the more menu. The
// title, the subtasks and the notes are typed on the page itself
// (`ItemTitleField`, `ItemSubtasksField`, `ItemNotesField`), with no
// tick: a drag on the page puts the keyboard down. The pickers come up
// as sheets over the page: the list and assignee fields and the place
// row bring up theirs (`ItemListEditor`,
// `ItemAssigneeEditor`, `ItemPlaceEditor`). The date is the one field
// with a page of its own: the item's page says it whole in one box
// (`ItemDateField`), and a tap on that, or on the "Date" pill, pushes
// the date's page (`ItemDatePage`), where each box of the date has its
// own small sheet; everything else is display only.
// A new item is captured in a sheet (`ItemCaptureView`, opened by the
// bottom bar's add button): this page's fields over an item not yet
// made, and this page inside that sheet from the moment the title, or
// a value given to any other field, makes it a real item.

import MapKit
import MonoplanCore
import MonoplanMacKit
import SwiftUI

/// One item in one workspace: what a row opens. `docId` nil is the
/// Personal workspace; `title` is what the row already shows, so the
/// page has its heading before the fetch lands.
struct ItemRef: Hashable, Identifiable {
    let docId: String?
    let itemId: String
    let title: String

    var key: String { "\(docId ?? "")/\(itemId)" }
    var id: String { key }
}

private struct OpenItemKey: EnvironmentKey {
    static let defaultValue: (ItemRef) -> Void = { _ in }
}

extension EnvironmentValues {
    /// Open an item's page; set by Home, which pushes it.
    var openItem: (ItemRef) -> Void {
        get { self[OpenItemKey.self] }
        set { self[OpenItemKey.self] = newValue }
    }
}

private struct CaptureItemKey: EnvironmentKey {
    static let defaultValue: (ListRef?, String?) -> Void = { _, _ in }
}

extension EnvironmentValues {
    /// Open the capture sheet on a new item for this list (nil: the
    /// Personal Inbox), dated this day if one is given (`YYYY-MM-DD`);
    /// set by `capturesItems()`.
    var captureItem: (ListRef?, String?) -> Void {
        get { self[CaptureItemKey.self] }
        set { self[CaptureItemKey.self] = newValue }
    }
}

private struct ShowInListKey: EnvironmentKey {
    static let defaultValue: ((String, ListRef) -> Void)? = nil
}

extension EnvironmentValues {
    /// "Show in List" for an item's page on Home's stack: Home swaps
    /// the page for the list's (item id, list). Nil anywhere else (a
    /// capture's sheet, the Map's): the page closes itself and asks
    /// the model (`AppModel.reveal`).
    var showInList: ((String, ListRef) -> Void)? {
        get { self[ShowInListKey.self] }
        set { self[ShowInListKey.self] = newValue }
    }
}

extension View {
    /// `captureItem` anywhere under this view (Home's whole navigation
    /// stack, pushed pages included) opens the capture sheet over it.
    func capturesItems() -> some View { modifier(CaptureSheet()) }
}

/// One capture: the list it starts aimed at, and the day it starts
/// dated when it comes from the Calendar. Each has its own identity,
/// so the sheet stays up while the capture inside it becomes an item.
struct CaptureTarget: Identifiable {
    let id = UUID()
    let list: ListRef
    var when: String? = nil
}

private struct CaptureSheet: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @State private var capture: CaptureTarget?

    func body(content: Content) -> some View {
        content
            // Nothing to capture into before the session has loaded.
            .environment(\.captureItem) { list, when in
                guard let list = list ?? model.lists(inDoc: nil).first else { return }
                capture = CaptureTarget(list: list, when: when)
            }
            // One navigation stack for the capture and the item's page
            // it becomes: each puts its own buttons in the bar. Only
            // the item's date page is pushed on it. A page sheet: full
            // height only.
            .sheet(item: $capture) { target in
                NavigationStack {
                    ItemCaptureView(target: target)
                }
                .presentationDragIndicator(.visible)
                .environmentObject(model)
            }
            // A tapped reminder's item is pushed by Home: out of its way.
            .onChange(of: model.tappedReminder) { _, tapped in
                if tapped != nil { capture = nil }
            }
    }
}

private struct ItemSubpageKey: EnvironmentKey {
    static let defaultValue: (Bool) -> Void = { _ in }
}

extension EnvironmentValues {
    /// A page pushed over an item's page (the date's) says when it
    /// comes up (true) and goes (false); set by Home, whose bottom bar
    /// stays away meanwhile.
    var itemSubpage: (Bool) -> Void {
        get { self[ItemSubpageKey.self] }
        set { self[ItemSubpageKey.self] = newValue }
    }
}

private struct ItemRefKey: EnvironmentKey {
    static let defaultValue: ItemRef? = nil
}

extension EnvironmentValues {
    /// The item a row stands for; set by `ItemLink`, read by the row's
    /// `CheckboxRow` for its two taps.
    var itemRef: ItemRef? {
        get { self[ItemRefKey.self] }
        set { self[ItemRefKey.self] = newValue }
    }
}

/// Names the item a list row stands for. The row itself (`CheckboxRow`)
/// does the work: its checkbox ticks the item, the rest of it opens the
/// item's page. No disclosure chevron: every row opens one.
struct ItemLink<Label: View>: View {
    let ref: ItemRef
    @ViewBuilder let label: Label

    init(_ ref: ItemRef, @ViewBuilder label: () -> Label) {
        self.ref = ref
        self.label = label()
    }

    var body: some View {
        label.environment(\.itemRef, ref)
    }
}

struct ItemView: View {
    @EnvironmentObject private var model: AppModel
    /// The item as the page was opened on it.
    private let opened: ItemRef
    /// Where it lives now, once it has been moved to another
    /// workspace from this page: the page follows it and stays up.
    @State private var moved: ItemRef?
    private var ref: ItemRef { moved ?? opened }
    /// An editor to open straight away: a capture that became this
    /// item on the way to its date or place.
    private let startEditing: Editor?
    /// A list of another workspace was picked and the move changes who
    /// sees the item: waiting on its confirmation.
    @State private var crossing: Crossing?
    /// The same, picked in the list editor: asked once its sheet has
    /// gone, since an alert cannot come up over a sheet on its way out.
    @State private var pendingCrossing: Crossing?

    private struct Crossing {
        let list: ListRef
        let workspace: String
        let note: String
    }

    init(ref: ItemRef, startEditing: Editor? = nil) {
        opened = ref
        self.startEditing = startEditing
        _addingSubtask = State(initialValue: startEditing == .subtasks)
        _subtasksOpen = State(initialValue: startEditing == .subtasks)
        _editingNotes = State(initialValue: startEditing == .notes)
    }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.showInList) private var showInList
    /// The field editor that is up as a sheet over the page, if one is.
    @State private var editing: Editor?
    /// `startEditing` has been acted on.
    @State private var started = false
    /// The subtasks field is to open with the caret in its add field.
    @State private var addingSubtask: Bool
    /// The "Subtask" pill was tapped: the subtasks field is shown though
    /// the item has none yet. Left without one added, it goes again.
    @State private var subtasksOpen: Bool
    /// The date's page (`ItemDatePage`) is pushed over this one: the
    /// date's box or the "Date" pill was tapped. Opened on no date and
    /// left without a day picked, it goes again by itself.
    @State private var dateOpen = false
    /// The caret is in the subtasks field.
    @State private var subtasksActive = false
    /// A subtask has been sent from here: the field stays, the reread
    /// about to bring the row.
    @State private var sentSubtask = false
    /// The caret is in the notes; set to put it there (a capture's
    /// way in).
    @State private var editingNotes: Bool
    /// The attachment picker that is up, if one is.
    @State private var attaching: AttachSource?
    /// The "Delete" of the more menu is waiting on its confirmation.
    @State private var confirmingDelete = false

    enum Editor: Identifiable {
        case list
        /// Not a sheet: the date's page, pushed (`ItemDatePage`); on
        /// an item with no date, the start day's picker up over it.
        case date
        case place
        case assignee
        case notes
        /// Not an editor of its own: the page's subtasks field, the
        /// caret in its add field (a capture's way in).
        case subtasks
        /// Nor these: the page's attachment pickers.
        case photos
        case files

        var id: Self { self }
    }

    /// An editor comes up as a sheet over the page.
    private func edit(_ editor: Editor) {
        switch editor {
        // Edited on the page itself: its field opens, the caret in.
        case .subtasks:
            addingSubtask = true
            subtasksOpen = true
        case .notes: editingNotes = true
        // A page of its own, pushed.
        case .date: dateOpen = true
        // Pickers the system brings up over the page.
        case .photos: attaching = .photos
        case .files: attaching = .files
        default: editing = editor
        }
    }

    private func endEditing() { editing = nil }

    private var item: ItemInfo? { model.itemDetails[ref.key] }

    /// The item's workspace when it is a shared one, for the list field
    /// and the list editor's rows.
    private var workspace: String? { ref.docId.flatMap(model.sharedWorkspaceName) }

    var body: some View {
        page
            .onAppear {
                model.refreshItem(ref)
                model.noteViewed(ref)
                if let startEditing, !started {
                    started = true
                    edit(startEditing)
                }
            }
            .onChange(of: model.changeCount) { model.refreshItem(ref) }
            // The date's page, on whatever stack this page is in
            // (Home's, the Map's, a capture's).
            .navigationDestination(isPresented: $dateOpen) {
                ItemDatePage(ref: ref) { dateOpen = false }
                    .environmentObject(model)
            }
            // One navigation stack per editor, for its bar. The pickers
            // write as they are picked and have a cross alone (the date
            // has a page instead, each box on it with a sheet of its
            // own). A drag down closes any of them as the cross does.
            .sheet(item: $editing, onDismiss: {
                crossing = pendingCrossing
                pendingCrossing = nil
            }) { editor in
                NavigationStack {
                    if let item { self.editor(editor, item) }
                }
                // A handful of members fits in half the screen.
                .presentationDetents(editor == .assignee ? [.medium, .large] : [.large])
                .presentationDragIndicator(.visible)
                .environmentObject(model)
            }
        .alert(
            "Move to \(crossing?.workspace ?? "")?",
            isPresented: Binding(get: { crossing != nil }, set: { if !$0 { crossing = nil } }),
            presenting: crossing
        ) { crossing in
            Button("Move") { model.moveItem(ref, across: crossing.list) { moved = $0 } }
            Button("Cancel", role: .cancel) {}
        } message: { crossing in
            Text(crossing.note)
        }
    }

    @ViewBuilder
    private func editor(_ editor: Editor, _ item: ItemInfo) -> some View {
        switch editor {
        case .list:
            ItemListEditor(
                itemTitle: ItemTitle.shown(item.text), lists: listOptions(item), current: item.listId,
                workspace: workspace,
                others: otherListOptions(item),
                pick: { if $0.listId != item.listId { model.moveItem(ref, toList: $0.listId) } },
                pickOther: moveAcross,
                done: endEditing)
        case .place:
            ItemPlaceEditor(pick: { model.setPlace(ref, place: $0, exact: $1) }, done: endEditing)
        case .assignee:
            ItemAssigneeEditor(
                itemTitle: ItemTitle.shown(item.text), members: ref.docId.flatMap { model.members[$0] },
                current: item.assignee,
                pick: { model.setAssignee(ref, assignee: $0) },
                done: endEditing)
        // Never a sheet: `edit` handles them.
        case .date, .notes, .subtasks, .photos, .files: EmptyView()
        }
    }

    /// A list of another workspace was picked: the item moves there
    /// and the page follows it. Asked first only when the move changes
    /// who sees the item (spec/sharing-plan.md "Cross-doc move"), once
    /// the list editor's sheet has gone.
    private func moveAcross(_ list: ListRef) {
        if let note = model.moveChangesAudience(from: ref.docId, to: list.docId) {
            pendingCrossing = Crossing(list: list, workspace: model.workspaceLabel(list.docId), note: note)
        } else {
            model.moveItem(ref, across: list) { moved = $0 }
        }
    }

    private var page: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Typed where it is (`ItemTitleField`); a binned
                // item's stays as it is, like its other fields, and so
                // does the row's own until the item has loaded.
                if let item, item.binnedAt == nil {
                    ItemTitleField(ref: ref, item: item).id(ref.key)
                } else {
                    ItemTitleText(item?.text ?? ref.title)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(item?.closedAt == nil ? .primary : .secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let item {
                    fields(item)
                    Divider()
                    // Only once there is one, or the "Subtask" pill
                    // has asked for the first. A binned item's are
                    // shown, not edited.
                    if !item.subtasks.isEmpty || (subtasksOpen && item.binnedAt == nil) {
                        ItemSubtasksField(
                            subtasks: item.subtasks, locked: item.binnedAt != nil,
                            startAdding: $addingSubtask,
                            active: $subtasksActive,
                            add: { text, ticked, done in
                                sentSubtask = true
                                model.addSubtask(ref, text: text, ticked: ticked, done: done)
                            },
                            setText: { model.setSubtaskText(ref, subtask: $0, text: $1) },
                            setDone: { model.setSubtaskDone(ref, subtask: $0, done: $1) },
                            move: { model.moveSubtask(ref, subtask: $0, index: $1) },
                            remove: {
                                // The last one: the field stays only
                                // while the caret is in it, and then
                                // the pill is back.
                                if item.subtasks.count <= 1 {
                                    subtasksOpen = subtasksActive
                                    sentSubtask = false
                                }
                                model.removeSubtask(ref, subtask: $0)
                            }
                        )
                        .id(ref.key)
                        // A row is a 44 pt target around a line of
                        // text: the slack over the first and under the
                        // last is given back, so they sit as far from
                        // the dividers as the date and place rows do.
                        .padding(.vertical, -10)
                        // Opened by the pill and left with nothing
                        // typed: the pill comes back.
                        .onChange(of: subtasksActive) {
                            if !subtasksActive, !sentSubtask { subtasksOpen = false }
                        }
                        Divider()
                    }
                    notes(item)
                    Divider()
                    activity(item)
                } else if let error = model.itemErrors[ref.key] {
                    Text(error).foregroundStyle(.red)
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(itemPageMargin)
        }
        // The pickers behind the "Upload file" pill and the files
        // field's own row.
        .attachesFiles($attaching) { model.attachFiles(ref, urls: $0) }
        // No pull-to-refresh: the page refetches on every doc change by
        // itself. Content that fits does not scroll at all, so in a
        // capture's sheet a drag anywhere on it pulls the sheet down.
        .scrollBounceBehavior(.basedOnSize)
        // The title, the subtasks and the notes are typed in on the
        // page itself.
        .scrollDismissesKeyboard(.interactively)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { bar }
        // A hard delete cannot be taken back (no undo here, and the
        // bin was the second chance), so it asks first.
        .confirmationDialog("Delete this item for good?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                model.deleteBinned(ref)
                dismiss()
            }
        } message: {
            Text("It is removed from every device and cannot be restored.")
        }
    }

    /// The page's navigation bar. At the left, the status control (`SheetStatusControl`): the checkbox
    /// ticks and reopens, the label opens a menu of the states. A
    /// binned item just says so (the bin masks the state; Restore is
    /// the way out), and one that has not loaded shows an inert box.
    /// At the right, the star and the more menu.
    @ToolbarContentBuilder
    private var bar: some ToolbarContent {
        if let item, item.binnedAt == nil {
            SheetStatusControl {
                ItemCheckButton(ref: ref, state: item.state)
            } menu: {
                stateMenu(item)
            }
        } else {
            SheetStatusLabel(state: item?.state ?? .backlog, text: item == nil ? "" : String(localized: "Binned"))
        }
        // Only an Open item can be starred (spec/focus.md): a closed
        // or binned one has no star to show or set.
        // With a star, the two are one item laid out here: as two
        // items the bar spaces them itself, further apart than wanted.
        if let item, item.binnedAt == nil, item.closedAt == nil {
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 0) {
                    StarButton(starred: item.starred, width: Self.pairedButtonWidth) {
                        model.setStarred(ref, starred: !item.starred)
                    }
                    moreMenu(item, width: Self.pairedButtonWidth)
                }
                .fixedSize()
            }
        } else if let item {
            ToolbarItem(placement: .topBarTrailing) { moreMenu(item) }
        }
    }

    /// The width each of the star and the more menu takes when they
    /// share the glass: the distance between their centres, and the
    /// width of each one's tap target.
    private static let pairedButtonWidth: CGFloat = 34

    /// The "…" menu: what is done to the item as a whole. An item goes
    /// to the bin and the page closes on it, as it leaves the list
    /// underneath. A binned one (reached from search) can be restored,
    /// which keeps the page up on the item as it was, or deleted for
    /// good after a confirmation. "Show in List" leaves the page for
    /// the item's list page, scrolled to its row (`parentList`).
    /// `width` is set when it shares the glass with the star: the
    /// label is then that wide, all of it the tap target.
    private func moreMenu(_ item: ItemInfo, width: CGFloat? = nil) -> some View {
        Menu {
            if let list = parentList(item) {
                Button("Show in \(list.name)", systemImage: "list.bullet") {
                    if let showInList {
                        showInList(ref.itemId, list)
                    } else {
                        model.reveal(ref.itemId, in: list)
                        dismiss()
                    }
                }
            }
            if item.binnedAt == nil {
                // No asking first: the Bin gives it back.
                Button("Move to Bin", systemImage: "trash", role: .destructive) {
                    model.setBinned(ref, binned: true)
                    dismiss()
                }
            } else {
                Button("Restore", systemImage: "arrow.uturn.backward") {
                    model.setBinned(ref, binned: false)
                }
                Button("Delete", systemImage: "trash", role: .destructive) {
                    confirmingDelete = true
                }
            }
        } label: {
            if let width {
                Image(systemName: "ellipsis")
                    .frame(width: width, height: 36)
                    .contentShape(Rectangle())
                    .accessibilityLabel("More")
            } else {
                Label("More", systemImage: "ellipsis")
            }
        }
    }

    /// The list page the item is a row of, for "Show in List": its own
    /// list. None for a closed or binned item (no list page shows it)
    /// and none for an Inbox item, its list row gone included (the
    /// catch-all, spec/inbox-plan.md): the Inbox is an arrival-ordered
    /// queue with nothing to see around the row, and a dated one has no
    /// row there at all (the Calendar's).
    private func parentList(_ item: ItemInfo) -> ListRef? {
        guard item.binnedAt == nil, item.closedAt == nil, item.listId != "inbox" else { return nil }
        return model.lists(inDoc: ref.docId).first { $0.listId == item.listId }
    }

    /// The item's fields. The list is always there, a divider under
    /// it. Then a row
    /// for each other field the item has, in the pills' order: planned
    /// date (a pending date suggestion stands in its place until it is
    /// answered), place, assignee, files, with a divider between one
    /// row and the next. Last, the pills that add the ones it does not
    /// have (`ItemPillRow`), the first subtask among them (its field
    /// is further down the page); a binned item, whose fields stay as
    /// they are, has none.
    private func fields(_ item: ItemInfo) -> some View {
        let open = item.binnedAt == nil
        let uploads = model.fileUploads.filter { $0.workspace == ref.docId && $0.item == ref.itemId }
        let hasFiles = !item.files.isEmpty || !uploads.isEmpty
        let dated = item.when != nil || item.pendingSuggestion != nil
        let assigned = assignable && item.assignee != nil
        return VStack(alignment: .leading, spacing: 14) {
            listField(item)
            // A line under the list, whatever comes next: the pill row
            // brings its own when it is all there is.
            if dated || item.place != nil || assigned || hasFiles || !open { Divider() }
            if dated {
                ItemDateField(
                    item: item,
                    // A binned item's date is shown, not changed.
                    open: open ? { edit(.date) } : nil,
                    answer: { suggested, yes in
                        if yes {
                            model.setWhen(ref, when: suggested)
                        } else {
                            model.setWhenSuggested(ref, when: nil)
                        }
                    })
            }
            if let place = item.place {
                if dated { Divider() }
                placeRows(item, place)
            }
            if assigned {
                if dated || item.place != nil { Divider() }
                assigneeField(item)
            }
            // A binned item's files are shown and can be saved.
            if hasFiles {
                if dated || item.place != nil || assigned { Divider() }
                ItemFilesField(
                    files: item.files, uploads: uploads, locked: !open,
                    canAttach: model.canAttachFiles,
                    pick: { attaching = $0 },
                    open: { model.openFile(ref, file: $0, done: $1) },
                    remove: { model.removeFile(ref, fileId: $0.id) },
                    dismissUpload: { model.dismissUpload($0) }
                )
                .id(ref.key)
                // A row is a 44 pt target around a line of text: the
                // slack over the first and under the last is given
                // back.
                .padding(.vertical, -10)
            }
            if open {
                ItemPillRow(
                    date: dated ? nil : { edit(.date) },
                    place: item.place == nil ? { edit(.place) } : nil,
                    subtask: item.subtasks.isEmpty && !subtasksOpen ? { edit(.subtasks) } : nil,
                    assign: assignable && !assigned ? { edit(.assignee) } : nil,
                    // Without an account there is nowhere to put one.
                    attach: !hasFiles && model.canAttachFiles ? { attaching = $0 } : nil)
            }
        }
    }

    /// The place: a plain row as the date's, no fill behind it, a tap
    /// on it bringing up
    /// the search for another place and the cross at its end taking
    /// the place off, asked first. The row holds the place's name
    /// alone, its pin level with the middle of it. Under it the map
    /// card when the place has coordinates, and under that the
    /// address. A binned item's is shown, not changed.
    @ViewBuilder
    private func placeRows(_ item: ItemInfo, _ place: Place) -> some View {
        let open = item.binnedAt == nil
        HStack(spacing: 4) {
            // The date row's anatomy.
            HStack(spacing: 12) {
                PinIcon()
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                Text(place.label)
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { if open { edit(.place) } }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(open ? .isButton : [])
            if open {
                ClearCross(
                    label: String(localized: "Clear location"),
                    confirm: String(localized: "Remove this location?")
                ) { model.setPlace(ref, place: nil) }
            }
        }
        // No fill behind it: in line with the plain rows, the cross's
        // glyph at the page's edge.
        .padding(.leading, itemFieldInset)
        .padding(.trailing, open ? 4 : itemFieldInset)
        .itemFieldOutset()
        if let lat = place.lat, let lon = place.lon {
            PlaceMapCard(label: place.label, coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon))
        }
        if let address = place.address, !address.isEmpty {
            Text(address)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        if place.lat != nil, place.lon != nil {
            // An event's place is where it happens, not somewhere
            // to be told about on arrival (spec/place-alerts.md).
            if !item.event {
                placeAlertSwitch(item).disabled(item.binnedAt != nil)
                // On, but this iPhone will not show it: say why.
                if item.placeAlert, item.binnedAt == nil {
                    PlaceAlertBlockedRow(location: model.placeLocation)
                }
            }
        }
    }

    /// Whether being near this task's place shows a notification
    /// (spec/place-alerts.md): this account's own choice for the task,
    /// off until turned on, kept in Home and so the same on every
    /// device and unseen by other members. The alert itself is shown
    /// only by an iPhone whose Settings allow it.
    private func placeAlertSwitch(_ item: ItemInfo) -> some View {
        Toggle("Notify when nearby", isOn: Binding(
            get: { item.placeAlert },
            set: { model.setPlaceAlert(ref, on: $0) }
        ))
        .frame(minHeight: 36)
    }

    /// The states a status menu offers: all six, in ladder order.
    private static let taskStates: [ItemState] = [.backlog, .todo, .inProgress, .review, .done, .cancelled]

    /// The state label as a pull-down menu: the current state ticked, a
    /// pick moves the item there in one write.
    private func stateMenu(_ item: ItemInfo) -> some View {
        ItemStateMenu(
            states: Self.taskStates,
            picked: item.state,
            label: item.state.label,
            name: { $0.label },
            pick: { model.setState(ref, state: $0) })
    }

    /// The list editor's rows: the workspace's lists, plus the item's
    /// own list when it is not among them (archived, or the calendar's),
    /// so there is always a row to tick.
    private func listOptions(_ item: ItemInfo) -> [ListRef] {
        // For an item with a date, "no list" is the Calendar, not Inbox.
        let lists = model.lists(inDoc: ref.docId).map { Self.noList($0, dated: item.when != nil) }
        if lists.contains(where: { $0.listId == item.listId }) { return lists }
        let own = ListRef(docId: ref.docId ?? "", listId: item.listId, name: item.listLabel, icon: item.listIcon)
        return lists + [own]
    }

    /// The other workspaces' rows, "no list" named the same way.
    private func otherListOptions(_ item: ItemInfo) -> [ListGroup] {
        model.otherLists(thanDoc: ref.docId).map { group in
            ListGroup(
                docId: group.docId, name: group.name, shared: group.shared,
                lists: group.lists.map { Self.noList($0, dated: item.when != nil) })
        }
    }

    private static func noList(_ list: ListRef, dated: Bool) -> ListRef {
        guard dated, list.listId == "inbox" else { return list }
        return ListRef(docId: list.docId, listId: list.listId, name: NoList.label(dated: true), calendar: true)
    }

    /// The item's list, drawn as a field: full width, a faint fill, a
    /// full-height (44pt) tap target. The box is as wide as the page's
    /// other content, edge to edge with the title and the map, so its
    /// icon and text sit a little in from the plain rows' under it. A tap
    /// brings up the list editor (`ItemListEditor`), as the
    /// date and place rows do with theirs; a system menu here covered
    /// the item it was moving. The editor offers every other
    /// workspace's lists under the item's own. A binned item stays
    /// put.
    private func listField(_ item: ItemInfo) -> some View {
        Button {
            edit(.list)
        } label: {
            HStack(spacing: 6) {
                FieldRow(text: item.listLabel) {
                    ListIcon(listId: item.listId, emoji: item.listIcon, calendar: item.when != nil)
                }
                Spacer(minLength: 8)
                SharedWorkspaceBadge(name: workspace)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .itemField()
        }
        .buttonStyle(.plain)
        .disabled(item.binnedAt != nil)
        .accessibilityHint("Moves the item to another list")
    }

    /// Whether the item can be assigned: on a shared workspace
    /// (spec/sharing-plan.md "Assignment"), a workspace of one
    /// included, never on the Personal one.
    private var assignable: Bool { ref.docId != nil && workspace != nil }

    /// Who the item is assigned to, once it is assigned (the "Assign"
    /// pill is the way in before that). A plain row, no box until it is
    /// pressed; a tap brings up the assignee editor
    /// (`ItemAssigneeEditor`), as the list field does with its own. A
    /// binned item stays as it is.
    @ViewBuilder
    private func assigneeField(_ item: ItemInfo) -> some View {
        if let docId = ref.docId, let id = item.assignee {
            let members = model.members[docId]
            Button {
                edit(.assignee)
            } label: {
                // The assignee's avatar in the icon's place (a former
                // member's is the dashed "?").
                FieldRow(text: ItemAssigneeEditor.name(of: id, in: members)) {
                    MemberAvatar(
                        accountId: id,
                        email: members?.first(where: { $0.accountId == id })?.email,
                        side: 22)
                }
            }
            .buttonStyle(BareFieldStyle())
            .disabled(item.binnedAt != nil)
            .itemFieldOutset()
            .accessibilityHint("Assigns the item to a member")
        }
    }

    /// The notes, typed where they are (`ItemNotesField`). A binned
    /// item's stay as they are, like its other fields, and can be
    /// selected instead.
    @ViewBuilder
    private func notes(_ item: ItemInfo) -> some View {
        if item.binnedAt != nil {
            if item.notes.isEmpty {
                Text("Notes").foregroundStyle(.tertiary)
            } else {
                Text(item.notes).textSelection(.enabled)
            }
        } else {
            ItemNotesField(ref: ref, notes: item.notes, editing: $editingNotes)
                .id(ref.key)
        }
    }

    /// The item's timeline as label and value rows, the label at the
    /// leading edge and the value at the trailing: who created it (on
    /// a shared workspace), when, and once closed, when and how long
    /// it took.
    private func activity(_ item: ItemInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            // Who added it, on a shared workspace: their email beside
            // their avatar, the avatar alone while the members are not
            // known.
            if let docId = ref.docId, workspace != nil, let creator = item.item.createdBy {
                let members = model.members[docId]
                let member = members?.first(where: { $0.accountId == creator })
                activityRow(String(localized: "Created by")) {
                    if members != nil {
                        Text(verbatim: member?.email ?? String(localized: "A former member"))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    MemberAvatar(accountId: creator, email: member?.email, side: 18)
                }
            }
            activityRow(String(localized: "Created"), Self.stamp(item.createdAt))
            if let closedAt = item.closedAt {
                activityRow(
                    item.state == .done ? String(localized: "Completed") : String(localized: "Cancelled"),
                    Self.stamp(closedAt))
                if let took = Self.elapsed(from: item.createdAt, to: closedAt) {
                    activityRow(String(localized: "Elapsed"), took)
                }
            }
            // In the Bin: when it went there, the last row.
            if let binnedAt = item.binnedAt {
                activityRow(String(localized: "Binned"), Self.stamp(binnedAt))
            }
        }
        .foregroundStyle(.secondary)
    }

    private func activityRow(_ label: String, _ value: String) -> some View {
        activityRow(label) {
            Text(verbatim: value)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
        }
    }

    private func activityRow(_ label: String, @ViewBuilder value: () -> some View) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(verbatim: label)
            Spacer(minLength: 0)
            value()
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Formatting

    /// A planned date: "Saturday 12 Sep" (with the year once it is not
    /// this one), and "at 14:00" after it when timed.
    static func whenText(_ when: String) -> String {
        let day = dayText(String(when.prefix(10)))
        guard when.count >= 16 else { return day }
        return String(localized: "\(day) at \(String(when.dropFirst(11).prefix(5)))")
    }

    /// A planned date said short, for a row's note: "Today 14:00",
    /// "Tomorrow", the weekday alone within the week ahead ("Friday
    /// 14:00"), otherwise the day and month ("13 Feb"), with the year
    /// once it is not this one.
    static func shortWhenText(_ when: String, now: Date = Date(), calendar: Calendar = .current) -> String {
        let day = String(when.prefix(10))
        var name = day
        if let date = Agenda.start(of: day, calendar: calendar) {
            let today = calendar.startOfDay(for: now)
            let ahead = calendar.dateComponents([.day], from: today, to: calendar.startOfDay(for: date)).day ?? 0
            switch ahead {
            case 0: name = String(localized: "Today")
            case 1: name = String(localized: "Tomorrow")
            case 2...6: name = date.formatted(.dateTime.weekday(.wide))
            default:
                name = calendar.isDate(date, equalTo: now, toGranularity: .year)
                    ? date.formatted(.dateTime.day().month(.abbreviated))
                    : date.formatted(.dateTime.day().month(.abbreviated).year())
            }
        }
        return when.count >= 16 ? "\(name) \(when.dropFirst(11).prefix(5))" : name
    }

    /// A `YYYY-MM-DD` spelled out in the local calendar; the raw text if
    /// it does not parse.
    static func dayText(_ day: String, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let date = Agenda.start(of: day, calendar: calendar) else { return day }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
        }
        return date.formatted(.dateTime.weekday(.wide).day().month(.abbreviated).year())
    }

    /// An instant for the activity log: "Today 2:05 PM" today, otherwise
    /// the locale's day and abbreviated month, "9 Nov 2:05 PM", the year
    /// only when it is not this one. The rows show it in monospaced
    /// digits, end-aligned, so they compare at a glance one under the
    /// other.
    static func stamp(_ millis: Int64, now: Date = Date(), calendar: Calendar = .current) -> String {
        let date = Date(timeIntervalSince1970: Double(millis) / 1000)
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) {
            return String(localized: "Today \(time)")
        }
        let day = calendar.isDate(date, equalTo: now, toGranularity: .year)
            ? date.formatted(.dateTime.day().month(.abbreviated))
            : date.formatted(.dateTime.day().month(.abbreviated).year())
        return day + " " + time
    }

    /// "1d 3h": two units at most, the larger first, the smaller only
    /// when it is not zero, each a single letter (y, d, h, m, s; no
    /// weeks or months, whose letters would be taken for something
    /// else). The same in every language.
    static func elapsed(from start: Int64, to end: Int64) -> String? {
        let seconds = max(0, end - start) / 1000
        let units: [(Int64, String)] = [(365 * 86400, "y"), (86400, "d"), (3600, "h"), (60, "m"), (1, "s")]
        guard let first = units.firstIndex(where: { seconds >= $0.0 }) else { return "0s" }
        let whole = seconds / units[first].0
        var text = "\(whole)\(units[first].1)"
        if first + 1 < units.count {
            let rest = (seconds - whole * units[first].0) / units[first + 1].0
            if rest > 0 { text += " \(rest)\(units[first + 1].1)" }
        }
        return text
    }
}

/// The item page's title, edited where it is shown: a field that
/// wraps like the heading it is. A tap puts the caret in; Return takes
/// it out (a title is one line, as on the web). There is nothing to
/// cancel: what was typed is written when the caret leaves, when the
/// page is left, and when the app leaves the screen. An empty title is
/// not kept: the title goes back to what it was. A date phrase the new
/// title brings is written with it as the item's date suggestion, and
/// one it loses takes its suggestion along (`WhenSuggest.edit`).
/// The URLs in it (`TitleLink`, as the web and the Mac find them) are
/// links while the caret is out: a tap on one asks whether to open it
/// or edit the title (a URL can fill the title, leaving nowhere else
/// to tap), a tap anywhere else on the title puts the caret in, at its
/// end.
struct ItemTitleField: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    let ref: ItemRef
    let item: ItemInfo
    @State private var text: String
    /// The title as the engine last had it from here.
    @State private var base: String
    @FocusState private var focused: Bool
    /// A tap on the title just landed on a link: it is not also a tap
    /// to edit.
    @State private var tappedLink = false
    /// The link tapped, while the dialog asks what to do with it.
    @State private var asked: URL?

    init(ref: ItemRef, item: ItemInfo) {
        self.ref = ref
        self.item = item
        _text = State(initialValue: item.text)
        _base = State(initialValue: item.text)
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Write the title if it has changed. `settle` (the caret is out)
    /// also tidies the field: an empty title goes back to the last
    /// one kept, and stray spaces at the ends go.
    private func write(settle: Bool) {
        if !trimmed.isEmpty, trimmed != base {
            let suggestion = WhenSuggest.edit(
                title: trimmed, was: base, when: item.when, pending: item.whenSuggested,
                closed: item.closedAt != nil)
            model.setText(ref, text: trimmed, suggestion: SuggestionChange(suggestion))
            base = trimmed
        }
        if settle { text = base }
    }

    private var ink: Color { item.closedAt == nil ? .primary : .secondary }

    var body: some View {
        let links = TitleLink.find(in: text)
        // Out of the field, a linked title is drawn as text over the
        // field's own (drawn clear, so the two never show at once and
        // the page does not move as the caret comes and goes).
        let resting = !focused && !links.isEmpty
        ZStack(alignment: .topLeading) {
            field.foregroundStyle(resting ? .clear : ink)
            if resting {
                Text(Self.linked(text, links: links))
                    .foregroundStyle(ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .environment(\.openURL, OpenURLAction { url in
                        tappedLink = true
                        asked = url
                        return .handled
                    })
                    // With the link's own tap, not in its place: the
                    // tap was on a link or it puts the caret in.
                    .simultaneousGesture(TapGesture().onEnded {
                        DispatchQueue.main.async {
                            if !tappedLink { focused = true }
                            tappedLink = false
                        }
                    })
                    // The field is what VoiceOver reads and edits.
                    .accessibilityHidden(true)
            }
        }
        .font(.title2.weight(.semibold))
        .confirmationDialog(
            asked?.absoluteString ?? "", isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }),
            titleVisibility: .visible, presenting: asked
        ) { url in
            Button("Open Link") { openURL(url) }
            Button("Edit Title") { focused = true }
        }
    }

    /// The title with its URLs as links, in the tint and underlined.
    private static func linked(_ title: String, links: [TitleLink]) -> AttributedString {
        var result = AttributedString(title)
        for link in links {
            guard let range = Range(link.range, in: result) else { continue }
            result[range].link = link.url
            result[range].foregroundColor = .accentColor
            result[range].underlineStyle = .single
        }
        return result
    }

    private var field: some View {
        // A wrapping field takes Return as a line break, so Return is
        // caught as it lands and takes the caret out instead.
        TextField("Title", text: $text, axis: .vertical)
            .focused($focused)
            .submitLabel(.done)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onChange(of: text) {
                guard text.contains(where: \.isNewline) else { return }
                text = text.split(whereSeparator: \.isNewline).joined(separator: " ")
                focused = false
            }
            .onChange(of: focused) { if !focused { write(settle: true) } }
            // A title changed elsewhere shows once nothing is being
            // typed over it.
            .onChange(of: item.text) {
                guard !focused else { return }
                text = item.text
                base = item.text
            }
            // The app may not come back from the background.
            .onChange(of: scenePhase) { if scenePhase != .active { write(settle: false) } }
            // The page left with the caret still in.
            .onDisappear { write(settle: false) }
    }
}

/// The star at the top right of an item's page, beside the more menu:
/// the web dialog's glyph (`.task-dialog-pin-toggle`,
/// `js/web/src/icons/star-filled.svg`, in the asset catalog as
/// `StarFill` and, stroked, `StarStroke`) on the bar's glass, a thin
/// outline that fills yellow when the item is starred; a tap flips it.
private struct StarButton: View {
    let starred: Bool
    /// The width of the button, all of it the tap target.
    let width: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Image("StarFill")
                    .resizable()
                    .foregroundStyle(starred ? StarMark.fill : .clear)
                Image("StarStroke")
                    .resizable()
                    .foregroundStyle(Color.primary.opacity(0.7))
            }
            .frame(width: 22, height: 22)
            .frame(width: width, height: 36)
            .contentShape(Rectangle())
        }
        .sensoryFeedback(.selection, trigger: starred)
        .accessibilityLabel(starred ? String(localized: "Unstar") : String(localized: "Star"))
    }
}

/// A place with coordinates as a small map: a pin at the spot, a few
/// streets around it. The map is a picture, not a control (no pan or
/// zoom, so it never fights the page's scroll); a tap anywhere on it
/// opens the spot in Apple Maps under the place's own label. Map tiles
/// come from Apple, so showing the card tells Apple roughly where the
/// place is (as the web's lookup tells Komoot what was typed).
private struct PlaceMapCard: View {
    @Environment(\.openURL) private var openURL
    let label: String
    let coordinate: CLLocationCoordinate2D

    var body: some View {
        Map(
            initialPosition: .region(MKCoordinateRegion(
                center: coordinate, latitudinalMeters: 600, longitudinalMeters: 600)),
            interactionModes: []
        ) {
            Marker(label, coordinate: coordinate)
        }
        // A new place is a new map: `initialPosition` is read once.
        .id("\(coordinate.latitude),\(coordinate.longitude)")
        .allowsHitTesting(false)
        .frame(height: 150)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { if let url = Self.mapsURL(label: label, coordinate: coordinate) { openURL(url) } }
        .accessibilityElement()
        .accessibilityLabel("Map of \(label)")
        .accessibilityHint("Opens in Maps")
        .accessibilityAddTraits(.isButton)
    }

    /// Apple Maps at the coordinates, the pin named by our label
    /// (`ll` places it, `q` names it): our place, not a search for
    /// Apple's.
    static func mapsURL(label: String, coordinate: CLLocationCoordinate2D) -> URL? {
        var parts = URLComponents(string: "https://maps.apple.com/")
        parts?.queryItems = [
            URLQueryItem(name: "ll", value: "\(coordinate.latitude),\(coordinate.longitude)"),
            URLQueryItem(name: "q", value: label),
        ]
        return parts?.url
    }
}

/// One field of the page: its icon, its value, and a secondary line
/// under it when there is one. `empty` mutes a field that is unset.
struct FieldRow<Icon: View>: View {
    let text: String
    var note: String? = nil
    var empty = false
    @ViewBuilder let icon: Icon

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            icon
                .foregroundStyle(empty ? .tertiary : .secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(text).foregroundStyle(empty ? .tertiary : .primary)
                if let note {
                    Text(note).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }
}

extension FieldRow where Icon == Image {
    /// A field led by an SF Symbol.
    init(_ systemImage: String, text: String, note: String? = nil, empty: Bool = false) {
        self.init(text: text, note: note, empty: empty) { Image(systemName: systemImage) }
    }
}

/// Under a task's "Notify when nearby" switch while it is on and this
/// iPhone will not show the alert (spec/place-alerts.md): a crossed
/// bell and what stops it. A tap goes where it is fixed: the app's
/// Settings (as a sheet) when its own switch is off, the system's when
/// location or notifications are held back there. Nothing while
/// alerts can be shown.
private struct PlaceAlertBlockedRow: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var location: PlaceAlertLocation
    @AppStorage(PlaceAlertSettings.key) private var deviceOn = false
    @State private var notificationsDenied = false
    @State private var showSettings = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    /// What stops the alerts, and whether the system's Settings is
    /// where to fix it.
    private var blocked: (text: String, system: Bool)? {
        guard deviceOn else {
            return (String(localized: "Location alerts are turned off on this iPhone."), false)
        }
        switch location.access {
        case .denied:
            return (String(localized: "Location is turned off for Monoplan, so no alerts are shown."), true)
        case .approximate:
            return (
                String(localized: "Monoplan has only your approximate location, so no alerts are shown. Turn on Precise Location for it in Settings."),
                true
            )
        case .unknown, .allowed:
            return notificationsDenied
                ? (String(localized: "Notifications are turned off for Monoplan, so no alerts are shown."), true) : nil
        }
    }

    var body: some View {
        Group {
            if let blocked {
                Button {
                    if blocked.system {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    } else {
                        showSettings = true
                    }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Image(systemName: "bell.slash")
                            .frame(width: 24)
                        Text(blocked.text)
                            .font(.footnote)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text("Opens Settings"))
            }
        }
        // Read again on the way back from the system's Settings.
        .onChange(of: scenePhase, initial: true) {
            guard scenePhase == .active else { return }
            ReminderScheduler.shared.readDenied { notificationsDenied = $0 }
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                SettingsView()
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showSettings = false }
                        }
                    }
            }
            .environmentObject(model)
        }
    }
}

/// How far an editable field's box reaches past the plain rows.
let itemFieldInset: CGFloat = 12

extension View {
    /// An editable field's box: full width, a faint fill, a full-height
    /// (44pt) tap target.
    func itemField() -> some View {
        padding(.horizontal, itemFieldInset)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// Outset by the box's own padding, so a field's icon and text stay
    /// in line with the plain rows around it.
    func itemFieldOutset() -> some View {
        padding(.horizontal, -itemFieldInset)
    }
}

/// A field with no box of its own: the same full-height target as
/// `itemField()`, its faint fill showing only while it is pressed.
struct BareFieldStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let box = RoundedRectangle(cornerRadius: 10, style: .continuous)
        configuration.label
            .padding(.horizontal, itemFieldInset)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(.quaternary.opacity(configuration.isPressed ? 0.5 : 0), in: box)
            .contentShape(box)
    }
}
