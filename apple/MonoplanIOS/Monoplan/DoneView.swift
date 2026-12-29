// The Done page, pushed from Home (which owns the navigation stack):
// what got finished in every open workspace, newest first
// (`Engine.doneEverywhere`), each row saying when, its list and, when
// not Personal's, its workspace. The bar's filter button narrows it to
// chosen workspaces and lists (`DoneFilterView.swift`), and shows how
// many checks are in effect.
// One list of the whole history under headers (`DoneRows`): Today,
// Yesterday, This week, then a month each, the one being read joining
// the bar. The rows are in a
// list of our own (`ItemDndList`, spec/ios-dnd-plan.md) for its
// windowing alone, with its drag and its picks off, so a hold opens the
// row's menu. A row's checkbox is only a mark, in grey: a stray tap deep
// in the history would reopen an item and drop it out of sight. The
// row's menu reopens it, as does its page, which a tap on the row opens.

import MonoplanCore
import SwiftUI

struct DoneView: View {
    @EnvironmentObject private var model: AppModel
    @State private var filtering = false

    var body: some View {
        let filterCount = model.doneFilter.count
        Group {
            if let done = model.done, !done.keys.isEmpty {
                ItemDndList(
                    ids: done.keys,
                    reorders: false, picks: false, menus: true,
                    // Every row says when it was done.
                    sublines: true, headers: done.headers,
                    selecting: .constant(false), selection: .constant([]),
                    refresh: { model.refreshDone() }
                ) { key in
                    if let title = done.headers[key] {
                        ItemHeaderRow(title: title)
                    } else if let row = done.byKey[key] {
                        ItemLink(row.ref) {
                            DoneRowView(
                                item: row.item,
                                listName: model.listName(
                                    row.item.listId, inDoc: row.docId, dated: row.item.when != nil),
                                workspace: model.sharedWorkspaceName(row.docId))
                        }
                    }
                }
                // Another filter is another list, from its top.
                .id(model.doneFilterChoice)
                .ignoresSafeArea()
            } else {
                emptyState
            }
        }
        .navigationTitle("Done")
        .countedTitle(String(localized: "Done"), count: model.doneError == nil ? model.done?.byKey.count : nil) {
            CatalogIcon(name: "Done")
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { filtering = true } label: {
                    // The count rides beside the glyph while any check
                    // is in effect, as the web's trigger has it.
                    HStack(spacing: 4) {
                        Image(systemName: "line.3.horizontal.decrease")
                        if filterCount > 0 {
                            Text(verbatim: "\(filterCount)").monospacedDigit()
                        }
                    }
                    .fontWeight(filterCount > 0 ? .semibold : .regular)
                    .foregroundStyle(filterCount > 0 ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                }
                .accessibilityLabel("Filter")
                .accessibilityValue(filterCount > 0 ? String(localized: "\(filterCount) active") : "")
            }
        }
        .sheet(isPresented: $filtering) { DoneFilterView() }
        .refreshable { model.refreshDone() }
        .onAppear { model.showDone(true) }
        // Today's rows are yesterday's.
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)) { _ in
            model.refreshDone()
        }
        .onDisappear { model.showDone(false) }
    }

    private var emptyState: some View {
        ScrollView {
            if let error = model.doneError {
                ContentUnavailableView(
                    "Done unavailable",
                    systemImage: "exclamationmark.triangle",
                    description: Text(error)
                )
            } else if model.sync == nil, case .connecting(let why) = model.engineState {
                ContentUnavailableView("Done", systemImage: "checkmark.circle", description: Text(why))
            } else if model.done == nil {
                // Not read yet: nothing to say for the moment it takes.
                EmptyView()
            } else if !model.doneFilter.isEmpty {
                ContentUnavailableView {
                    Label("Nothing done here", systemImage: "line.3.horizontal.decrease")
                } description: {
                    Text("No finished items match the filter.")
                } actions: {
                    Button("Clear Filters") { model.clearDoneFilter() }
                }
            } else {
                ContentUnavailableView(
                    "Nothing done yet",
                    systemImage: "checkmark.circle",
                    description: Text("Items you finish show here, newest first.")
                )
            }
        }
    }
}

/// One finished item: its text, and underneath when it was closed, the
/// list it lives in and, when that is not Personal's, its workspace.
struct DoneRowView: View {
    let item: Item
    let listName: String?
    var workspace: String? = nil

    var body: some View {
        CheckboxRow(state: item.state, readOnly: true) {
            VStack(alignment: .leading, spacing: ItemRowMetrics.lineGap) {
                ItemTitleText(item.text)
                    .itemTextSlot()
                if let note = ItemRowMetrics.subline([Self.stamp(item.lifecycleAt), listName, workspace]) {
                    Text(note).itemSubline()
                }
            }
        }
    }

    /// When a row was closed (unix ms), near enough as the Mac's Done
    /// has it: the time of day for today and yesterday (their headers
    /// name the day), the day of the week for the five days before (further back a weekday would name the wrong week),
    /// then the date, with its year once that differs.
    static func stamp(_ millis: Int64, now: Date = Date(), calendar: Calendar = .current) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(millis) / 1000)
        let days = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)
        ).day ?? 0
        if days <= 1 { return date.formatted(date: .omitted, time: .shortened) }
        if days < 7 { return date.formatted(.dateTime.weekday(.abbreviated)) }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.day().month(.abbreviated))
        }
        return date.formatted(.dateTime.day().month(.abbreviated).year())
    }
}
