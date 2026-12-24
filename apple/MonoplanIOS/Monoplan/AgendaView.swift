// The Agenda page, pushed from Home (which owns the navigation stack
// and the item page): the engine's Calendar read (`Engine.calendar`,
// days shaped in Rust as the Mac's Calendar has them) as sections:
// Overdue while something is (tasks whose planned day has passed),
// Today, then every day ahead, empty ones too, for two weeks and on to
// the last day with rows. The filter menu's "Hide Empty Days"
// (`agendaHideEmptyDaysKey`, a device preference) leaves out every
// empty day but Today, and its "Hide Past Days" (`agendaHidePastDaysKey`)
// the days gone by. Under them, once there is more than one, the
// workspaces: Home's synced hidden set, the web's and the Mac's filter
// (`AppModel.calendarCheckedDocs`). A row opens the item's page
// (`ItemView`) and its checkbox ticks it, as in the other lenses; a
// hold lifts it to be let go on another day (`AgendaCollection.swift`).
//
// The days gone by (a year of them: the events that happened on them)
// are sections above
// Overdue and Today. The page opens with Today's header at the top
// (Overdue's, when it is there), so they are reached by scrolling up,
// and the "Today" button comes back to the same place; Today's section
// is always there to anchor on, with a line in it when it has no rows. The list is a UIKit
// collection view (`AgendaCollection.swift`), which can be put on
// Today exactly; a SwiftUI `List` cannot.

import MonoplanCore
import MonoplanMacKit
import SwiftUI

/// Where the Calendar's list is: the day under the bar, which the bar
/// says and the add button captures onto (Home owns one and hands it to
/// the page). An object of its own so a change of day redraws the
/// title and nothing else.
final class AgendaTop: ObservableObject {
    /// `YYYY-MM-DD`; nil until the list has said, and while the page
    /// has no list (nothing to show).
    @Published var day: String?
    /// The Calendar page is the one up.
    var shown = false

    /// The day a capture made now starts with.
    var captureDay: String? { shown ? day : nil }
}

/// The bar's title on the Calendar: the day under the bar, with its
/// year ("Wed 9 Dec 2026"), in the device's own words and order.
private struct AgendaTopTitle: View {
    @ObservedObject var top: AgendaTop

    var body: some View {
        Text(verbatim: title)
            .font(.headline)
            .monospacedDigit()
    }

    private var title: String {
        guard let day = top.day, let date = Agenda.start(of: day) else { return "" }
        return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).year())
    }
}

struct AgendaView: View {
    let top: AgendaTop
    @EnvironmentObject private var model: AppModel
    @Environment(\.openItem) private var openItem
    /// Counts the taps on "Today": each one scrolls the list back to
    /// Today's header, or Overdue's above it.
    @State private var todayJumps = 0
    @AppStorage(agendaHideEmptyDaysKey) private var hideEmptyDays = false
    @AppStorage(agendaHidePastDaysKey) private var hidePastDays = false


    /// Nothing to show: no rows anywhere, and either the empty days
    /// are hidden or there is no Today yet (no read). With the empty
    /// days shown the page is a calendar even with nothing on it.
    private var isEmpty: Bool {
        model.agenda.allSatisfy({ $0.rows.isEmpty })
            && (hideEmptyDays || !model.agenda.contains(where: \.today))
    }

    var body: some View {
        Group {
            if isEmpty {
                emptyState
            } else {
                AgendaCollection(groups: model.agenda, model: model, todayJumps: todayJumps, openItem: openItem) {
                    model.refreshAgenda()
                } topDayChanged: {
                    top.day = $0
                }
                // Under the bars, as a list is: the collection view
                // insets its own content for them.
                .ignoresSafeArea()
            }
        }
        .toolbar {
            // Where the list is, in the title's place: the day under
            // the bar, the list's pinned header in effect (its own
            // headers scroll away). It is the day the add button
            // captures onto.
            ToolbarItem(placement: .principal) {
                AgendaTopTitle(top: top)
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !isEmpty {
                    Button("Today") { todayJumps += 1 }
                }
                // In either state, so the days hidden can always be
                // brought back.
                filterMenu
            }
        }
        // Named for the back button's menu, not drawn: the principal
        // item above stands in the title's place.
        .navigationTitle("Calendar")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { model.refreshAgenda() }
        .onAppear {
            top.shown = true
            model.refreshAgenda()
        }
        .onDisappear { top.shown = false }
        // No list, no day: the next list reports its own.
        .onChange(of: isEmpty, initial: true) {
            if isEmpty { top.day = nil }
        }
        // The engine shapes the days (`AppModel.calendarOptions`).
        .onChange(of: hideEmptyDays) { model.refreshAgenda() }
        .onChange(of: hidePastDays) { model.refreshAgenda() }
    }

    /// The filter button: a menu with the view's two ticks, then the
    /// workspaces once there is more than one, open while it is
    /// changed. The count of workspaces checked rides beside the glyph,
    /// as Done's trigger has it; the two view options are not counted
    /// and not cleared (the web's and the Mac's rule).
    private var filterMenu: some View {
        let workspaces = model.doneWorkspaceOptions
        let checked = model.calendarCheckedDocs
        let count = checked.count
        return Menu {
            Toggle("Hide Empty Days", isOn: $hideEmptyDays)
            Toggle("Hide Past Days", isOn: $hidePastDays)
            if workspaces.count > 1 {
                Section("Workspaces") {
                    ForEach(workspaces) { workspace in
                        Toggle(isOn: Binding(
                            get: { checked.contains(workspace.docId) },
                            set: { _ in model.toggleCalendarWorkspace(workspace.docId) }
                        )) {
                            Text(verbatim: workspace.name)
                        }
                    }
                }
                Section {
                    Button("Clear") { model.clearCalendarFilter() }
                        .disabled(checked.isEmpty)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "line.3.horizontal.decrease")
                if count > 0 {
                    Text(verbatim: "\(count)").monospacedDigit()
                }
            }
            .fontWeight(count > 0 ? .semibold : .regular)
            .foregroundStyle(count > 0 ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        }
        .menuActionDismissBehavior(.disabled)
        .accessibilityLabel("Filter")
        .accessibilityValue(count > 0 ? String(localized: "\(count) active") : "")
    }

    private var emptyState: some View {
        ScrollView {
            if let error = model.agendaError {
                ContentUnavailableView(
                    "Calendar unavailable",
                    systemImage: "exclamationmark.triangle",
                    description: Text(error)
                )
            } else if model.sync == nil, case .connecting(let why) = model.engineState {
                ContentUnavailableView("Calendar", systemImage: "calendar", description: Text(why))
            } else {
                ContentUnavailableView(
                    "Nothing scheduled",
                    systemImage: "calendar",
                    description: Text("Items with a date will show here.")
                )
            }
        }
    }

    /// "Today – 13 Nov" (the date in the weekday's place) or the day
    /// spelled out ("Friday 7 Nov").
    static func title(for day: AgendaGroup) -> String {
        if day.today {
            let date = Agenda.start(of: day.day) ?? Date()
            return String(localized: "Today – \(date.formatted(.dateTime.day().month(.abbreviated)))")
        }
        guard let date = Agenda.start(of: day.day) else { return day.day }
        return date.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
    }
}

/// One agenda row, laid out as the other lenses' rows are: the
/// checkbox, the text (its star right after it when starred) with
/// under it one line (`itemSubline`, the other rows' own): its place when it has one, a middle dot, then the name of the list it is in
/// (none for an item on the calendar alone) when there
/// is room for both, with the assignee's small avatar ahead of them
/// when an open item has one. The workspace is not said. On the right the time when timed ("All day" for
/// an event with none), with the time it ends under it, muted, when it starts and stops on the one day; an overdue row has
/// the day it was planned for there instead ("Wed 2 Dec"). A row of a multi-day span (one on each of its
/// days) says which day it is ("Day 2") ahead of where it is, and its
/// time is what the day holds of it (`AgendaEntry.lane`). The checkbox ticks; the rest of the row opens the sheet.
/// An event has the event pill for a checkbox, open or done
/// (`AgendaEntry.showsCheck`); a cancelled one the crossed box,
/// read-only (`checkIsReadOnly`). A task done today is
/// muted at the end of Today, with no time or length.
struct AgendaRowView: View {
    @EnvironmentObject private var model: AppModel
    let row: AgendaEntry

    /// Who the item is assigned to (spec/sharing-plan.md "Assignment"):
    /// open items of a shared workspace only, as the web's rows. Nil
    /// while the workspace's member list is not known, which is always
    /// so for Personal; a nil email is a former member.
    private var assignee: (id: String, email: String?)? {
        guard !row.state.isClosed, let docId = row.docId, let id = row.assignee,
              let people = model.members[docId]
        else { return nil }
        return (id, people.first { $0.accountId == id }?.email)
    }

    var body: some View {
        ItemLink(ItemRef(docId: row.docId, itemId: row.id, title: row.text)) {
            CheckboxRow(
                state: row.state, trailingStar: false, moves: row.quickMoves, check: row.showsCheck,
                readOnly: row.checkIsReadOnly
            ) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: ItemRowMetrics.lineGap) {
                        // The star sits by the text, not past the
                        // time on the right.
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            ItemTitleText(row.text)
                                .itemTextSlot()
                                .foregroundStyle(row.isMuted ? .secondary : .primary)
                            RowStar(state: row.state)
                        }
                        // One line under the text: where it is, then
                        // the list it is in when that fits too.
                        if assignee != nil || row.spanLabel != nil || row.listName != nil || row.place != nil {
                            if row.place != nil, row.listName != nil {
                                ViewThatFits(in: .horizontal) {
                                    subline(list: true)
                                    subline(list: false)
                                }
                            } else {
                                subline(list: true)
                            }
                        }
                    }
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 2) {
                        // What the day holds of the row
                        // (`AgendaEntry.lane`), in the text's own
                        // colour; the end under a start is muted.
                        Group {
                            switch row.lane {
                            case .empty: EmptyView()
                            // The day an overdue task was planned for:
                            // Overdue has no day header to say it.
                            case .planned(let day):
                                Text(verbatim: WhenText.dayLabel(day)).font(.subheadline)
                            case .allDay:
                                Text("All day").font(.subheadline)
                            case .start(let clock, _):
                                Text(verbatim: clock).font(.subheadline.monospacedDigit())
                            case .until(let clock):
                                Text("until \(clock)").font(.subheadline.monospacedDigit())
                            }
                        }
                        .foregroundStyle(row.isMuted ? .secondary : .primary)
                        // The end's clock straight under the start's,
                        // at its size, so the digits line up.
                        if case .start(_, let end?) = row.lane {
                            Text(verbatim: end)
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    /// The line under the text, as every item row has it: the
    /// assignee's avatar, then which day of a multi-day span the row
    /// is, the place and, when asked for, the list (the first to go
    /// when the line is too long), a middle dot between them. Names
    /// only: no pin, no list icon.
    @ViewBuilder
    private func subline(list showsList: Bool) -> some View {
        let day = row.spanLabel.map { String(localized: "Day \(Int($0))") }
        let note = ItemRowMetrics.subline([day, row.place?.label, showsList ? row.listName : nil])
        HStack(alignment: .center, spacing: 6) {
            if let assignee {
                MemberAvatar(accountId: assignee.id, email: assignee.email, side: 15)
                    .accessibilityElement()
                    .accessibilityLabel(
                        "Assigned to \(assignee.email ?? String(localized: "A former member"))")
            }
            if let note {
                Text(verbatim: note).itemSubline()
            }
        }
    }
}
