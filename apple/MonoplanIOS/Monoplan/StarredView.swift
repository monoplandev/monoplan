// The Starred page, pushed from Home (which owns the navigation stack
// and the item page): the Focus lens (spec/focus.md; "Starred" is the UI
// name) as the engine resolves it with `starred --all`: Home's curated
// order, entries from other workspaces included, each row naming its
// list and, when not Personal's, its workspace. The order is the
// position; no number is shown. A row's checkbox ticks the item
// (which drops it from Starred); the row opens its sheet.
// The rows are in a list of our own, as a list's page has them
// (`ItemDndList`, spec/ios-dnd-plan.md): a hold lifts a row to be
// moved (no menu), and the drop is Starred's order from then on; a
// short swipe to the left picks a row and the page is then selecting
// ("Select Items" at the top right starts it with nothing picked),
// where a hold on a picked row moves them all. The picked rows are
// unstarred, or binned (asked first); they can be of any workspace,
// so there is no move.

import MonoplanCore
import SwiftUI

struct StarredView: View {
    @EnvironmentObject private var model: AppModel
    /// The page is selecting rows (the list's edit mode). Home's, so
    /// its bottom bar can make way for the selection's toolbar.
    @Binding var selecting: Bool

    /// The ids of the rows picked while selecting.
    @State private var selection: Set<String> = []

    /// The picked rows, in Starred's order.
    private var picked: [ItemRef] {
        model.starred.filter { selection.contains($0.id) }
            .map { ItemRef(docId: $0.docId, itemId: $0.id, title: $0.text) }
    }

    /// Start selecting with nothing picked yet (a swipe on a row picks
    /// it and starts selecting itself).
    private func startSelecting() {
        withAnimation { selecting = true }
    }

    private func endSelecting() {
        withAnimation { selecting = false }
    }

    var body: some View {
        Group {
            if model.starred.isEmpty {
                emptyState
            } else {
                let rows = model.starred
                ItemDndList(
                    ids: rows.map(\.id),
                    sublines: rows.contains { StarredRowView.note($0) != nil },
                    selecting: $selecting, selection: $selection,
                    refresh: { model.refreshStarred() },
                    move: { model.reorderStarred(ids: $0, before: $1) }
                ) { id in
                    if let row = rows.first(where: { $0.id == id }) {
                        ItemLink(ItemRef(docId: row.docId, itemId: row.id, title: row.text)) {
                            StarredRowView(row: row)
                        }
                    }
                }
                .ignoresSafeArea()
                .environment(\.duplicatesStarred, true)
            }
        }
        .navigationTitle("Starred")
        .countedTitle(String(localized: "Starred"), count: model.starredError == nil ? model.starred.count : nil) {
            StarIcon(size: 19)
        }
        .navigationBarBackButtonHidden(selecting)
        .toolbar {
            if selecting {
                selectionToolbar
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        startSelecting()
                    } label: {
                        Label("Select Items", systemImage: "checkmark.circle")
                    }
                    .disabled(model.starred.isEmpty)
                }
            }
        }
        .refreshable { model.refreshStarred() }
        .onAppear { model.refreshStarred() }
        // Nothing stays picked once selecting is over, and a page that
        // goes away gives Home its bottom bar back.
        .onChange(of: selecting) { if !selecting { selection = [] } }
        .onDisappear { selecting = false }
    }

    /// The bars while selecting: pick every row (or none) and a cross to stop at
    /// the top, and at the foot, as one group, what is done to the
    /// picked rows.
    @ToolbarContentBuilder
    private var selectionToolbar: some ToolbarContent {
        let all = Set(model.starred.map(\.id))
        let allPicked = !all.isEmpty && selection.isSuperset(of: all)
        ToolbarItem(placement: .topBarLeading) {
            Button(allPicked ? String(localized: "Deselect All") : String(localized: "Select All")) {
                selection = allPicked ? [] : all
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button("Cancel", systemImage: "xmark", role: .cancel) { endSelecting() }
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItemGroup(placement: .bottomBar) {
            Button {
                model.unstarItems(picked)
                endSelecting()
            } label: {
                Label { Text("Unstar") } icon: { CatalogIcon(name: "StarFill") }
            }
            .disabled(selection.isEmpty)
            Button(role: .destructive) {
                model.binItems(picked)
                endSelecting()
            } label: {
                Label { Text("Move to Bin") } icon: { CatalogIcon(name: "Trash") }
            }
            .disabled(selection.isEmpty)
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
    }

    private var emptyState: some View {
        ScrollView {
            if let error = model.starredError {
                ContentUnavailableView(
                    "Starred unavailable",
                    systemImage: "exclamationmark.triangle",
                    description: Text(error)
                )
            } else if model.sync == nil, case .connecting(let why) = model.engineState {
                ContentUnavailableView("Starred", systemImage: "star", description: Text(why))
            } else {
                ContentUnavailableView(
                    "Nothing starred",
                    systemImage: "star",
                    description: Text("Items you star show here, in your order.")
                )
            }
        }
    }
}

/// One starred row: the text, and underneath the list it lives in with
/// the workspace after it when that is not Personal.
struct StarredRowView: View {
    let row: StarredItem

    var body: some View {
        CheckboxRow(state: row.state) {
            VStack(alignment: .leading, spacing: ItemRowMetrics.lineGap) {
                ItemTitleText(row.text)
                    .itemTextSlot()
                if let note = Self.note(row) {
                    Text(note).itemSubline()
                }
            }
        }
    }

    /// The line under a row's text, when it has anything to say.
    static func note(_ row: StarredItem) -> String? {
        ItemRowMetrics.subline([NoList.display(row.listName, listId: row.listId), row.docName])
    }
}
