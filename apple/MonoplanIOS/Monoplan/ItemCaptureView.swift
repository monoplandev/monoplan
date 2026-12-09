// Capture: a sheet on an item that does not exist yet, opened by
// the bottom bar's add button with the keyboard up. It is laid out as
// the item's page (`ItemView`) so that becoming one moves nothing: a
// title field, the list it will land in, and the pills that add its
// other fields.
//
// The rule is the web capture's (js/web/src/TaskDialog.tsx, `promote`):
// nothing is written while the title is being typed, and the item is
// created the moment the title is left with text in it. From then on
// the sheet is that item's page, so every other field is edited on a
// real item by the editors that already exist (sheets over this one), and nothing typed is
// lost to a closed sheet or a killed app. "Left" is, on a phone:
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
// An empty title creates nothing, whichever way the sheet is left.
// A date phrase in the title ("dentist friday 8:30") is written on the
// new item as its date suggestion (`WhenPhrase`), answered on its page.
// Three fields are held before the item exists. The date, when the
// capture comes from the Calendar: the day its bar said
// (`CaptureTarget.when`), shown under the list with a cross that drops
// it, and written with the item. The list: with no title
// yet, the list field opens the list editor (`ItemListEditor`) over the
// capture, and the item is created in what was picked. And the workflow
// state: the bar's status menu, which opens without leaving the title,
// offers the open states (an item is not created already closed), and
// the item is created in the one picked.

import MonoplanCore
import MonoplanMacKit
import SwiftUI

struct ItemCaptureView: View {
    @EnvironmentObject private var model: AppModel
    let target: CaptureTarget
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var text = ""
    @FocusState private var focused: Bool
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
    /// Whether the create has been sent. A reference, so the several
    /// ways of leaving the title that fire together (Return drops the
    /// focus and closes the sheet) see one another's claim at once.
    @State private var draft = Draft()

    private final class Draft {
        var sent = false
    }

    /// What follows the create.
    private enum After {
        /// Show the item's page, in this editor if one is named.
        case stay(ItemView.Editor?)
        /// Close the sheet.
        case close
        /// The sheet has already gone: nothing to show.
        case gone
    }

    init(target: CaptureTarget) {
        self.target = target
        _list = State(initialValue: target.list)
        _when = State(initialValue: target.when)
    }

    /// What the status menu offers: the open states, in ladder order.
    private static let states: [ItemState] = [.backlog, .todo, .inProgress, .review]

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The title has been left: create the item if it has a title and
    /// has not been created already. A failed create leaves the capture
    /// as it was, with the reason under the title.
    private func settle(_ after: After) {
        guard promoted == nil, !draft.sent else { return }
        let title = trimmed
        guard !title.isEmpty else { return }
        draft.sent = true
        error = nil
        let suggested = WhenPhrase.find(in: title)?.when
        if case .gone = after {
            model.addItem(text: title, to: list, state: state, when: when, whenSuggested: suggested)
            return
        }
        model.addItem(text: title, to: list, state: state, when: when, whenSuggested: suggested) { ref, failure in
            guard let ref else {
                draft.sent = false
                error = failure
                return
            }
            switch after {
            case .stay(let editor):
                startEditing = editor
                promoted = ref
            case .close, .gone:
                dismiss()
            }
        }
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
        .sheet(isPresented: $pickingList, onDismiss: { focused = true }) {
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
        .onDisappear { settle(.gone) }
        .onChange(of: scenePhase) {
            if scenePhase == .background { settle(.stay(nil)) }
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
                    .focused($focused)
                    .submitLabel(.done)
                    .onChange(of: text) {
                        guard text.contains(where: \.isNewline) else { return }
                        text = text.split(whereSeparator: \.isNewline).joined(separator: " ")
                        settle(.close)
                    }
                    .onChange(of: focused) {
                        if !focused { settle(.stay(nil)) }
                    }
                if let error {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
                VStack(alignment: .leading, spacing: 14) {
                    listField
                    if let when { dateField(when) }
                    // The item's own pills, every field still to add.
                    // They create the item and open the editor on it,
                    // so they wait for a title.
                    ItemPillRow(
                        date: when == nil ? { settle(.stay(.date)) } : nil,
                        place: { settle(.stay(.place)) },
                        subtask: { settle(.stay(.subtasks)) },
                        assign: model.sharedWorkspaceName(list.docId) == nil ? nil : { settle(.stay(.assignee)) },
                        attach: model.canAttachFiles ? { settle(.stay($0 == .photos ? .photos : .files)) } : nil
                    )
                    .allowsHitTesting(!trimmed.isEmpty)
                }
                // The item's notes, empty, drawn as its page draws
                // them. Like the rows above they wait for a title, then
                // create the item and open on it.
                Divider()
                Text("Notes")
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
                    .opensOnTap(!trimmed.isEmpty, label: "Notes") { settle(.stay(.notes)) }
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
        .onAppear { focused = true }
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
    /// date editor; the cross drops the date, title or none.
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
        .onTapGesture {
            if !trimmed.isEmpty { settle(.stay(.date)) }
        }
    }

    /// The workspace's lists, with the target itself when it is not
    /// among them yet (the index has not loaded), so there is always
    /// a row to tick.
    private var listOptions: [ListRef] {
        let lists = model.lists(inDoc: list.docId)
        return lists.contains(where: { $0.listId == list.listId }) ? lists : lists + [list]
    }
}

extension View {
    /// A capture's stand-in for a part of the item's page: all one
    /// target once there is a title to make the item with.
    @ViewBuilder
    fileprivate func opensOnTap(_ ready: Bool, label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        if ready {
            contentShape(Rectangle())
                .onTapGesture(perform: action)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityAddTraits(.isButton)
        } else {
            self
        }
    }
}
